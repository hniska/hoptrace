package main

import (
	"context"
	"net/netip"
	"testing"
	"time"
)

// gatewayProber: the gateway hop(1) is TTL 1 of every path. A probe to the gateway
// itself gets Port Unreachable (UDP) or Echo Reply (ICMP) from it.
type gatewayProber struct{}

func (gatewayProber) Probe(ctx context.Context, r ProbeRequest) Outcome {
	if r.Dest == hop(1) {
		if r.Proto == "udp" {
			return Outcome{Tag: outUnreachable, Addr: hop(1), RTT: 1}
		}
		return Outcome{Tag: outEchoReply, Addr: hop(1), RTT: 1}
	}
	if r.TTL < 3 {
		return Outcome{Tag: outTimeExceeded, Addr: hop(r.TTL), RTT: float64(r.TTL)}
	}
	return Outcome{Tag: outEchoReply, Addr: r.Dest, RTT: 3}
}
func (gatewayProber) Release(UUID) {}
func (gatewayProber) Shutdown()    {}

func budgetSession(t *testing.T, id byte, proto string, budget *Budget, last *RawRound) *Session {
	s := defaultSettings()
	s.PacingMs = 0
	s.Timeout = 1
	cfg := TargetConfig{ID: UUID{id}, Proto: proto, UDPPort: 33434, Interval: 1, PayloadLength: 32}
	sess := newSession(cfg, gatewayProber{}, budget, s, nil, sessionSink{
		round: func(_ UUID, r RawRound) { *last = r },
	})
	t.Cleanup(sess.stop)
	return sess
}

// A UDP probe to the destination gets an ICMP Port Unreachable, which uses the same ICMP
// rate limit of that router as Time Exceeded. When the destination is also the first hop
// of other targets (the gateway), its probes must use the shared budget.
func TestUDPDestinationProbesUseTheSharedBudget(t *testing.T) {
	budget := newBudget(0.0001, 2)
	var g, f RawRound
	gateway := budgetSession(t, 1, "udp", budget, &g)
	far := budgetSession(t, 2, "icmp", budget, &f)
	farDest := netip.MustParseAddr("192.0.2.7")
	now := time.Now()
	far.runRound(0, now, farDest)    // discovery: no budget
	gateway.runRound(0, now, hop(1)) // discovery: no budget
	for i := uint32(1); i <= 2; i++ { // uses both tokens of the gateway
		gateway.runRound(i, now, hop(1))
		if g.Outcomes[0].Tag != outUnreachable {
			t.Fatalf("gateway round %d: %v", i, g.Outcomes[0])
		}
	}
	far.runRound(1, now, farDest)
	if f.Outcomes[0].Tag != outNotProbed || f.Outcomes[2].Tag != outEchoReply {
		t.Fatalf("far round: %v", f.Outcomes)
	}
	// The destination probe is always sent, also when the budget is used up.
	gateway.runRound(3, now, hop(1))
	if g.Outcomes[0].Tag != outUnreachable {
		t.Fatalf("gateway round 3: %v", g.Outcomes[0])
	}
}

func TestICMPDestinationProbesDoNotUseTheBudget(t *testing.T) {
	budget := newBudget(0.0001, 1)
	var g RawRound
	gateway := budgetSession(t, 1, "icmp", budget, &g)
	for i := uint32(0); i < 3; i++ {
		gateway.runRound(i, time.Now(), hop(1))
	}
	if !budget.take(hop(1), monoSeconds()) {
		t.Fatal("Echo Reply is not an ICMP error: no token must be used")
	}
}

func TestBudgetChargeCanGoIntoDebt(t *testing.T) {
	b := newBudget(1, 2)
	r := hop(1)
	for i := 0; i < 4; i++ { // 2 tokens, then 2 in debt
		b.charge(r, 0)
	}
	if b.take(r, 2.5) {
		t.Fatal("debt must be paid back first")
	}
	if !b.take(r, 3.0) {
		t.Fatal("token after the debt")
	}
	for i := 0; i < 100; i++ { // the debt has a limit of one burst
		b.charge(r, 10)
	}
	if !b.take(r, 14.0) {
		t.Fatal("debt limit")
	}
}
