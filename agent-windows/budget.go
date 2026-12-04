package main

import (
	"net/netip"
	"sync"
	"time"
)

// Budget is a token bucket for each intermediate router, shared by all targets.
// Many routers send at most about one ICMP error each second to one peer.
type Budget struct {
	mu      sync.Mutex
	rate    float64
	burst   float64
	buckets map[netip.Addr]*bucket
}

type bucket struct {
	tokens float64
	last   float64
}

func newBudget(rate, burst float64) *Budget {
	return &Budget{rate: rate, burst: burst, buckets: map[netip.Addr]*bucket{}}
}

func (b *Budget) configure(rate, burst float64) {
	b.mu.Lock()
	b.rate, b.burst = rate, max(1, burst)
	b.mu.Unlock()
}

var budgetEpoch = time.Now()

func monoSeconds() float64 { return time.Since(budgetEpoch).Seconds() }

// take uses one token for the responder. False means the budget is used up.
func (b *Budget) take(responder netip.Addr, now float64) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.rate <= 0 {
		return true
	}
	bk := b.buckets[responder]
	if bk == nil {
		bk = &bucket{tokens: b.burst, last: now}
		b.buckets[responder] = bk
	}
	bk.tokens = min(b.burst, bk.tokens+(now-bk.last)*b.rate)
	bk.last = now
	if bk.tokens >= 1 {
		bk.tokens--
		return true
	}
	return false
}

// charge uses one token for the responder also when the budget is used up. A UDP
// probe to the destination causes an ICMP Port Unreachable: it is always sent, but the
// probes of other targets through that router must back off. The debt has a limit of
// one burst.
func (b *Budget) charge(responder netip.Addr, now float64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.rate <= 0 {
		return
	}
	bk := b.buckets[responder]
	if bk == nil {
		bk = &bucket{tokens: b.burst, last: now}
		b.buckets[responder] = bk
	}
	bk.tokens = max(-b.burst, min(b.burst, bk.tokens+(now-bk.last)*b.rate)-1)
	bk.last = now
}
