package main

import "net/netip"

const udpMaxTTL = 31

// Planner keeps the path length state of one target. It decides how many TTLs
// the next round probes. It mirrors TraceSession in the Mac app.
type Planner struct {
	knownDestTTL      int // 0 = not known
	lastAnsweredTTL   int
	discovery         bool
	lastDiscovery     float64 // Unix seconds
	roundsWithoutDest int
}

func newPlanner() Planner {
	return Planner{discovery: true, lastDiscovery: -1e18}
}

// reset is for a new destination address: the path is not known again.
func (p *Planner) reset() {
	p.knownDestTTL = 0
	p.discovery = true
}

func (p *Planner) probeLimit(proto string, s EngineSettings) int {
	cap := s.MaxHops
	if proto == "udp" {
		cap = min(cap, udpMaxTTL)
	}
	cap = max(1, min(cap, 255))
	if p.discovery {
		return cap
	}
	if p.knownDestTTL > 0 {
		return min(cap, p.knownDestTTL)
	}
	return min(cap, max(p.lastAnsweredTTL+3, 4))
}

// begin is called at the start of each round.
func (p *Planner) begin(t float64) {
	if p.discovery {
		p.lastDiscovery = t
	}
}

func isReply(o Outcome) bool {
	return o.Tag == outEchoReply || o.Tag == outTimeExceeded || o.Tag == outUnreachable
}

// destinationTTL is the first TTL that shows the destination (0 = none).
func destinationTTL(outcomes []Outcome, dest netip.Addr) int {
	for i, o := range outcomes {
		if o.Tag == outEchoReply || (o.Tag == outUnreachable && o.Addr.Unmap() == dest.Unmap()) {
			return i + 1
		}
	}
	return 0
}

// finish updates the state after a round. t is the start time of the round.
func (p *Planner) finish(outcomes []Outcome, dest netip.Addr, t float64, s EngineSettings) {
	destTTL := destinationTTL(outcomes, dest)
	hops := outcomes
	if destTTL > 0 {
		hops = outcomes[:destTTL]
	}
	for i := len(hops) - 1; i >= 0; i-- {
		if isReply(hops[i]) {
			p.lastAnsweredTTL = i + 1
			break
		}
	}
	if destTTL > 0 {
		p.knownDestTTL = destTTL
		p.discovery = false
		p.roundsWithoutDest = 0
		return
	}
	p.roundsWithoutDest++
	k := p.knownDestTTL
	if k > 0 && k <= len(outcomes) && isReply(outcomes[k-1]) &&
		outcomes[k-1].Addr.Unmap() != dest.Unmap() && outcomes[k-1].Tag != outUnreachable {
		// Time Exceeded at the old destination TTL: the path became longer.
		p.discovery = true
	} else if p.discovery {
		p.discovery = false
	}
	if p.roundsWithoutDest >= s.SilentAfterRounds {
		p.knownDestTTL = 0
	}
	if p.knownDestTTL == 0 && t-p.lastDiscovery >= s.RediscoverySeconds {
		p.discovery = true
	}
}
