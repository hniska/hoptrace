package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
)

// UUID is a 16 byte id. In JSON it is an upper case string, as in Swift.
type UUID [16]byte

func (u UUID) String() string {
	h := strings.ToUpper(hex.EncodeToString(u[:]))
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

func parseUUID(s string) (UUID, error) {
	var u UUID
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
		return u, fmt.Errorf("bad UUID %q", s)
	}
	b, err := hex.DecodeString(s[0:8] + s[9:13] + s[14:18] + s[19:23] + s[24:36])
	if err != nil {
		return u, fmt.Errorf("bad UUID %q", s)
	}
	copy(u[:], b)
	return u, nil
}

func (u UUID) MarshalText() ([]byte, error) { return []byte(u.String()), nil }

func (u *UUID) UnmarshalText(b []byte) error {
	v, err := parseUUID(string(b))
	if err != nil {
		return err
	}
	*u = v
	return nil
}

// TargetConfig is the configuration of one target. Equal values (==) mean no change.
type TargetConfig struct {
	ID             UUID     `json:"id"`
	Host           string   `json:"host"`
	Label          string   `json:"label"`
	Interval       float64  `json:"interval"`
	Proto          string   `json:"proto"` // "icmp" or "udp"
	UDPPort        uint16   `json:"udpPort"`
	Family         string   `json:"family"` // "auto", "v4" or "v6"
	PayloadLength  int      `json:"payloadLength"`
	Paused         bool     `json:"paused"`
	ICMPIdentifier uint16   `json:"icmpIdentifier"`
	FlowSum        uint16   `json:"flowSum"`
	TimelineHops   []string `json:"timelineHops"`
	AlertsMuted    bool     `json:"alertsMuted"`
	SourceID       *UUID    `json:"sourceID,omitempty"`
	GroupID        *UUID    `json:"groupID,omitempty"`
}

// UnmarshalJSON uses the Swift defaults for missing keys and ignores unknown keys.
// The Mac always sends all keys, so the defaults for the two flow numbers (random in
// Swift) come from the id here. Then equal input gives equal configs.
func (t *TargetConfig) UnmarshalJSON(data []byte) error {
	type plain TargetConfig
	var probe struct {
		ID   *UUID   `json:"id"`
		Host *string `json:"host"`
	}
	if err := json.Unmarshal(data, &probe); err != nil {
		return err
	}
	if probe.ID == nil || probe.Host == nil {
		return fmt.Errorf("target needs id and host")
	}
	d := plain{
		ID: *probe.ID, Interval: 2.5, Proto: "icmp", UDPPort: 33434, Family: "auto", PayloadLength: 32,
		ICMPIdentifier: uint16(probe.ID[0])<<8 | uint16(probe.ID[1]) | 1,
		FlowSum:        (uint16(probe.ID[2])<<8|uint16(probe.ID[3]))&0x7fff + 1,
	}
	if err := json.Unmarshal(data, &d); err != nil {
		return err
	}
	if d.Proto != "icmp" && d.Proto != "udp" {
		return fmt.Errorf("bad proto %q", d.Proto)
	}
	if d.Family != "auto" && d.Family != "v4" && d.Family != "v6" {
		return fmt.Errorf("bad family %q", d.Family)
	}
	*t = TargetConfig(d)
	return nil
}

func (t TargetConfig) equal(o TargetConfig) bool {
	a, _ := json.Marshal(t)
	b, _ := json.Marshal(o)
	return string(a) == string(b)
}

// EngineSettings are the settings for all targets.
type EngineSettings struct {
	Timeout            float64 `json:"timeout"`
	MaxHops            int     `json:"maxHops"`
	PacingMs           float64 `json:"pacingMs"`
	SharedHopBudget    float64 `json:"sharedHopBudget"`
	SharedHopBurst     float64 `json:"sharedHopBurst"`
	RouteConfirmRounds int     `json:"routeConfirmRounds"`
	SilentAfterRounds  int     `json:"silentAfterRounds"`
	RediscoverySeconds float64 `json:"rediscoverySeconds"`
}

func defaultSettings() EngineSettings {
	return EngineSettings{
		Timeout: 3.0, MaxHops: 30, PacingMs: 60, SharedHopBudget: 1.0, SharedHopBurst: 6,
		RouteConfirmRounds: 3, SilentAfterRounds: 10, RediscoverySeconds: 60,
	}
}

func (s *EngineSettings) UnmarshalJSON(data []byte) error {
	type plain EngineSettings
	d := plain(defaultSettings())
	if err := json.Unmarshal(data, &d); err != nil {
		return err
	}
	*s = EngineSettings(d)
	return nil
}
