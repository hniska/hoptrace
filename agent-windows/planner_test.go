package main

import (
	"net/netip"
	"testing"
)

var testDest = netip.MustParseAddr("192.0.2.7")

func hop(n int) netip.Addr { return netip.AddrFrom4([4]byte{10, 0, 0, byte(n)}) }

// path makes outcomes for a path of n hops. The destination is at TTL n.
// If silent, the destination does not answer. limit is the number of outcomes.
func path(limit, n int, silent bool) []Outcome {
	out := make([]Outcome, limit)
	for i := range out {
		ttl := i + 1
		switch {
		case ttl < n:
			out[i] = Outcome{Tag: outTimeExceeded, Addr: hop(ttl), RTT: 1}
		case ttl == n && !silent:
			out[i] = Outcome{Tag: outEchoReply, Addr: testDest, RTT: 1}
		default:
			out[i] = Outcome{Tag: outTimeout}
		}
	}
	return out
}

func TestPlannerDiscoveryToKnownDestination(t *testing.T) {
	s := defaultSettings()
	p := newPlanner()
	if p.probeLimit("icmp", s) != 30 {
		t.Fatal("discovery must probe the cap")
	}
	p.begin(100)
	p.finish(path(30, 5, false), testDest, 100, s)
	if p.knownDestTTL != 5 || p.discovery || p.probeLimit("icmp", s) != 5 {
		t.Fatalf("state: %+v", p)
	}
	if p.lastAnsweredTTL != 5 {
		t.Fatalf("last answered %d", p.lastAnsweredTTL)
	}
}

func TestPlannerUDPCap(t *testing.T) {
	s := defaultSettings()
	p := newPlanner()
	s.MaxHops = 40
	if p.probeLimit("udp", s) != 31 {
		t.Fatal("udp cap")
	}
	s.MaxHops = 40
	if p.probeLimit("icmp", s) != 40 {
		t.Fatal("icmp has no udp cap")
	}
	s.MaxHops = 10
	if p.probeLimit("udp", s) != 10 {
		t.Fatal("max hops below the udp cap")
	}
}

func TestPlannerUnreachableFromDestination(t *testing.T) {
	s := defaultSettings()
	p := newPlanner()
	o := path(30, 4, true)
	o[3] = Outcome{Tag: outUnreachable, Code: 3, Addr: testDest}
	p.begin(0)
	p.finish(o, testDest, 0, s)
	if p.knownDestTTL != 4 {
		t.Fatalf("known %d", p.knownDestTTL)
	}
	// Unreachable from a router is not the destination.
	p2 := newPlanner()
	o = path(30, 4, true)
	o[3] = Outcome{Tag: outUnreachable, Code: 1, Addr: hop(4)}
	p2.finish(o, testDest, 0, s)
	if p2.knownDestTTL != 0 {
		t.Fatal("router unreachable must not set the destination")
	}
}

func TestPlannerPathGotLonger(t *testing.T) {
	s := defaultSettings()
	p := newPlanner()
	p.begin(0)
	p.finish(path(30, 5, false), testDest, 0, s)
	// The path is now 7 hops. The round has 5 outcomes, the last is Time Exceeded.
	p.begin(2)
	p.finish(path(5, 7, false), testDest, 2, s)
	if !p.discovery || p.knownDestTTL != 5 {
		t.Fatalf("state: %+v", p)
	}
	if p.probeLimit("icmp", s) != 30 {
		t.Fatal("discovery must probe the cap")
	}
	p.begin(4)
	p.finish(path(30, 7, false), testDest, 4, s)
	if p.knownDestTTL != 7 || p.discovery {
		t.Fatalf("state: %+v", p)
	}
}

func TestPlannerSilentDestination(t *testing.T) {
	s := defaultSettings()
	s.SilentAfterRounds = 3
	p := newPlanner()
	p.begin(0)
	p.finish(path(30, 5, true), testDest, 0, s) // No destination: discovery ends.
	if p.discovery || p.knownDestTTL != 0 {
		t.Fatalf("state: %+v", p)
	}
	// Last answered is TTL 4: the limit is 4 + 3.
	if p.probeLimit("icmp", s) != 7 {
		t.Fatalf("limit %d", p.probeLimit("icmp", s))
	}
	p2 := newPlanner()
	p2.begin(0)
	p2.finish(path(30, 5, false), testDest, 0, s)
	for i := 1; i <= 2; i++ {
		p2.begin(float64(i))
		p2.finish(path(5, 5, true), testDest, float64(i), s)
		if p2.knownDestTTL != 5 {
			t.Fatalf("round %d: known %d", i, p2.knownDestTTL)
		}
	}
	p2.begin(3)
	p2.finish(path(5, 5, true), testDest, 3, s)
	if p2.knownDestTTL != 0 {
		t.Fatal("destination must count as silent")
	}
	if p2.probeLimit("icmp", s) != 7 { // lastAnswered 4 + 3
		t.Fatalf("limit %d", p2.probeLimit("icmp", s))
	}
}

func TestPlannerRediscovery(t *testing.T) {
	s := defaultSettings()
	s.SilentAfterRounds = 1
	p := newPlanner()
	p.begin(0)
	p.finish(path(30, 5, true), testDest, 0, s)
	if p.discovery {
		t.Fatal("no discovery right after")
	}
	p.begin(30)
	p.finish(path(7, 5, true), testDest, 30, s)
	if p.discovery {
		t.Fatal("too early")
	}
	p.begin(61)
	p.finish(path(7, 5, true), testDest, 61, s)
	if !p.discovery {
		t.Fatal("rediscovery after 60 s")
	}
	p.begin(61.5)
	if p.lastDiscovery != 61.5 {
		t.Fatal("begin must store the discovery time")
	}
}

func TestPlannerReset(t *testing.T) {
	s := defaultSettings()
	p := newPlanner()
	p.finish(path(30, 5, false), testDest, 0, s)
	p.reset()
	if !p.discovery || p.knownDestTTL != 0 {
		t.Fatal("reset")
	}
}

func TestBudget(t *testing.T) {
	b := newBudget(1, 3)
	r := netip.MustParseAddr("10.0.0.1")
	for i := 0; i < 3; i++ {
		if !b.take(r, 100) {
			t.Fatalf("burst token %d", i)
		}
	}
	if b.take(r, 100) {
		t.Fatal("budget must be used up")
	}
	if !b.take(netip.MustParseAddr("10.0.0.2"), 100) {
		t.Fatal("other router has its own bucket")
	}
	if !b.take(r, 101.5) {
		t.Fatal("token comes back with time")
	}
	if b.take(r, 101.5) {
		t.Fatal("only one token")
	}
	b.configure(0, 3)
	if !b.take(r, 101.5) {
		t.Fatal("rate 0 means no limit")
	}
}
