package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"net/netip"
	"sync"
	"testing"
	"time"
)

type fakeClock struct {
	mu   sync.Mutex
	mono float64
}

func (c *fakeClock) Monotonic() float64 { c.mu.Lock(); defer c.mu.Unlock(); return c.mono }
func (c *fakeClock) Wall() float64      { return 1700000000.5 }
func (c *fakeClock) advance(d float64)  { c.mu.Lock(); c.mono += d; c.mu.Unlock() }

// fakeProber: TTL 1 and 2 give Time Exceeded, TTL 3 and up give the destination.
type fakeProber struct {
	mu       sync.Mutex
	released []UUID
	shutdown bool
}

func (p *fakeProber) Probe(ctx context.Context, r ProbeRequest) Outcome {
	if r.TTL < 3 {
		return Outcome{Tag: outTimeExceeded, Addr: hop(r.TTL), RTT: float64(r.TTL)}
	}
	return Outcome{Tag: outEchoReply, Addr: r.Dest, RTT: 3}
}
func (p *fakeProber) Release(f UUID) { p.mu.Lock(); p.released = append(p.released, f); p.mu.Unlock() }
func (p *fakeProber) Shutdown()      { p.mu.Lock(); p.shutdown = true; p.mu.Unlock() }

type harness struct {
	t        *testing.T
	rt       *Runtime
	clock    *fakeClock
	prober   *fakeProber
	mu       sync.Mutex
	frames   []Frame
	finished chan struct{}
	block    chan struct{} // When set, write waits for it.
}

func newHarness(t *testing.T, lease, maxDur float64, queueLimit int, block chan struct{}) *harness {
	h := &harness{t: t, clock: &fakeClock{}, prober: &fakeProber{}, finished: make(chan struct{}), block: block}
	h.rt = newRuntime("run1", lease, maxDur, h.clock, h.prober,
		Info{AgentVersion: "go-0.1.0", OS: "windows", Arch: "x86_64", PID: 42, ICMPPermitted: true, BinarySHA256: "abc"},
		queueLimit, func(f Frame) bool {
			if h.block != nil {
				<-h.block
			}
			h.mu.Lock()
			h.frames = append(h.frames, f)
			h.mu.Unlock()
			return true
		}, func() { close(h.finished) })
	h.rt.run()
	t.Cleanup(func() { h.rt.finish(&byeMsg{Reason: "stop"}) })
	return h
}

func (h *harness) feed(typ uint8, v any) {
	var body []byte
	if v == nil {
		body = []byte("{}")
	} else if s, ok := v.(string); ok {
		body = []byte(s)
	} else {
		body, _ = json.Marshal(v)
	}
	h.rt.HandleInput(encodeFrame(Frame{Type: typ, Body: body}))
}

func (h *harness) snapshot() []Frame {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]Frame(nil), h.frames...)
}

func (h *harness) waitFor(what string, pred func([]Frame) bool) []Frame {
	h.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if fs := h.snapshot(); pred(fs) {
			return fs
		}
		time.Sleep(10 * time.Millisecond)
	}
	h.t.Fatalf("timeout: %s; frames: %d", what, len(h.snapshot()))
	return nil
}

func ofType(fs []Frame, typ uint8) []Frame {
	var out []Frame
	for _, f := range fs {
		if f.Type == typ {
			out = append(out, f)
		}
	}
	return out
}

func (h *harness) waitBye(reason string) byeMsg {
	h.t.Helper()
	fs := h.waitFor("bye "+reason, func(fs []Frame) bool { return len(ofType(fs, ftBye)) > 0 })
	var b byeMsg
	if err := json.Unmarshal(ofType(fs, ftBye)[0].Body, &b); err != nil {
		h.t.Fatal(err)
	}
	if b.Reason != reason {
		h.t.Fatalf("bye reason %q, want %q (%s)", b.Reason, reason, b.Message)
	}
	select {
	case <-h.finished:
	case <-time.After(5 * time.Second):
		h.t.Fatal("onFinish was not called")
	}
	return b
}

type rawHeader struct {
	seq    uint64
	target UUID
	time   float64
	index  uint32
	dest   netip.Addr
	count  int
	tags   []uint8
}

func parseRaw(t *testing.T, body []byte) rawHeader {
	var h rawHeader
	h.seq = binary.LittleEndian.Uint64(body)
	copy(h.target[:], body[8:24])
	h.time = math.Float64frombits(binary.LittleEndian.Uint64(body[24:]))
	h.index = binary.LittleEndian.Uint32(body[32:])
	n := int(body[36])
	h.dest, _ = netip.AddrFromSlice(body[37 : 37+n])
	pos := 37 + n
	h.count = int(body[pos])
	pos++
	readAddr := func() { pos += 1 + int(body[pos]) }
	for i := 0; i < h.count; i++ {
		tag := body[pos]
		pos++
		h.tags = append(h.tags, tag)
		switch tag {
		case outFailed:
			pos += 2 + int(binary.LittleEndian.Uint16(body[pos:]))
		case outEchoReply, outTimeExceeded:
			readAddr()
			pos += 8
		case outUnreachable:
			pos++
			readAddr()
			pos += 8
		}
	}
	if pos != len(body) {
		t.Fatalf("raw round: %d bytes left", len(body)-pos)
	}
	return h
}

const tid = "00112233-4455-6677-8899-AABBCCDDEEFF"

func target(id string, host string, interval float64) map[string]any {
	return map[string]any{"id": id, "host": host, "interval": interval, "proto": "icmp", "udpPort": 33434, "family": "auto",
		"payloadLength": 32, "paused": false, "icmpIdentifier": 1, "flowSum": 2, "timelineHops": []string{}}
}

func fastSettings() map[string]any {
	return map[string]any{"timeout": 1.0, "maxHops": 30, "pacingMs": 0}
}

func TestHelloAndTimeProbe(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.feed(ftHello, helloMsg{Versions: []int{1, 2}})
	h.feed(ftTimeProbe, timeProbeMsg{ID: 9, AppTime: 5.5})
	h.feed(200, "garbage") // Unknown type: skipped.
	fs := h.waitFor("replies", func(fs []Frame) bool { return len(fs) >= 2 })
	var r helloReplyMsg
	_ = json.Unmarshal(fs[0].Body, &r)
	if fs[0].Type != ftHelloReply || r.Version != 1 || r.RunID != "run1" || r.OS != "windows" || r.Arch != "x86_64" ||
		r.PID != 42 || !r.ICMPPermitted || r.BinarySHA256 != "abc" || r.AgentVersion != "go-0.1.0" {
		t.Fatalf("hello reply: %s", fs[0].Body)
	}
	var tr timeReplyMsg
	_ = json.Unmarshal(fs[1].Body, &tr)
	if fs[1].Type != ftTimeReply || tr.ID != 9 || tr.AppTime != 5.5 || tr.AgentTime != 1700000000.5 {
		t.Fatalf("time reply: %s", fs[1].Body)
	}
}

func TestHelloNoCommonVersion(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.feed(ftHello, helloMsg{Versions: []int{7}})
	b := h.waitBye("error")
	if b.Message != "no common protocol version" {
		t.Fatal(b.Message)
	}
}

func TestConfigLimits(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	var targets []map[string]any
	for i := 0; i < 52; i++ {
		t := target(fmt.Sprintf("%08X-4455-6677-8899-AABBCCDDEEFF", i), "192.0.2.7", 5)
		t["paused"] = true // Paused: the test does not start sessions.
		targets = append(targets, t)
	}
	targets[1]["interval"] = 0.4
	dup := target(targets[2]["id"].(string), "192.0.2.7", 5)
	dup["paused"] = true
	targets[3] = dup
	h.feed(ftConfig, map[string]any{"configVersion": 3, "targets": targets, "settings": fastSettings()})
	fs := h.waitFor("applied", func(fs []Frame) bool { return len(ofType(fs, ftConfigApplied)) > 0 })
	var a configAppliedMsg
	_ = json.Unmarshal(ofType(fs, ftConfigApplied)[0].Body, &a)
	if a.ConfigVersion != 3 || len(a.Errors) != 4 {
		t.Fatalf("applied: %s", ofType(fs, ftConfigApplied)[0].Body)
	}
	if a.Errors[targets[50]["id"].(string)] != "too many targets (maximum 50)" ||
		a.Errors[targets[51]["id"].(string)] != "too many targets (maximum 50)" ||
		a.Errors[targets[1]["id"].(string)] != "interval too short (minimum 0.5 s)" ||
		a.Errors[dup["id"].(string)] != "duplicate target id" {
		t.Fatalf("errors: %v", a.Errors)
	}
}

func TestRoundsAndConfigChange(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	cfg := func(version int, interval float64) {
		h.feed(ftConfig, map[string]any{"configVersion": version,
			"targets": []any{target(tid, "name.test", interval)}, "settings": fastSettings()})
	}
	cfg(1, 0.5)
	fs := h.waitFor("2 rounds", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) >= 2 })
	ev := ofType(fs, ftEvent)
	if len(ev) == 0 {
		t.Fatal("no resolved event")
	}
	var e eventMsg
	_ = json.Unmarshal(ev[0].Body, &e)
	if e.Kind != "resolved" || e.Message != "192.0.2.7" || e.Target == nil || e.Target.String() != tid {
		t.Fatalf("event: %s", ev[0].Body)
	}
	rounds := ofType(fs, ftRawRound)
	r1, r2 := parseRaw(t, rounds[0].Body), parseRaw(t, rounds[1].Body)
	if r1.seq != 1 || r2.seq != 2 || r1.index != 0 || r2.index != 1 || r1.target.String() != tid ||
		r1.dest != netip.MustParseAddr("192.0.2.7") {
		t.Fatalf("headers: %+v %+v", r1, r2)
	}
	if r1.count != 30 {
		t.Fatalf("first round probes %d TTLs, want 30 (discovery)", r1.count)
	}
	if r2.count != 3 {
		t.Fatalf("second round probes %d TTLs, want 3 (known destination)", r2.count)
	}
	if r1.tags[0] != outTimeExceeded || r1.tags[2] != outEchoReply || r1.time < 1.6e9 {
		t.Fatalf("tags: %v time %v", r1.tags[:4], r1.time)
	}
	for _, f := range fs {
		if f.Type == ftRound || f.Type == ftRouteChange {
			t.Fatal("the agent must not send round or routeChange")
		}
	}
	// Same config again: the session stays (no release). New config version: configApplied.
	cfg(2, 0.5)
	h.waitFor("applied 2", func(fs []Frame) bool { return len(ofType(fs, ftConfigApplied)) >= 2 })
	h.prober.mu.Lock()
	n := len(h.prober.released)
	h.prober.mu.Unlock()
	if n != 0 {
		t.Fatal("an unchanged target must not restart")
	}
	// Changed target: restart, the index starts at 0 again.
	before := len(ofType(h.snapshot(), ftRawRound))
	cfg(3, 0.6)
	fs = h.waitFor("round after restart", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) > before })
	last := parseRaw(t, ofType(fs, ftRawRound)[before].Body)
	if last.index != 0 || last.count != 30 {
		t.Fatalf("after restart: %+v", last)
	}
	// A removed target stops.
	h.feed(ftConfig, map[string]any{"configVersion": 4, "targets": []any{}, "settings": fastSettings()})
	h.waitFor("applied 4", func(fs []Frame) bool { return len(ofType(fs, ftConfigApplied)) >= 4 })
	time.Sleep(50 * time.Millisecond)
	n1 := len(ofType(h.snapshot(), ftRawRound))
	time.Sleep(700 * time.Millisecond)
	if n2 := len(ofType(h.snapshot(), ftRawRound)); n2 != n1 {
		t.Fatalf("rounds after removal: %d -> %d", n1, n2)
	}
}

func TestResolveFailedRetries(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	calls := 0
	var mu sync.Mutex
	h.rt.resolver = func(host string) ([]netip.Addr, error) {
		mu.Lock()
		defer mu.Unlock()
		calls++
		return nil, fmt.Errorf("no such host")
	}
	h.feed(ftConfig, map[string]any{"configVersion": 1, "targets": []any{target(tid, "gone.example", 1)}, "settings": fastSettings()})
	fs := h.waitFor("resolveFailed", func(fs []Frame) bool {
		for _, f := range ofType(fs, ftEvent) {
			if string(f.Body) != "" {
				var e eventMsg
				_ = json.Unmarshal(f.Body, &e)
				if e.Kind == "resolveFailed" && e.Message == "no such host" {
					return true
				}
			}
		}
		return false
	})
	_ = fs
}

func TestLeaseBye(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.clock.advance(20)
	h.rt.CheckTimers()
	time.Sleep(30 * time.Millisecond)
	if len(ofType(h.snapshot(), ftBye)) != 0 {
		t.Fatal("too early")
	}
	h.feed(ftPing, pingMsg{}) // Renews the lease.
	h.clock.advance(20)
	h.rt.CheckTimers()
	time.Sleep(30 * time.Millisecond)
	if len(ofType(h.snapshot(), ftBye)) != 0 {
		t.Fatal("ping must renew the lease")
	}
	h.clock.advance(11)
	h.rt.CheckTimers()
	h.waitBye("lease")
	h.prober.mu.Lock()
	defer h.prober.mu.Unlock()
	if !h.prober.shutdown {
		t.Fatal("prober must shut down")
	}
}

func TestDeadlineBye(t *testing.T) {
	h := newHarness(t, 1000, 100, 4<<20, nil)
	h.clock.advance(99)
	h.rt.CheckTimers()
	time.Sleep(30 * time.Millisecond)
	if len(ofType(h.snapshot(), ftBye)) != 0 {
		t.Fatal("too early")
	}
	d := 50.0
	h.feed(ftPing, pingMsg{Deadline: &d}) // New deadline: 50 s from now.
	h.clock.advance(49)
	h.rt.CheckTimers()
	time.Sleep(30 * time.Millisecond)
	if len(ofType(h.snapshot(), ftBye)) != 0 {
		t.Fatal("ping deadline must extend the run")
	}
	h.clock.advance(2)
	h.rt.CheckTimers()
	h.waitBye("deadline")
}

func TestStdinEOFBye(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.rt.InputEnded()
	h.waitBye("stdinClosed")
}

func TestStopBye(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.feed(ftConfig, map[string]any{"configVersion": 1, "targets": []any{target(tid, "192.0.2.7", 0.5)}, "settings": fastSettings()})
	h.waitFor("a round", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) >= 1 })
	h.feed(ftStop, nil)
	h.waitBye("stop")
	// Nothing comes after the bye frame.
	fs := h.snapshot()
	if fs[len(fs)-1].Type != ftBye {
		t.Fatal("bye must be the last frame")
	}
	time.Sleep(700 * time.Millisecond)
	if len(h.snapshot()) != len(fs) {
		t.Fatal("frames after bye")
	}
}

func TestBadInputBye(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	h.rt.HandleInput([]byte{1, 0xff, 0xff, 0xff, 0x7f})
	b := h.waitBye("error")
	if b.Message == "" {
		t.Fatal("bye error needs a message")
	}
}

func TestQueueLimitGap(t *testing.T) {
	block := make(chan struct{})
	h := newHarness(t, 30, 3600, 4000, block)
	id, _ := parseUUID(tid)
	// The writer is blocked. Send many rounds. Each frame is about 200 bytes.
	_, r := fixtureRound()
	r.Target = id
	for i := 0; i < 100; i++ {
		h.rt.sendRound(r)
	}
	close(block)
	fs := h.waitFor("gap frame", func(fs []Frame) bool { return len(ofType(fs, ftGap)) > 0 })
	var g gapMsg
	_ = json.Unmarshal(ofType(fs, ftGap)[0].Body, &g)
	if g.First == 0 || g.Last < g.First || g.Last >= 100 {
		t.Fatalf("gap: %+v", g)
	}
	// The newest frames stay.
	var maxSeq uint64
	fs = h.waitFor("rounds", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) > 10 })
	for _, f := range ofType(fs, ftRawRound) {
		if s := binary.LittleEndian.Uint64(f.Body); s > maxSeq {
			maxSeq = s
		}
	}
	if maxSeq != 100 {
		t.Fatalf("newest seq %d", maxSeq)
	}
}

func TestBrokenOutput(t *testing.T) {
	finished := make(chan struct{})
	rt := newRuntime("r", 30, 3600, &fakeClock{}, &fakeProber{}, Info{}, 4<<20,
		func(Frame) bool { return false }, func() { close(finished) })
	rt.run()
	rt.HandleInput(encodeFrame(Frame{Type: ftHello, Body: []byte(`{"versions":[1]}`)}))
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("agent must end when output is broken")
	}
}

func TestBudgetGivesNotProbed(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	s := fastSettings()
	s["sharedHopBudget"] = 0.001
	s["sharedHopBurst"] = 1
	h.feed(ftConfig, map[string]any{"configVersion": 1, "targets": []any{target(tid, "192.0.2.7", 0.5)}, "settings": s})
	fs := h.waitFor("3 rounds", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) >= 3 })
	rounds := ofType(fs, ftRawRound)
	r1, r2, r3 := parseRaw(t, rounds[0].Body), parseRaw(t, rounds[1].Body), parseRaw(t, rounds[2].Body)
	if r1.tags[0] != outTimeExceeded || r2.tags[0] != outTimeExceeded {
		t.Fatalf("first rounds: %v %v", r1.tags[:3], r2.tags)
	}
	if r3.tags[0] != outNotProbed || r3.tags[1] != outNotProbed || r3.tags[2] != outEchoReply {
		t.Fatalf("third round: %v", r3.tags)
	}
}

func TestUDPRoundsAreSerialAndStopAtDestination(t *testing.T) {
	h := newHarness(t, 30, 3600, 4<<20, nil)
	tg := target(tid, "192.0.2.7", 0.5)
	tg["proto"] = "udp"
	h.feed(ftConfig, map[string]any{"configVersion": 1, "targets": []any{tg}, "settings": fastSettings()})
	fs := h.waitFor("a round", func(fs []Frame) bool { return len(ofType(fs, ftRawRound)) >= 1 })
	r := parseRaw(t, ofType(fs, ftRawRound)[0].Body)
	// The fake prober gives an echo reply at TTL 3: higher TTLs are not sent.
	if r.count != 30 || r.tags[2] != outEchoReply || r.tags[3] != outNotProbed || r.tags[29] != outNotProbed {
		t.Fatalf("udp round: %v", r.tags)
	}
}
