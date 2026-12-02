#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif
import Dispatch
import Synchronization

/// Time source of the agent. Tests use a fake.
public protocol AgentClock: Sendable {
    /// Monotonic seconds. Lease and deadline use this.
    func monotonic() -> Double
    /// Unix seconds.
    func wallTime() -> Double
}

public struct SystemAgentClock: AgentClock {
    public init() {}

    public func monotonic() -> Double { Double(Platform.monotonicNanos()) / 1e9 }

    public func wallTime() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }
}

/// The logic of `hoptrace-agent`, without any I/O of its own: input arrives through
/// `handle...`, output leaves through the `write` sink. The process code is in `main.swift`.
///
/// Threads: the caller feeds input (reader thread) and calls `checkTimers()` (timer loop).
/// One task applies configurations and stops sessions, one after the other. One writer
/// (a serial dispatch queue) drains the send queue into `write`. A blocked `write`
/// stops only the writer: probing, timers and the queue limit keep working.
public final class AgentRuntime: Sendable {
    public struct Info: Sendable {
        public var agentVersion: String
        public var os: String
        public var arch: String
        public var pid: Int32
        public var icmpPermitted: Bool
        public var binarySHA256: String?

        public init(agentVersion: String, os: String, arch: String, pid: Int32, icmpPermitted: Bool, binarySHA256: String?) {
            self.agentVersion = agentVersion
            self.os = os
            self.arch = arch
            self.pid = pid
            self.icmpPermitted = icmpPermitted
            self.binarySHA256 = binarySHA256
        }
    }

    public static let maxTargets = 50
    public static let minInterval = 0.5
    public static let supportedVersions = [AgentWire.protocolVersion]

    private enum Job: Sendable {
        case config(AgentConfig)
        case finish(AgentBye?)
    }

    private struct QueuedFrame {
        var frame: AgentWire.Frame
        /// Sequence number of a `round` or `routeChange` frame (these can be dropped).
        var seq: UInt64?
        var isBye: Bool
        var size: Int { frame.body.count + 5 }
    }

    private struct Queue {
        var frames: [QueuedFrame] = []
        var head = 0
        var bytes = 0
        var seq: UInt64 = 0
        var gap: (first: UInt64, last: UInt64)?
        var draining = false
        /// No frame is accepted any more (the bye frame is queued).
        var closed = false
    }

    private struct Timers {
        var lastPing: Double
        var deadline: Double
        var finishing = false
    }

    private let runID: String
    private let lease: Double
    private let clock: any AgentClock
    private let prober: any Prober
    private let info: Info
    private let queueLimit: Int
    private let write: @Sendable (AgentWire.Frame) -> Bool
    private let shutdownProber: @Sendable () -> Void
    private let onFinish: @Sendable () -> Void

    private let queue = Mutex(Queue())
    private let timers: Mutex<Timers>
    private let reader = Mutex(AgentWire.Reader(expectMagic: false))
    private let finished = Mutex(false)
    private let budget = ResponderBudget()
    private let writerQueue = DispatchQueue(label: "hoptrace.agent.writer")
    private let jobs: AsyncStream<Job>.Continuation

    /// - Parameters:
    ///   - write: Sends one frame to the app. False = the stream is broken; the agent ends.
    ///   - shutdownProber: Called once, after all sessions stopped.
    ///   - onFinish: Called once, after the bye frame was written (or the stream broke).
    public init(runID: String, lease: Double = 30, maxDuration: Double, clock: any AgentClock = SystemAgentClock(),
                prober: any Prober, info: Info, queueLimit: Int = 4 << 20,
                write: @escaping @Sendable (AgentWire.Frame) -> Bool,
                shutdownProber: @escaping @Sendable () -> Void = {},
                onFinish: @escaping @Sendable () -> Void) {
        self.runID = runID
        self.lease = lease
        self.clock = clock
        self.prober = prober
        self.info = info
        self.queueLimit = queueLimit
        self.write = write
        self.shutdownProber = shutdownProber
        self.onFinish = onFinish
        let now = clock.monotonic()
        timers = Mutex(Timers(lastPing: now, deadline: now + maxDuration))
        let (stream, continuation) = AsyncStream<Job>.makeStream()
        jobs = continuation
        Task { [self] in await self.runJobs(stream) }
    }

    /// True after the agent decided to end. Input is ignored from then on.
    public var isFinishing: Bool { timers.withLock { $0.finishing } }

    // MARK: Input

    /// Input bytes from stdin.
    public func handleInput(_ bytes: some Sequence<UInt8>) {
        let result = reader.withLock { r in Result { try r.feed(bytes) } }
        switch result {
        case .success(let frames): for f in frames { handle(frame: f) }
        case .failure(let error): finish(AgentBye(reason: .error, message: "bad input: \(error)"))
        }
    }

    /// End of file on stdin.
    public func inputEnded() {
        finish(AgentBye(reason: .stdinClosed))
    }

    public func handle(frame: AgentWire.Frame) {
        do {
            guard let message = try AgentMessage(frame: frame) else { return }
            handle(message)
        } catch {
            send(.event(AgentEvent(kind: .warning, target: nil, message: "bad frame: \(error)")))
        }
    }

    public func handle(_ message: AgentMessage) {
        guard !isFinishing else { return }
        switch message {
        case .hello(let hello):
            guard let v = Self.supportedVersions.filter({ hello.versions.contains($0) }).max() else {
                finish(AgentBye(reason: .error, message: "no common protocol version"))
                return
            }
            send(.helloReply(AgentHelloReply(version: v, agentVersion: info.agentVersion, runID: runID, os: info.os,
                                             arch: info.arch, pid: info.pid, icmpPermitted: info.icmpPermitted,
                                             binarySHA256: info.binarySHA256)))
        case .config(let config):
            jobs.yield(.config(config))
        case .ping(let ping):
            let now = clock.monotonic()
            timers.withLock { t in
                t.lastPing = now
                if let d = ping.deadline { t.deadline = now + d }
            }
        case .timeProbe(let p):
            send(.timeReply(AgentTimeReply(id: p.id, appTime: p.appTime, agentTime: clock.wallTime())))
        case .stop:
            finish(AgentBye(reason: .stop))
        case .helloReply, .configApplied, .round, .routeChange, .rawRound, .event, .gap, .timeReply, .bye:
            break
        }
    }

    // MARK: Timers

    /// Checks lease and deadline. The real loop calls it about once a second.
    public func checkTimers() {
        let now = clock.monotonic()
        let reason: AgentBye.Reason? = timers.withLock { t in
            if t.finishing { return nil }
            if now >= t.deadline { return .deadline }
            if now - t.lastPing >= lease { return .lease }
            return nil
        }
        if let reason { finish(AgentBye(reason: reason)) }
    }

    // MARK: Finish

    /// Starts the end of the run. `bye` nil: no bye frame (the output is broken).
    private func finish(_ bye: AgentBye?) {
        let first = timers.withLock { t in
            if t.finishing { return false }
            t.finishing = true
            return true
        }
        if first { jobs.yield(.finish(bye)) }
    }

    // MARK: Jobs

    private func runJobs(_ stream: AsyncStream<Job>) async {
        var running: [UUID: (config: TargetConfig, session: TraceSession)] = [:]
        for await job in stream {
            switch job {
            case .config(let config):
                // A config that arrives after the end is ignored.
                if isFinishing { continue }
                await apply(config, to: &running)
            case .finish(let bye):
                for (id, entry) in running {
                    await entry.session.stop()
                    prober.release(flow: id)
                }
                running.removeAll()
                shutdownProber()
                if let bye {
                    close(with: bye)
                } else {
                    dropQueue()
                    callOnFinish()
                }
                jobs.finish()
                return
            }
        }
    }

    private func apply(_ config: AgentConfig, to running: inout [UUID: (config: TargetConfig, session: TraceSession)]) async {
        var errors: [String: String] = [:]
        var wanted: [TargetConfig] = []
        var seen = Set<UUID>()
        for (index, target) in config.targets.enumerated() {
            if index >= Self.maxTargets {
                errors[target.id.uuidString] = "too many targets (maximum \(Self.maxTargets))"
            } else if target.interval < Self.minInterval {
                errors[target.id.uuidString] = "interval too short (minimum \(Self.minInterval) s)"
            } else if !seen.insert(target.id).inserted {
                errors[target.id.uuidString] = "duplicate target id"
            } else if !target.paused {
                wanted.append(target)
            }
        }
        budget.configure(rate: config.settings.sharedHopBudget, burst: config.settings.sharedHopBurst)
        let wantedIDs = Set(wanted.map(\.id))
        for (id, entry) in running where !wantedIDs.contains(id) || wanted.first(where: { $0.id == id }) != entry.config {
            await entry.session.stop()
            prober.release(flow: id)
            running[id] = nil
        }
        for target in wanted {
            if let entry = running[target.id] {
                await entry.session.update(settings: config.settings)
                continue
            }
            let id = target.id
            let session = TraceSession(config: target, prober: prober, budget: budget, settings: config.settings) { [self] event in
                handle(event, from: id)
            }
            running[id] = (target, session)
            await session.start()
        }
        send(.configApplied(AgentConfigApplied(configVersion: config.configVersion, errors: errors)))
    }

    private func handle(_ event: SessionEvent, from target: UUID) {
        switch event {
        case .round(let r): sendData(.round(seq: 0, target: target, r))
        case .routeChange(let c): sendData(.routeChange(seq: 0, target: target, c))
        case .resolved(let ip): send(.event(AgentEvent(kind: .resolved, target: target, message: ip.description)))
        case .resolveFailed(let m): send(.event(AgentEvent(kind: .resolveFailed, target: target, message: m)))
        case .sendError(let m): send(.event(AgentEvent(kind: .sendError, target: target, message: m)))
        }
    }

    // MARK: Send queue

    /// Queues a control frame. Not dropped, even when the queue is full.
    private func send(_ message: AgentMessage) {
        enqueue(QueuedFrame(frame: message.frame, seq: nil, isBye: false))
    }

    /// Queues a `round` or `routeChange` frame with the next sequence number.
    func sendDataForTest(_ message: AgentMessage) { sendData(message) }

    private func sendData(_ message: AgentMessage) {
        if isFinishing { return }
        let accepted: Bool = queue.withLock { q in
            if q.closed { return false }
            q.seq += 1
            let seq = q.seq
            let numbered: AgentMessage
            switch message {
            case let .round(_, target, r): numbered = .round(seq: seq, target: target, r)
            case let .routeChange(_, target, c): numbered = .routeChange(seq: seq, target: target, c)
            default: return false
            }
            push(QueuedFrame(frame: numbered.frame, seq: seq, isBye: false), into: &q)
            return true
        }
        if accepted { kick() }
    }

    private func close(with bye: AgentBye) {
        enqueue(QueuedFrame(frame: AgentMessage.bye(bye).frame, seq: nil, isBye: true), closing: true)
    }

    private func enqueue(_ item: QueuedFrame, closing: Bool = false) {
        let accepted = queue.withLock { q in
            if q.closed { return false }
            push(item, into: &q)
            if closing { q.closed = true }
            return true
        }
        if accepted { kick() }
    }

    /// Adds a frame. When the queue is over the limit, drops the oldest data frames.
    private func push(_ item: QueuedFrame, into q: inout Queue) {
        q.frames.append(item)
        q.bytes += item.size
        guard q.bytes > queueLimit else { return }
        // Drop down to 3/4 of the limit, so the scan does not run for every frame.
        let target = queueLimit / 4 * 3
        var kept: [QueuedFrame] = []
        kept.reserveCapacity(q.frames.count - q.head)
        var bytes = 0
        var dropped: (first: UInt64, last: UInt64)?
        var total = q.bytes
        for entry in q.frames[q.head...] {
            if total > target, let seq = entry.seq {
                total -= entry.size
                dropped = (dropped?.first ?? seq, seq)
            } else {
                kept.append(entry)
                bytes += entry.size
            }
        }
        q.frames = kept
        q.head = 0
        q.bytes = bytes
        if let d = dropped { q.gap = (q.gap?.first ?? d.first, d.last) }
    }

    private func kick() {
        let start = queue.withLock { q in
            if q.draining { return false }
            q.draining = true
            return true
        }
        if start { writerQueue.async { [self] in drain() } }
    }

    private func nextFrame() -> QueuedFrame? {
        queue.withLock { q in
            if let g = q.gap {
                q.gap = nil
                return QueuedFrame(frame: AgentMessage.gap(AgentGap(first: g.first, last: g.last)).frame, seq: nil, isBye: false)
            }
            guard q.head < q.frames.count else {
                q.draining = false
                return nil
            }
            let item = q.frames[q.head]
            q.head += 1
            q.bytes -= item.size
            if q.head > 256 {
                q.frames.removeFirst(q.head)
                q.head = 0
            }
            return item
        }
    }

    private func dropQueue() {
        queue.withLock { q in
            q.closed = true
            q.draining = false
            q.frames.removeAll()
            q.head = 0
            q.bytes = 0
            q.gap = nil
        }
    }

    private func callOnFinish() {
        let first = finished.withLock { f in
            if f { return false }
            f = true
            return true
        }
        if first { onFinish() }
    }

    private func drain() {
        while let item = nextFrame() {
            let ok = write(item.frame)
            if item.isBye {
                callOnFinish()
                return
            }
            if !ok {
                // The output is broken. No bye frame is possible.
                dropQueue()
                finish(nil)
                callOnFinish()
                return
            }
        }
    }
}
