package main

import (
	"context"
	"net/netip"
	"sync"
	"time"
)

// sessionSink receives the events of a session.
type sessionSink struct {
	resolved      func(target UUID, addr netip.Addr)
	resolveFailed func(target UUID, msg string)
	round         func(target UUID, r RawRound)
}

// Session traces one target all the time: one round (one probe for each TTL)
// for each interval. It does not build records. It sends the raw outcomes.
type Session struct {
	cfg      TargetConfig
	prober   Prober
	budget   *Budget
	sink     sessionSink
	resolver resolveFunc

	ctx    context.Context
	cancel context.CancelFunc

	emitMu  sync.Mutex
	stopped bool

	mu       sync.Mutex // Guards the fields below.
	settings EngineSettings
	address  netip.Addr
	pl       Planner
	lastResp map[int]netip.Addr // Responder at a TTL, from the last round that had it.

	roundIndex uint32 // Only the run loop uses it.
	done       chan struct{}

	resolveRetry time.Duration
}

func newSession(cfg TargetConfig, prober Prober, budget *Budget, settings EngineSettings,
	resolver resolveFunc, sink sessionSink) *Session {
	ctx, cancel := context.WithCancel(context.Background())
	return &Session{
		cfg: cfg, prober: prober, budget: budget, sink: sink, resolver: resolver,
		ctx: ctx, cancel: cancel, settings: settings, pl: newPlanner(),
		lastResp: map[int]netip.Addr{}, done: make(chan struct{}), resolveRetry: 5 * time.Second,
	}
}

func (s *Session) start() { go s.run() }

// stop ends the session. After it returns, the session sends no more events.
// A probe that is blocked in the system is not waited for.
func (s *Session) stop() {
	s.emitMu.Lock()
	s.stopped = true
	s.emitMu.Unlock()
	s.cancel()
}

func (s *Session) emit(f func()) {
	s.emitMu.Lock()
	defer s.emitMu.Unlock()
	if !s.stopped {
		f()
	}
}

func (s *Session) update(settings EngineSettings) {
	s.mu.Lock()
	s.settings = settings
	s.mu.Unlock()
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return ctx.Err() == nil
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return true
	case <-ctx.Done():
		return false
	}
}

func (s *Session) resolve() {
	s.mu.Lock()
	cur := s.address
	s.mu.Unlock()
	ip, err := resolveHost(s.resolver, s.cfg.Host, s.cfg.Family, cur)
	if err != nil {
		if !cur.IsValid() {
			s.emit(func() { s.sink.resolveFailed(s.cfg.ID, err.Error()) })
		}
		return
	}
	if ip == cur {
		return
	}
	s.mu.Lock()
	if cur.IsValid() {
		// New address: the path is not known again.
		s.pl.reset()
		s.lastResp = map[int]netip.Addr{}
	}
	s.address = ip
	s.mu.Unlock()
	s.emit(func() { s.sink.resolved(s.cfg.ID, ip) })
}

func (s *Session) currentAddress() netip.Addr {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.address
}

func (s *Session) run() {
	defer close(s.done)
	lastResolve := time.Now()
	for s.ctx.Err() == nil && !s.currentAddress().IsValid() {
		s.resolve()
		if !s.currentAddress().IsValid() {
			sleepCtx(s.ctx, s.resolveRetry)
		}
		lastResolve = time.Now()
	}
	_, literal := parseLiteral(s.cfg.Host)
	serial := s.cfg.Proto == "udp"
	next := time.Now()
	for s.ctx.Err() == nil {
		idx := s.roundIndex
		s.roundIndex++
		start := time.Now()
		dest := s.currentAddress()
		if serial {
			s.runRound(idx, start, dest)
		} else {
			go s.runRound(idx, start, dest)
		}
		next = next.Add(time.Duration(max(0.2, s.cfg.Interval) * float64(time.Second)))
		if next.Before(time.Now()) {
			next = time.Now()
		}
		if !sleepCtx(s.ctx, time.Until(next)) {
			return
		}
		if !literal && time.Since(lastResolve) > 300*time.Second {
			lastResolve = time.Now()
			s.resolve()
		}
	}
}

func unixSeconds(t time.Time) float64 { return float64(t.UnixNano()) / 1e9 }

// runRound runs one round and sends the raw result.
func (s *Session) runRound(idx uint32, start time.Time, dest netip.Addr) {
	s.mu.Lock()
	st := s.settings
	limit := s.pl.probeLimit(s.cfg.Proto, st)
	s.pl.begin(unixSeconds(start))
	knownDest := s.pl.knownDestTTL
	expected := make([]netip.Addr, limit+1)
	for ttl := 1; ttl <= limit; ttl++ {
		expected[ttl] = s.lastResp[ttl]
	}
	s.mu.Unlock()

	timeout := time.Duration(int64(st.Timeout*1000)) * time.Millisecond
	outcomes := make([]Outcome, limit)
	for i := range outcomes {
		outcomes[i] = Outcome{Tag: outTimeout}
	}
	one := func(ttl int) Outcome {
		if knownDest > 0 && ttl < knownDest {
			if r := expected[ttl]; r.IsValid() && r != dest {
				if !s.budget.take(r, monoSeconds()) {
					return Outcome{Tag: outNotProbed}
				}
			}
		}
		// A UDP probe to the destination causes an ICMP Port Unreachable, which uses the
		// ICMP rate limit of the destination. An ICMP Echo Reply does not.
		if s.cfg.Proto == "udp" && knownDest > 0 && ttl == knownDest {
			s.budget.charge(dest, monoSeconds())
		}
		return s.prober.Probe(s.ctx, ProbeRequest{
			Dest: dest, TTL: ttl, Round: int(idx), Flow: s.cfg.ID, Proto: s.cfg.Proto,
			UDPPort: s.cfg.UDPPort, Timeout: timeout, PayloadLength: s.cfg.PayloadLength,
		})
	}
	delay := func(ttl int) time.Duration {
		if limit <= 1 {
			return 0
		}
		return time.Duration(st.PacingMs * float64(ttl-1) / float64(limit-1) * float64(time.Millisecond))
	}
	if s.cfg.Proto == "udp" {
		// One probe at a time. The probes above the destination TTL are not sent.
		reached := false
		for ttl := 1; ttl <= limit; ttl++ {
			if reached {
				outcomes[ttl-1] = Outcome{Tag: outNotProbed}
				continue
			}
			if !sleepCtx(s.ctx, time.Until(start.Add(delay(ttl)))) {
				return
			}
			o := one(ttl)
			outcomes[ttl-1] = o
			if o.Tag == outEchoReply || (o.Tag == outUnreachable && o.Addr.Unmap() == dest.Unmap()) {
				reached = true
			}
		}
	} else {
		var wg sync.WaitGroup
		for ttl := 1; ttl <= limit; ttl++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if !sleepCtx(s.ctx, delay(ttl)) {
					return
				}
				outcomes[ttl-1] = one(ttl)
			}()
		}
		wg.Wait()
	}
	// A stop during the round: do not report and do not change the state.
	if s.ctx.Err() != nil {
		return
	}
	s.mu.Lock()
	s.pl.finish(outcomes, dest, unixSeconds(start), s.settings)
	for i, o := range outcomes {
		if isReply(o) {
			s.lastResp[i+1] = o.Addr.Unmap()
		}
	}
	s.mu.Unlock()
	raw := RawRound{Target: s.cfg.ID, Time: unixSeconds(start), Index: idx, Dest: dest, Outcomes: outcomes}
	s.emit(func() { s.sink.round(s.cfg.ID, raw) })
}
