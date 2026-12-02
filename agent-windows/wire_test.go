package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"net/netip"
	"os"
	"strings"
	"testing"
)

func TestFrameRoundTripAndMagic(t *testing.T) {
	a := Frame{Type: ftPing, Body: []byte(`{}`)}
	b := Frame{Type: 99, Body: nil}
	data := append([]byte("noise from shell startup\n"+wireMagic), encodeFrame(a)...)
	data = append(data, encodeFrame(b)...)
	r := newFrameReader(true)
	var got []Frame
	for i := range data { // One byte at a time.
		fs, err := r.Feed(data[i : i+1])
		if err != nil {
			t.Fatal(err)
		}
		got = append(got, fs...)
	}
	if len(got) != 2 || got[0].Type != ftPing || !bytes.Equal(got[0].Body, a.Body) || got[1].Type != 99 || len(got[1].Body) != 0 {
		t.Fatalf("bad frames: %+v", got)
	}
	// No magic: frames from byte 0.
	r2 := newFrameReader(false)
	fs, err := r2.Feed(encodeFrame(a))
	if err != nil || len(fs) != 1 {
		t.Fatalf("no-magic reader: %v %v", fs, err)
	}
}

func TestFrameOversized(t *testing.T) {
	r := newFrameReader(false)
	_, err := r.Feed([]byte{1, 0xff, 0xff, 0xff, 0x7f})
	if err == nil {
		t.Fatal("expected an error")
	}
}

func TestFrameBytes(t *testing.T) {
	got := encodeFrame(Frame{Type: 12, Body: []byte("{}")})
	want := []byte{12, 2, 0, 0, 0, '{', '}'}
	if !bytes.Equal(got, want) {
		t.Fatalf("got %v", got)
	}
}

func fixtureRound() (uint64, RawRound) {
	id, _ := parseUUID("00112233-4455-6677-8899-AABBCCDDEEFF")
	return 7, RawRound{
		Target: id, Time: 1700000000.25, Index: 3, Dest: netip.MustParseAddr("192.0.2.7"),
		Outcomes: []Outcome{
			{Tag: outTimeExceeded, Addr: netip.MustParseAddr("10.0.0.1"), RTT: 1.5},
			{Tag: outTimeout},
			{Tag: outNotProbed},
			{Tag: outFailed, Msg: "no route"},
			{Tag: outUnreachable, Code: 3, Addr: netip.MustParseAddr("192.0.2.7"), RTT: 12.25},
			{Tag: outEchoReply, Addr: netip.MustParseAddr("2001:db8::7"), RTT: 20.0},
		},
	}
}

func TestRawRoundFixture(t *testing.T) {
	seq, r := fixtureRound()
	got := hex.EncodeToString(encodeRawRound(seq, r))
	const path = "testdata/rawround.hex"
	if os.Getenv("WRITE_FIXTURE") == "1" {
		if err := os.WriteFile(path, []byte(got+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(string(want)) != got {
		t.Fatalf("fixture differs:\n got %s\nwant %s", got, want)
	}
}

func TestRawRoundLayout(t *testing.T) {
	seq, r := fixtureRound()
	b := encodeRawRound(seq, r)
	if b[0] != 7 || b[8] != 0x00 || b[9] != 0x11 || b[23] != 0xff {
		t.Fatalf("bad header: %x", b[:24])
	}
	// seq 8 + uuid 16 + time 8 + index 4 = 36, then the address.
	if b[36] != 4 || b[37] != 192 || b[41] != 6 {
		t.Fatalf("bad destination or count: %x", b[36:42])
	}
}

func TestJSONMessages(t *testing.T) {
	id, _ := parseUUID("00112233-4455-6677-8899-aabbccddeeff")
	f := jsonFrame(ftEvent, eventMsg{Kind: "resolved", Target: &id, Message: "2001:db8::7"})
	if string(f.Body) != `{"kind":"resolved","target":"00112233-4455-6677-8899-AABBCCDDEEFF","message":"2001:db8::7"}` {
		t.Fatalf("event: %s", f.Body)
	}
	f = jsonFrame(ftHelloReply, helloReplyMsg{Version: 1, AgentVersion: "go-0.1.0", RunID: "r", OS: "windows", Arch: "x86_64", PID: 5, ICMPPermitted: true})
	if strings.Contains(string(f.Body), "binarySHA256") {
		t.Fatalf("empty hash must be omitted: %s", f.Body)
	}
	f = jsonFrame(ftConfigApplied, configAppliedMsg{ConfigVersion: 2, Errors: map[string]string{}})
	if string(f.Body) != `{"configVersion":2,"errors":{}}` {
		t.Fatalf("applied: %s", f.Body)
	}
}

func TestConfigDecodeDefaultsAndUnknownKeys(t *testing.T) {
	in := `{"configVersion":4,"targets":[
	 {"id":"00112233-4455-6677-8899-AABBCCDDEEFF","host":"example.test","extra":{"a":1}},
	 {"id":"10112233-4455-6677-8899-AABBCCDDEEFF","host":"1.1.1.1","label":"x","interval":1.5,"proto":"udp","udpPort":40000,
	  "family":"v6","payloadLength":64,"paused":true,"icmpIdentifier":7,"flowSum":9,"timelineHops":["a"],"alertsMuted":true,
	  "sourceID":"20112233-4455-6677-8899-AABBCCDDEEFF","groupID":"30112233-4455-6677-8899-AABBCCDDEEFF"}],
	 "settings":{"timeout":1.5,"future":true}}`
	var c configMsg
	if err := json.Unmarshal([]byte(in), &c); err != nil {
		t.Fatal(err)
	}
	a, b := c.Targets[0], c.Targets[1]
	if a.Interval != 2.5 || a.Proto != "icmp" || a.UDPPort != 33434 || a.Family != "auto" || a.PayloadLength != 32 || a.Paused {
		t.Fatalf("defaults wrong: %+v", a)
	}
	if b.Proto != "udp" || b.UDPPort != 40000 || b.Family != "v6" || !b.Paused || b.ICMPIdentifier != 7 || b.FlowSum != 9 ||
		b.SourceID == nil || b.GroupID == nil || !b.AlertsMuted || b.Interval != 1.5 {
		t.Fatalf("values wrong: %+v", b)
	}
	s := c.Settings
	d := defaultSettings()
	if s.Timeout != 1.5 || s.MaxHops != d.MaxHops || s.PacingMs != 60 || s.SharedHopBurst != 6 || s.RediscoverySeconds != 60 || s.SilentAfterRounds != 10 {
		t.Fatalf("settings wrong: %+v", s)
	}
	var c2 configMsg
	_ = json.Unmarshal([]byte(in), &c2)
	if !c.Targets[0].equal(c2.Targets[0]) {
		t.Fatal("same input must give equal targets")
	}
	if c.Targets[0].equal(c.Targets[1]) {
		t.Fatal("different targets must differ")
	}
	var bad configMsg
	if err := json.Unmarshal([]byte(`{"configVersion":1,"targets":[{"id":"x","host":"h"}]}`), &bad); err == nil {
		t.Fatal("bad id must fail")
	}
}

func TestMapStatuses(t *testing.T) {
	a := netip.MustParseAddr("10.0.0.1")
	cases := map[uint32]Outcome{
		0:     {Tag: outEchoReply, Addr: a, RTT: 1},
		11013: {Tag: outTimeExceeded, Addr: a, RTT: 1},
		11014: {Tag: outTimeExceeded, Addr: a, RTT: 1},
		11041: {Tag: outTimeExceeded, Addr: a, RTT: 1},
		11002: {Tag: outUnreachable, Code: 0, Addr: a, RTT: 1},
		11003: {Tag: outUnreachable, Code: 1, Addr: a, RTT: 1},
		11004: {Tag: outUnreachable, Code: 2, Addr: a, RTT: 1},
		11005: {Tag: outUnreachable, Code: 3, Addr: a, RTT: 1},
		11040: {Tag: outUnreachable, Code: 0, Addr: a, RTT: 1},
		11045: {Tag: outUnreachable, Code: 0, Addr: a, RTT: 1},
		11010: {Tag: outTimeout},
		5:     {Tag: outFailed, Msg: "Windows ICMP status 5"},
	}
	for st, want := range cases {
		if got := mapICMPStatus(st, a, 1); got != want {
			t.Errorf("status %d: got %+v want %+v", st, got, want)
		}
	}
	if o, ok := mapUDPError(10052, a, 1); !ok || o.Tag != outTimeExceeded {
		t.Error("10052")
	}
	if o, ok := mapUDPError(10054, a, 1); !ok || o.Tag != outUnreachable || o.Code != 3 {
		t.Error("10054")
	}
	if o, ok := mapUDPError(10065, a, 1); !ok || o.Code != 1 {
		t.Error("10065")
	}
	if o, ok := mapUDPError(10051, a, 1); !ok || o.Code != 0 || o.Tag != outUnreachable {
		t.Error("10051")
	}
	if o, ok := mapUDPError(10060, a, 1); !ok || o.Tag != outTimeout {
		t.Error("10060")
	}
	if _, ok := mapUDPError(1, a, 1); ok {
		t.Error("other error")
	}
}

func TestChooseAddr(t *testing.T) {
	v4 := netip.MustParseAddr("192.0.2.7")
	v4b := netip.MustParseAddr("192.0.2.8")
	v6 := netip.MustParseAddr("2001:db8::7")
	list := []netip.Addr{v6, v4, v4b}
	if a, _ := chooseAddr(list, "auto", netip.Addr{}); a != v4 {
		t.Error("auto must prefer v4")
	}
	if a, _ := chooseAddr(list, "auto", v4b); a != v4b {
		t.Error("must keep the current address")
	}
	if a, _ := chooseAddr(list, "v6", v4); a != v6 {
		t.Error("v6")
	}
	if _, ok := chooseAddr([]netip.Addr{v4}, "v6", netip.Addr{}); ok {
		t.Error("no v6")
	}
	if udpWait(3e9, 0) != 5e8 || udpWait(3e9, 1e9) != 3e9 || udpWait(3e8, 0) != 3e8 {
		t.Error("udpWait")
	}
}
