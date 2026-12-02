package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/netip"
)

// Wire protocol of the stdio link between the Mac app and this agent.
// The agent output starts with the magic value. After that, all data is frames:
// type u8 | length u32 little-endian | body.

const (
	wireMagic      = "HOPTRC01"
	maxFrameLength = 1 << 20
	protocolVer    = 1
)

const (
	ftHello         = 1
	ftHelloReply    = 2
	ftConfig        = 3
	ftConfigApplied = 4
	ftRound         = 5 // The agent never sends this type.
	ftRouteChange   = 6 // The agent never sends this type.
	ftEvent         = 7
	ftGap           = 8
	ftTimeProbe     = 9
	ftTimeReply     = 10
	ftPing          = 11
	ftStop          = 12
	ftBye           = 13
	ftRawRound      = 14
)

// Frame is one frame of the link.
type Frame struct {
	Type uint8
	Body []byte
}

func encodeFrame(f Frame) []byte {
	n := uint32(len(f.Body))
	out := make([]byte, 5, 5+len(f.Body))
	out[0] = f.Type
	binary.LittleEndian.PutUint32(out[1:], n)
	return append(out, f.Body...)
}

// FrameReader reads frames from a byte stream in small steps.
type FrameReader struct {
	buf    []byte
	synced bool
}

// newFrameReader makes a reader. With expectMagic, it skips all bytes before the magic value.
func newFrameReader(expectMagic bool) *FrameReader {
	return &FrameReader{synced: !expectMagic}
}

var errOversized = errors.New("frame too large")

// Feed adds bytes and returns the complete frames.
func (r *FrameReader) Feed(b []byte) ([]Frame, error) {
	r.buf = append(r.buf, b...)
	if !r.synced {
		i := bytes.Index(r.buf, []byte(wireMagic))
		if i < 0 {
			keep := len(wireMagic) - 1
			if len(r.buf) > keep {
				r.buf = append([]byte(nil), r.buf[len(r.buf)-keep:]...)
			}
			return nil, nil
		}
		r.buf = r.buf[i+len(wireMagic):]
		r.synced = true
	}
	var out []Frame
	for len(r.buf) >= 5 {
		n := binary.LittleEndian.Uint32(r.buf[1:5])
		if n > maxFrameLength {
			return out, fmt.Errorf("%w: %d bytes", errOversized, n)
		}
		if len(r.buf) < 5+int(n) {
			break
		}
		out = append(out, Frame{Type: r.buf[0], Body: append([]byte(nil), r.buf[5:5+int(n)]...)})
		r.buf = r.buf[5+int(n):]
	}
	if len(r.buf) == 0 {
		r.buf = nil
	}
	return out, nil
}

// ---- JSON messages ----

type helloMsg struct {
	Versions []int `json:"versions"`
}

type helloReplyMsg struct {
	Version       int    `json:"version"`
	AgentVersion  string `json:"agentVersion"`
	RunID         string `json:"runID"`
	OS            string `json:"os"`
	Arch          string `json:"arch"`
	PID           int32  `json:"pid"`
	ICMPPermitted bool   `json:"icmpPermitted"`
	BinarySHA256  string `json:"binarySHA256,omitempty"`
}

type configMsg struct {
	ConfigVersion int            `json:"configVersion"`
	Targets       []TargetConfig `json:"targets"`
	Settings      EngineSettings `json:"settings"`
}

func (c *configMsg) UnmarshalJSON(data []byte) error {
	var raw struct {
		ConfigVersion int             `json:"configVersion"`
		Targets       []TargetConfig  `json:"targets"`
		Settings      json.RawMessage `json:"settings"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	c.ConfigVersion = raw.ConfigVersion
	c.Targets = raw.Targets
	c.Settings = defaultSettings()
	if len(raw.Settings) > 0 && string(raw.Settings) != "null" {
		if err := json.Unmarshal(raw.Settings, &c.Settings); err != nil {
			return err
		}
	}
	return nil
}

type configAppliedMsg struct {
	ConfigVersion int               `json:"configVersion"`
	Errors        map[string]string `json:"errors"`
}

type eventMsg struct {
	Kind    string `json:"kind"`
	Target  *UUID  `json:"target,omitempty"`
	Message string `json:"message,omitempty"`
}

type gapMsg struct {
	First uint64 `json:"first"`
	Last  uint64 `json:"last"`
}

type timeProbeMsg struct {
	ID      uint32  `json:"id"`
	AppTime float64 `json:"appTime"`
}

type timeReplyMsg struct {
	ID        uint32  `json:"id"`
	AppTime   float64 `json:"appTime"`
	AgentTime float64 `json:"agentTime"`
}

type pingMsg struct {
	Deadline *float64 `json:"deadline,omitempty"`
}

type byeMsg struct {
	Reason  string `json:"reason"`
	Message string `json:"message,omitempty"`
}

func jsonFrame(t uint8, v any) Frame {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err) // These plain structs always encode.
	}
	return Frame{Type: t, Body: b}
}

// ---- rawRound ----

// Outcome tags of the rawRound body.
const (
	outTimeout      = 0
	outNotProbed    = 1
	outFailed       = 2
	outEchoReply    = 3
	outTimeExceeded = 4
	outUnreachable  = 5
)

// Outcome is the result of one probe.
type Outcome struct {
	Tag  uint8
	Addr netip.Addr // Responder, for the reply tags.
	RTT  float64    // Milliseconds.
	Code uint8      // Unreachable code.
	Msg  string     // For outFailed.
}

// RawRound is the raw result of one round. The Mac builds the records from it.
type RawRound struct {
	Target   UUID
	Time     float64 // Unix seconds, agent wall clock.
	Index    uint32
	Dest     netip.Addr
	Outcomes []Outcome // Outcome i is for TTL i+1.
}

func putAddr(out []byte, a netip.Addr) []byte {
	a = a.Unmap()
	if a.Is4() {
		b := a.As4()
		return append(append(out, 4), b[:]...)
	}
	b := a.As16()
	return append(append(out, 16), b[:]...)
}

func putF64(out []byte, v float64) []byte {
	return binary.LittleEndian.AppendUint64(out, math.Float64bits(v))
}

// encodeRawRound builds the body of a rawRound frame.
func encodeRawRound(seq uint64, r RawRound) []byte {
	out := binary.LittleEndian.AppendUint64(nil, seq)
	out = append(out, r.Target[:]...)
	out = putF64(out, r.Time)
	out = binary.LittleEndian.AppendUint32(out, r.Index)
	out = putAddr(out, r.Dest)
	out = append(out, byte(len(r.Outcomes)))
	for _, o := range r.Outcomes {
		out = append(out, o.Tag)
		switch o.Tag {
		case outFailed:
			m := o.Msg
			if len(m) > 500 {
				m = m[:500]
			}
			out = binary.LittleEndian.AppendUint16(out, uint16(len(m)))
			out = append(out, m...)
		case outEchoReply, outTimeExceeded:
			out = putAddr(out, o.Addr)
			out = putF64(out, o.RTT)
		case outUnreachable:
			out = append(out, o.Code)
			out = putAddr(out, o.Addr)
			out = putF64(out, o.RTT)
		}
	}
	return out
}
