#if canImport(SQLite3)
import Foundation

/// Live values of one target, calculated from its rounds.
public struct TargetState: Sendable {
    public var address: IPAddr?
    public var resolveError: String?
    public var sendError: String?
    public var status: TargetStatus = .unknown
    public var lastRTT: Double?
    public var lastLost = false
    public var recentLossPct: Double = 0
    /// Destination RTT of the newest rounds (nil = lost), oldest first.
    public var sparkline: [Double?] = []
    public var routeChanges: [RouteChange] = []
    /// Increases with every new round. Views observe it instead of the history.
    public var revision = 0

    public init() {}
}

/// Records the results of one target: in-memory history, live values and database.
@MainActor
public final class TargetRecorder {
    public nonisolated let id: UUID
    public var config: TargetConfig
    public private(set) var history: RoundHistory
    public private(set) var state = TargetState() {
        didSet { onChange?(state) }
    }
    public var thresholds = StatusThresholds()
    /// Database for long-term data (nil when storage is off).
    public var store: HistoryStore?
    /// Called after each change of `state`.
    public var onChange: ((TargetState) -> Void)?

    /// Session route ID → route ID of this target. Each session starts again at route 1;
    /// the map keeps IDs unique over restarts, and joins a restarted session to the
    /// previous route when the path did not change.
    private var routeMap: [Int: Int] = [:]
    private var maxRouteID = 0

    public var retention: TimeInterval {
        get { history.retention }
        set { history.retention = newValue }
    }

    public init(config: TargetConfig, retention: TimeInterval, store: HistoryStore?) {
        self.config = config
        self.id = config.id
        self.history = RoundHistory(retention: retention)
        self.store = store
        if let ip = IPAddr(config.host) { state.address = ip }
    }

    /// Loads the data of the memory retention time from the database. Call before the start.
    public func restore() async {
        guard let store else { return }
        let id = self.id
        let from = Date().addingTimeInterval(-history.retention)
        let (rounds, changes, maxRoute) = await Task.detached(priority: .userInitiated) {
            (store.rounds(target: id, from: from, to: .distantFuture),
             store.routeChanges(target: id, from: from, to: .distantFuture),
             store.maxRouteID(target: id))
        }.value
        guard history.rounds.isEmpty else { return }
        for r in rounds { history.append(r) }
        for c in changes { history.append(c) }
        maxRouteID = max(maxRouteID, maxRoute)
        var s = state
        s.routeChanges = history.routeChanges
        if let last = rounds.last {
            s.lastLost = last.destination.status == .lost
            s.lastRTT = last.destination.rtt.map(Double.init)
            s.sparkline = rounds.suffix(60).map { $0.destination.rtt.map(Double.init) }
        }
        s.revision += 1
        state = s
    }

    /// Removes the in-memory data. The caller removes the stored data.
    public func clear() {
        history.removeAll()
        routeMap.removeAll()
        var s = state
        s.sendError = nil
        s.routeChanges.removeAll()
        s.sparkline.removeAll()
        s.lastRTT = nil
        s.status = .unknown
        s.revision += 1
        state = s
    }

    /// A new session starts. Its route IDs start again at 1.
    /// A new session starts. Its route IDs start at 1 again, and an earlier send error does
    /// not apply.
    func beginSession() {
        routeMap.removeAll()
        if state.sendError != nil { state.sendError = nil }
    }

    /// The session stopped.
    func sessionStopped() {
        if config.paused { state.status = .unknown }
    }

    private func globalRouteID(for r: RoundRecord) -> Int {
        if let g = routeMap[r.routeID] { return g }
        if let last = history.rounds.last,
           RouteTracker.compatible(RouteTracker.Route(last), RouteTracker.Route(r)) {
            routeMap[r.routeID] = last.routeID
            return last.routeID
        }
        maxRouteID += 1
        routeMap[r.routeID] = maxRouteID
        return maxRouteID
    }

    /// Records one event of the current session. Returns the round or route change with
    /// the route IDs of this target, for the alert hooks.
    func record(_ event: SessionEvent) -> AgentHost.Record? {
        var s = state
        defer { state = s }
        switch event {
        case .resolved(let ip):
            s.address = ip
            s.resolveError = nil
        case .resolveFailed(let msg):
            s.resolveError = msg
        case .sendError(let msg):
            s.sendError = msg
        case .routeChange(var c):
            c.oldRouteID = routeMap[c.oldRouteID] ?? c.oldRouteID
            maxRouteID += 1
            routeMap[c.newRouteID] = maxRouteID
            c.newRouteID = maxRouteID
            history.append(c)
            store?.append(c, target: id)
            s.routeChanges = history.routeChanges
            return .routeChange(c)
        case .round(var r):
            r.routeID = globalRouteID(for: r)
            history.append(r)
            store?.append(r, target: id)
            if s.routeChanges.count != history.routeChanges.count { s.routeChanges = history.routeChanges }
            s.lastLost = r.destination.status == .lost
            s.lastRTT = r.destination.rtt.map(Double.init)
            s.sparkline.append(r.destination.rtt.map(Double.init))
            if s.sparkline.count > 60 { s.sparkline.removeFirst(s.sparkline.count - 60) }
            s.status = Stats.status(history.rounds, now: r.time, thresholds: thresholds)
            let recent = history.window(from: r.time.addingTimeInterval(-300), to: .distantFuture)
            let sent = recent.filter { $0.destination.status == .answered || $0.destination.status == .lost }
            s.recentLossPct = sent.isEmpty ? 0 : Double(sent.filter { $0.destination.status == .lost }.count) / Double(sent.count) * 100
            s.revision += 1
            return .round(r)
        }
        return nil
    }
}

/// Starts and stops the trace sessions of one source. `LocalTraceDriver` runs them on
/// this Mac. A remote driver runs them in an agent on a remote host.
@MainActor
public protocol TraceDriver: AnyObject {
    /// Starts a session. `emit` can be called from any thread.
    func start(_ config: TargetConfig, settings: EngineSettings, emit: @escaping @Sendable (SessionEvent) -> Void)
    func stop(_ id: UUID)
    /// Frees the resources of a target (for example its UDP socket).
    func release(_ id: UUID)
    func update(settings: EngineSettings)
    /// The driver started new sessions for these targets by itself (for example a remote
    /// run after a disconnect). The host then resets the session state of the targets.
    var onSessionsRestarted: (@MainActor ([UUID]) -> Void)? { get set }
}

/// Runs the sessions on this Mac with `TraceSession`.
@MainActor
public final class LocalTraceDriver: TraceDriver {
    private let prober: Prober
    private let budget: ResponderBudget
    private var sessions: [UUID: TraceSession] = [:]

    /// Not used: local sessions do not start again by themselves.
    public var onSessionsRestarted: (@MainActor ([UUID]) -> Void)?

    public init(prober: Prober, budget: ResponderBudget) {
        self.prober = prober
        self.budget = budget
    }

    public func start(_ config: TargetConfig, settings: EngineSettings, emit: @escaping @Sendable (SessionEvent) -> Void) {
        stop(config.id)
        let s = TraceSession(config: config, prober: prober, budget: budget, settings: settings, address: nil, emit: emit)
        sessions[config.id] = s
        Task { await s.start() }
    }

    public func stop(_ id: UUID) {
        if let s = sessions.removeValue(forKey: id) { Task { await s.stop() } }
    }

    public func release(_ id: UUID) {
        prober.release(flow: id)
    }

    public func update(settings: EngineSettings) {
        for s in sessions.values { Task { await s.update(settings: settings) } }
    }
}

/// Runs the targets of one source (the place the measurements come from) and records
/// their results: in-memory history, live values, database and alert hooks.
@MainActor
public final class AgentHost {
    /// A recorded round or route change, with the route IDs of the target.
    public enum Record {
        case round(RoundRecord)
        case routeChange(RouteChange)
    }

    /// nil = this Mac.
    public let sourceID: UUID?
    public private(set) var recorders: [UUID: TargetRecorder] = [:]
    /// Alert hook. Called after the recorder recorded a round or route change.
    public var onRecord: ((TargetRecorder, Record) -> Void)?

    private let driver: TraceDriver
    /// Events of an earlier session of a target (before a stop or restart) are ignored.
    private var generations: [UUID: Int] = [:]

    public init(sourceID: UUID? = nil, driver: TraceDriver) {
        self.sourceID = sourceID
        self.driver = driver
        driver.onSessionsRestarted = { [weak self] ids in
            for id in ids { self?.recorders[id]?.beginSession() }
        }
    }

    @discardableResult
    public func add(_ config: TargetConfig, retention: TimeInterval, store: HistoryStore?) -> TargetRecorder {
        if let old = recorders[config.id] { return old }
        let r = TargetRecorder(config: config, retention: retention, store: store)
        recorders[config.id] = r
        return r
    }

    /// Starts (or starts again) the session of a target with its current configuration.
    public func start(_ id: UUID, settings: EngineSettings, thresholds: StatusThresholds) {
        guard let rec = recorders[id] else { return }
        stop(id)
        rec.thresholds = thresholds
        rec.beginSession()
        let gen = generations[id, default: 0]
        driver.start(rec.config, settings: settings) { [weak self] event in
            Task { @MainActor in self?.deliver(event, target: id, generation: gen) }
        }
    }

    public func stop(_ id: UUID) {
        generations[id, default: 0] += 1
        driver.stop(id)
        recorders[id]?.sessionStopped()
    }

    /// Frees the resources of a target. Call after `stop`.
    public func release(_ id: UUID) {
        driver.release(id)
    }

    /// Stops the target and forgets it.
    public func remove(_ id: UUID) {
        stop(id)
        driver.release(id)
        recorders[id] = nil
        generations[id] = nil
    }

    public func update(settings: EngineSettings) {
        driver.update(settings: settings)
    }

    public func setStore(_ store: HistoryStore?) {
        for r in recorders.values { r.store = store }
    }

    private func deliver(_ event: SessionEvent, target id: UUID, generation gen: Int) {
        guard gen == generations[id, default: 0], let rec = recorders[id] else { return }
        if let record = rec.record(event) { onRecord?(rec, record) }
    }
}
#endif
