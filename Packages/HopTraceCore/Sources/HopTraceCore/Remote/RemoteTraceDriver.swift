#if os(macOS)
import Foundation
import Observation

/// A remote place where measurements come from. "This Mac" is not a `TraceSource`:
/// its targets have no `sourceID`.
public struct TraceSource: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// Name in the app, for example "office-pi".
    public var name: String
    /// SSH host: an alias from `~/.ssh/config` or `user@host`.
    public var host: String
    /// End of the measurement. nil = until stopped.
    public var until: Date?
    /// True after a start, false after a stop by the user.
    public var active: Bool

    public init(id: UUID = UUID(), name: String, host: String, until: Date? = nil, active: Bool = true) {
        self.id = id
        self.name = name
        self.host = host
        self.until = until
        self.active = active
    }
}

/// One run of the remote agent. `RemoteRun` is the real one; tests use a fake.
public protocol RemoteRunning: AnyObject, Sendable {
    var runID: String { get }
    func run() async -> RemoteRun.State
    func stop()
    func reconfigure(targets: [TargetConfig], settings: EngineSettings)
}

extension RemoteRun: RemoteRunning {}

/// Callbacks of one run. They can come from any thread.
public struct RemoteRunCallbacks: Sendable {
    public var onEvent: @Sendable (UUID, SessionEvent) -> Void
    public var onState: @Sendable (RemoteRun.State) -> Void
    public var onLog: @Sendable (String) -> Void
    public var onClock: @Sendable (RemoteRun.ClockOffset) -> Void
}

/// Runs the targets of one remote source in one agent run (`RemoteRun`).
///
/// The first started target starts a run. More targets, stopped targets and new settings
/// go to the running agent as a new configuration. When the last target stops, the run
/// stops. When a run fails (connection lost, lease, Mac sleep), the driver starts a new
/// run after a delay: 5 s, 10 s, 20 s, then each 60 s. A permanent error (host key,
/// login, no agent for the host) stops the retries.
@MainActor
@Observable
public final class RemoteTraceDriver: TraceDriver {
    public enum Phase: Equatable, Sendable {
        /// No target runs.
        case idle
        case connecting
        case uploading
        case starting
        case live
        case stopping
        /// The last run failed. The next run starts at `retryAt`.
        case waiting(retryAt: Date, reason: String)
        /// No more retries (permanent error). A new start of a target tries again.
        case failed(String)
        /// The selected duration ended.
        case ended(String)
    }

    public struct LogLine: Identifiable, Sendable, Equatable {
        public var id: Int
        public var time: Date
        public var text: String
    }

    public typealias RunFactory = @MainActor (_ targets: [TargetConfig], _ settings: EngineSettings,
                                              _ maxDuration: Int, _ callbacks: RemoteRunCallbacks) -> RemoteRunning

    public nonisolated let sourceID: UUID
    public private(set) var phase: Phase = .idle
    /// Newest last. At most `maxLog` lines.
    public private(set) var log: [LogLine] = []
    public private(set) var clock: RemoteRun.ClockOffset?
    public private(set) var runID: String?
    /// End of the measurement (nil = until stopped). The runs stop at this time.
    public var until: Date? {
        didSet { armDeadline() }
    }
    /// Database for the `runs` table (nil when storage is off).
    @ObservationIgnored public var store: HistoryStore?
    /// Delays before the next run after a failure. The last value repeats.
    @ObservationIgnored public var backoff: [Double] = [5, 10, 20, 60]
    /// A run that was live this long resets the delays.
    @ObservationIgnored public var stableAfter: Double = 60
    @ObservationIgnored public var maxLog = 500
    @ObservationIgnored public var onSessionsRestarted: (@MainActor ([UUID]) -> Void)?

    @ObservationIgnored private let makeRun: RunFactory
    @ObservationIgnored private let sleep: @Sendable (Double) async -> Void
    @ObservationIgnored private let routes = Routes()
    @ObservationIgnored private var active: [UUID: TargetConfig] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var settings = EngineSettings()
    @ObservationIgnored private var run: RemoteRunning?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var liveSince: Date?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var syncPending = false
    @ObservationIgnored private var nextLogID = 0
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?

    /// Driver for a real SSH host.
    public convenience init(source: TraceSource, binaries: AgentBinaries, store: HistoryStore?,
                            runner: SSHRunner = SSHRunner()) {
        let host = source.host
        self.init(sourceID: source.id, store: store, makeRun: { targets, settings, maxDuration, cb in
            var options = RemoteRun.Options()
            options.maxDuration = maxDuration
            return RemoteRun(host: host, targets: targets, settings: settings, binaries: binaries, runner: runner,
                             options: options, onEvent: cb.onEvent, onState: cb.onState, onLog: cb.onLog,
                             onClock: cb.onClock)
        })
        until = source.until
    }

    public init(sourceID: UUID, store: HistoryStore?, makeRun: @escaping RunFactory,
                sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.sourceID = sourceID
        self.store = store
        self.makeRun = makeRun
        self.sleep = sleep
    }

    /// Targets that run now, in start order.
    public var targets: [TargetConfig] { order.compactMap { active[$0] } }

    // MARK: TraceDriver

    public func start(_ config: TargetConfig, settings: EngineSettings, emit: @escaping @Sendable (SessionEvent) -> Void) {
        routes.set(config.id, emit)
        if active[config.id] == nil { order.append(config.id) }
        active[config.id] = config
        self.settings = settings
        // After a permanent failure or the end, a new start by the user tries again.
        switch phase {
        case .failed, .ended: attempt = 0; phase = .idle
        default: break
        }
        scheduleSync()
    }

    public func stop(_ id: UUID) {
        routes.remove(id)
        active[id] = nil
        order.removeAll { $0 == id }
        scheduleSync()
    }

    public func release(_ id: UUID) {}

    public func update(settings: EngineSettings) {
        self.settings = settings
        run?.reconfigure(targets: targets, settings: settings)
    }

    /// Starts a new run now when the driver waits for a retry (for example after the Mac
    /// wakes up). Also the "Run Again" action after a permanent failure.
    public func retry() {
        guard run == nil, !active.isEmpty else { return }
        retryTask?.cancel()
        retryTask = nil
        attempt = 0
        launch()
    }

    // MARK: Runs

    /// A restart of a target is a stop and a start in the same main-actor turn. Apply the
    /// changes once, after the turn, so that a restart does not stop the run.
    private func scheduleSync() {
        guard !syncPending else { return }
        syncPending = true
        Task { @MainActor [weak self] in self?.sync() }
    }

    private func sync() {
        syncPending = false
        if active.isEmpty {
            retryTask?.cancel()
            retryTask = nil
            if let run {
                run.stop()
            } else if phase != .idle {
                phase = .idle
            }
            return
        }
        if let run {
            run.reconfigure(targets: targets, settings: settings)
        } else if retryTask == nil {
            switch phase {
            case .idle: launch()
            default: break   // .failed and .ended wait for the user
            }
        }
    }

    private func launch() {
        if let until, until <= Date() {
            phase = .ended("The selected duration ended.")
            return
        }
        generation += 1
        let gen = generation
        let maxDuration = until.map { max(1, Int($0.timeIntervalSinceNow.rounded(.up))) } ?? 24 * 3600
        let routes = self.routes
        let callbacks = RemoteRunCallbacks(
            onEvent: { id, event in routes.emit(id, event) },
            onState: { s in Task { @MainActor [weak self] in self?.runState(s, generation: gen) } },
            onLog: { text in
                let time = Date()
                Task { @MainActor [weak self] in self?.append(text, time: time) }
            },
            onClock: { c in Task { @MainActor [weak self] in self?.runClock(c, generation: gen) } })
        // Each run has new sessions (route IDs from 1).
        onSessionsRestarted?(order)
        let r = makeRun(targets, settings, min(maxDuration, 24 * 3600), callbacks)
        run = r
        runID = r.runID
        liveSince = nil
        phase = .connecting
        append("run \(r.runID): start")
        armDeadline()
        Task { @MainActor [weak self] in
            let end = await r.run()
            self?.runEnded(end, generation: gen)
        }
    }

    /// Stops the run at `until`. The agent also has a deadline, but a new `until` does not
    /// go to an agent that runs now.
    private func armDeadline() {
        deadlineTask?.cancel()
        deadlineTask = nil
        guard let until, run != nil else { return }
        deadlineTask = Task { @MainActor [weak self] in
            let wait = until.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled, let self, let run = self.run, self.until == until else { return }
            self.append("the selected duration ended: stop the run")
            run.stop()
        }
    }

    private func runState(_ s: RemoteRun.State, generation gen: Int) {
        guard gen == generation, run != nil else { return }
        switch s {
        case .connecting: phase = .connecting
        case .uploading: phase = .uploading
        case .starting: phase = .starting
        case .stopping: phase = .stopping
        case .live:
            phase = .live
            liveSince = Date()
            if let runID {
                store?.startRun(RunRecord(id: runID, source: sourceID, start: Date(), end: nil,
                                          clockOffset: clock?.offset ?? 0, clockUncertainty: clock?.uncertainty ?? 0,
                                          endReason: nil))
            }
        case .ended, .failed: break   // runEnded handles the end
        }
    }

    private func runClock(_ c: RemoteRun.ClockOffset, generation gen: Int) {
        guard gen == generation else { return }
        clock = c
        if liveSince != nil, let runID {
            store?.updateRunClock(id: runID, offset: c.offset, uncertainty: c.uncertainty)
        }
    }

    private func runEnded(_ end: RemoteRun.State, generation gen: Int) {
        guard gen == generation else { return }
        run = nil
        var reason: String
        var permanent = false
        switch end {
        case .ended(let m): reason = m
        case let .failed(m, p): reason = m; permanent = p
        default: reason = "The run ended."
        }
        let durationEnded = until.map { $0 <= Date().addingTimeInterval(1) } ?? false
        if durationEnded, !active.isEmpty { reason = "The selected duration ended." }
        append("run \(runID ?? "?"): end: \(reason)")
        if let runID, liveSince != nil {
            store?.endRun(id: runID, time: Date(), reason: reason)
        }
        if let since = liveSince, Date().timeIntervalSince(since) >= stableAfter { attempt = 0 }
        liveSince = nil

        if active.isEmpty {
            phase = .idle
        } else if durationEnded {
            phase = .ended(reason)
        } else if permanent {
            phase = .failed(reason)
        } else {
            let delay = backoff.isEmpty ? 60 : backoff[min(attempt, backoff.count - 1)]
            attempt += 1
            phase = .waiting(retryAt: Date().addingTimeInterval(delay), reason: reason)
            append("next run in \(Int(delay)) s")
            let sleep = self.sleep
            retryTask = Task { @MainActor [weak self] in
                await sleep(delay)
                guard !Task.isCancelled, let self, self.retryTask != nil else { return }
                self.retryTask = nil
                if self.run == nil, !self.active.isEmpty { self.launch() }
            }
        }
    }

    private func append(_ raw: String, time: Date = Date()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        log.append(LogLine(id: nextLogID, time: time, text: text))
        nextLogID += 1
        if log.count > maxLog { log.removeFirst(log.count - maxLog) }
    }
}

/// Target id → emit function. The run calls it from its own thread.
private final class Routes: @unchecked Sendable {
    private let lock = NSLock()
    private var table: [UUID: @Sendable (SessionEvent) -> Void] = [:]

    func set(_ id: UUID, _ emit: @escaping @Sendable (SessionEvent) -> Void) { lock.withLock { table[id] = emit } }
    func remove(_ id: UUID) { lock.withLock { table[id] = nil } }
    func emit(_ id: UUID, _ event: SessionEvent) {
        let f = lock.withLock { table[id] }
        f?(event)
    }
}
#endif
