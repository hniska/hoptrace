package main

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"sync"
	"time"
)

// Clock is the time source of the agent. Tests use a fake.
type Clock interface {
	Monotonic() float64 // Seconds. Lease and deadline use it.
	Wall() float64      // Unix seconds.
}

type systemClock struct{ start time.Time }

func (c systemClock) Monotonic() float64 { return time.Since(c.start).Seconds() }
func (c systemClock) Wall() float64      { return unixSeconds(time.Now()) }

// Info is the data for the helloReply.
type Info struct {
	AgentVersion  string
	OS            string
	Arch          string
	PID           int32
	ICMPPermitted bool
	BinarySHA256  string
}

const (
	maxTargets  = 50
	minInterval = 0.5
)

type queued struct {
	frame Frame
	seq   uint64 // Not 0: a rawRound frame (it can be dropped).
	isBye bool
}

func (q queued) size() int { return len(q.frame.Body) + 5 }

type job struct {
	config *configMsg
	finish bool
	bye    *byeMsg
}

// Runtime is the logic of the agent without I/O of its own. Input comes through
// HandleInput. Output goes to the write function. A blocked write stops only the
// writer goroutine: probing, timers and the queue limit keep working.
type Runtime struct {
	runID      string
	lease      float64
	clock      Clock
	prober     Prober
	info       Info
	queueLimit int
	write      func(Frame) bool
	onFinish   func()
	resolver   resolveFunc
	budget     *Budget

	reader *FrameReader
	readMu sync.Mutex

	jobs chan job

	tmu        sync.Mutex
	lastPing   float64
	deadline   float64
	finishing  bool
	finishOnce sync.Once

	qmu      sync.Mutex
	frames   []queued
	head     int
	qbytes   int
	seq      uint64
	gap      *[2]uint64
	closed   bool
	kickCh   chan struct{}
	fmu      sync.Mutex
	finished bool
}

func newRuntime(runID string, lease, maxDuration float64, clock Clock, prober Prober, info Info,
	queueLimit int, write func(Frame) bool, onFinish func()) *Runtime {
	now := clock.Monotonic()
	rt := &Runtime{
		runID: runID, lease: lease, clock: clock, prober: prober, info: info, queueLimit: queueLimit,
		write: write, onFinish: onFinish, resolver: lookupAddrs, budget: newBudget(1, 6),
		reader: newFrameReader(false), jobs: make(chan job, 256), lastPing: now, deadline: now + maxDuration,
		kickCh: make(chan struct{}, 1),
	}
	return rt
}

// run starts the goroutines. Call it once, after you set the optional fields.
func (rt *Runtime) run() {
	go rt.runJobs()
	go rt.drain()
}

func (rt *Runtime) isFinishing() bool {
	rt.tmu.Lock()
	defer rt.tmu.Unlock()
	return rt.finishing
}

// HandleInput is for bytes from stdin.
func (rt *Runtime) HandleInput(b []byte) {
	rt.readMu.Lock()
	frames, err := rt.reader.Feed(b)
	rt.readMu.Unlock()
	for _, f := range frames {
		rt.handleFrame(f)
	}
	if err != nil {
		rt.finish(&byeMsg{Reason: "error", Message: "bad input: " + err.Error()})
	}
}

// InputEnded is for the end of stdin.
func (rt *Runtime) InputEnded() { rt.finish(&byeMsg{Reason: "stdinClosed"}) }

func (rt *Runtime) handleFrame(f Frame) {
	fail := func(name string, err error) {
		rt.send(jsonFrame(ftEvent, eventMsg{Kind: "warning", Message: fmt.Sprintf("bad frame: %s: %v", name, err)}))
	}
	if rt.isFinishing() {
		return
	}
	switch f.Type {
	case ftHello:
		var m helloMsg
		if err := json.Unmarshal(f.Body, &m); err != nil {
			fail("hello", err)
			return
		}
		ok := false
		for _, v := range m.Versions {
			if v == protocolVer {
				ok = true
			}
		}
		if !ok {
			rt.finish(&byeMsg{Reason: "error", Message: "no common protocol version"})
			return
		}
		rt.send(jsonFrame(ftHelloReply, helloReplyMsg{
			Version: protocolVer, AgentVersion: rt.info.AgentVersion, RunID: rt.runID, OS: rt.info.OS,
			Arch: rt.info.Arch, PID: rt.info.PID, ICMPPermitted: rt.info.ICMPPermitted,
			BinarySHA256: rt.info.BinarySHA256,
		}))
	case ftConfig:
		var m configMsg
		if err := json.Unmarshal(f.Body, &m); err != nil {
			fail("config", err)
			return
		}
		rt.jobs <- job{config: &m}
	case ftPing:
		var m pingMsg
		if err := json.Unmarshal(f.Body, &m); err != nil {
			fail("ping", err)
			return
		}
		now := rt.clock.Monotonic()
		rt.tmu.Lock()
		rt.lastPing = now
		if m.Deadline != nil {
			rt.deadline = now + *m.Deadline
		}
		rt.tmu.Unlock()
	case ftTimeProbe:
		var m timeProbeMsg
		if err := json.Unmarshal(f.Body, &m); err != nil {
			fail("timeProbe", err)
			return
		}
		rt.send(jsonFrame(ftTimeReply, timeReplyMsg{ID: m.ID, AppTime: m.AppTime, AgentTime: rt.clock.Wall()}))
	case ftStop:
		rt.finish(&byeMsg{Reason: "stop"})
	}
	// Other types: skipped.
}

// CheckTimers checks lease and deadline. The real loop calls it about once a second.
func (rt *Runtime) CheckTimers() {
	now := rt.clock.Monotonic()
	rt.tmu.Lock()
	reason := ""
	if !rt.finishing {
		if now >= rt.deadline {
			reason = "deadline"
		} else if now-rt.lastPing >= rt.lease {
			reason = "lease"
		}
	}
	rt.tmu.Unlock()
	if reason != "" {
		rt.finish(&byeMsg{Reason: reason})
	}
}

// finish starts the end of the run. bye nil: no bye frame (the output is broken).
func (rt *Runtime) finish(bye *byeMsg) {
	rt.tmu.Lock()
	first := !rt.finishing
	rt.finishing = true
	rt.tmu.Unlock()
	if first {
		rt.jobs <- job{finish: true, bye: bye}
	}
}

type running struct {
	cfg     TargetConfig
	session *Session
}

func (rt *Runtime) runJobs() {
	active := map[UUID]*running{}
	for j := range rt.jobs {
		if j.finish {
			for id, e := range active {
				e.session.stop()
				rt.prober.Release(id)
			}
			active = nil
			rt.prober.Shutdown()
			if j.bye != nil {
				rt.enqueue(queued{frame: jsonFrame(ftBye, *j.bye), isBye: true}, true)
			} else {
				rt.dropQueue()
				rt.callOnFinish()
			}
			return
		}
		// A config that arrives after the end is ignored.
		if rt.isFinishing() {
			continue
		}
		rt.apply(j.config, active)
	}
}

func (rt *Runtime) apply(c *configMsg, active map[UUID]*running) {
	errs := map[string]string{}
	var wanted []TargetConfig
	seen := map[UUID]bool{}
	for i, t := range c.Targets {
		switch {
		case i >= maxTargets:
			errs[t.ID.String()] = fmt.Sprintf("too many targets (maximum %d)", maxTargets)
		case t.Interval < minInterval:
			errs[t.ID.String()] = fmt.Sprintf("interval too short (minimum %g s)", minInterval)
		case seen[t.ID]:
			errs[t.ID.String()] = "duplicate target id"
		default:
			seen[t.ID] = true
			if !t.Paused {
				wanted = append(wanted, t)
			}
		}
	}
	rt.budget.configure(c.Settings.SharedHopBudget, c.Settings.SharedHopBurst)
	byID := map[UUID]TargetConfig{}
	for _, t := range wanted {
		byID[t.ID] = t
	}
	for id, e := range active {
		if w, ok := byID[id]; !ok || !w.equal(e.cfg) {
			e.session.stop()
			rt.prober.Release(id)
			delete(active, id)
		}
	}
	for _, t := range wanted {
		if e, ok := active[t.ID]; ok {
			e.session.update(c.Settings)
			continue
		}
		s := newSession(t, rt.prober, rt.budget, c.Settings, rt.resolver, sessionSink{
			resolved: func(id UUID, a netip.Addr) {
				rt.send(jsonFrame(ftEvent, eventMsg{Kind: "resolved", Target: &id, Message: a.String()}))
			},
			resolveFailed: func(id UUID, m string) {
				rt.send(jsonFrame(ftEvent, eventMsg{Kind: "resolveFailed", Target: &id, Message: m}))
			},
			round: func(id UUID, r RawRound) { rt.sendRound(r) },
		})
		active[t.ID] = &running{cfg: t, session: s}
		s.start()
	}
	rt.send(jsonFrame(ftConfigApplied, configAppliedMsg{ConfigVersion: c.ConfigVersion, Errors: errs}))
}

// ---- send queue ----

// send queues a control frame. It is not dropped, even when the queue is full.
func (rt *Runtime) send(f Frame) { rt.enqueue(queued{frame: f}, false) }

// sendRound queues a rawRound frame with the next sequence number.
func (rt *Runtime) sendRound(r RawRound) {
	if rt.isFinishing() {
		return
	}
	rt.qmu.Lock()
	if rt.closed {
		rt.qmu.Unlock()
		return
	}
	rt.seq++
	seq := rt.seq
	rt.push(queued{frame: Frame{Type: ftRawRound, Body: encodeRawRound(seq, r)}, seq: seq})
	rt.qmu.Unlock()
	rt.kick()
}

func (rt *Runtime) enqueue(item queued, closing bool) {
	rt.qmu.Lock()
	if rt.closed {
		rt.qmu.Unlock()
		return
	}
	rt.push(item)
	if closing {
		rt.closed = true
	}
	rt.qmu.Unlock()
	rt.kick()
}

// push adds a frame. When the queue is over the limit, it drops the oldest data frames.
// The caller holds qmu.
func (rt *Runtime) push(item queued) {
	rt.frames = append(rt.frames, item)
	rt.qbytes += item.size()
	if rt.qbytes <= rt.queueLimit {
		return
	}
	// Drop down to 3/4 of the limit, so the scan does not run for each frame.
	target := rt.queueLimit / 4 * 3
	kept := make([]queued, 0, len(rt.frames)-rt.head)
	bytes := 0
	total := rt.qbytes
	var first, last uint64
	dropped := false
	for _, e := range rt.frames[rt.head:] {
		if total > target && e.seq != 0 {
			total -= e.size()
			if !dropped {
				first = e.seq
			}
			last = e.seq
			dropped = true
		} else {
			kept = append(kept, e)
			bytes += e.size()
		}
	}
	rt.frames, rt.head, rt.qbytes = kept, 0, bytes
	if dropped {
		if rt.gap != nil {
			first = rt.gap[0]
		}
		rt.gap = &[2]uint64{first, last}
	}
}

func (rt *Runtime) kick() {
	select {
	case rt.kickCh <- struct{}{}:
	default:
	}
}

func (rt *Runtime) nextFrame() (queued, bool) {
	rt.qmu.Lock()
	defer rt.qmu.Unlock()
	if rt.gap != nil {
		g := *rt.gap
		rt.gap = nil
		return queued{frame: jsonFrame(ftGap, gapMsg{First: g[0], Last: g[1]})}, true
	}
	if rt.head >= len(rt.frames) {
		return queued{}, false
	}
	item := rt.frames[rt.head]
	rt.head++
	rt.qbytes -= item.size()
	if rt.head > 256 {
		rt.frames = append([]queued(nil), rt.frames[rt.head:]...)
		rt.head = 0
	}
	return item, true
}

func (rt *Runtime) dropQueue() {
	rt.qmu.Lock()
	rt.closed = true
	rt.frames, rt.head, rt.qbytes, rt.gap = nil, 0, 0, nil
	rt.qmu.Unlock()
}

func (rt *Runtime) callOnFinish() {
	rt.fmu.Lock()
	first := !rt.finished
	rt.finished = true
	rt.fmu.Unlock()
	if first {
		rt.onFinish()
	}
}

// drain is the writer goroutine.
func (rt *Runtime) drain() {
	for {
		item, ok := rt.nextFrame()
		if !ok {
			<-rt.kickCh
			continue
		}
		okWrite := rt.write(item.frame)
		if item.isBye {
			rt.callOnFinish()
			return
		}
		if !okWrite {
			// The output is broken. A bye frame is not possible.
			rt.dropQueue()
			rt.finish(nil)
			rt.callOnFinish()
			return
		}
	}
}
