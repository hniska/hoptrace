import Foundation
import HopTraceCore
import Observation

/// One monitored target: configuration, live state, in-memory history, and the link to
/// the history database.
@MainActor
@Observable
final class TargetModel: Identifiable {
    var config: TargetConfig
    nonisolated let id: UUID

    private(set) var address: IPAddr?
    private(set) var resolveError: String?
    private(set) var sendError: String?
    private(set) var status: TargetStatus = .unknown
    private(set) var lastRTT: Double?
    private(set) var lastLost = false
    private(set) var recentLossPct: Double = 0
    /// Destination RTT of the newest rounds (nil = lost), oldest first.
    private(set) var sparkline: [Double?] = []
    private(set) var routeChanges: [RouteChange] = []
    /// Increases with every new round. Views observe it instead of the history.
    private(set) var revision = 0

    @ObservationIgnored private(set) var history: RoundHistory
    @ObservationIgnored private var session: TraceSession?
    /// Rounds that finish after a restart belong to the old session and are ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored var thresholds = StatusThresholds()
    /// Session route ID → route ID of this target. Each session starts again at route 1;
    /// the map keeps IDs unique over restarts, and joins a restarted session to the
    /// previous route when the path did not change.
    @ObservationIgnored private var routeMap: [Int: Int] = [:]
    @ObservationIgnored private var maxRouteID = 0
    /// Database for long-term data (nil when storage is off).
    @ObservationIgnored var store: HistoryStore?
    @ObservationIgnored weak var alerts: AlertMonitor?

    var retention: TimeInterval {
        get { history.retention }
        set { history.retention = newValue }
    }

    init(config: TargetConfig, retention: TimeInterval, store: HistoryStore?) {
        self.config = config
        self.id = config.id
        self.history = RoundHistory(retention: retention)
        self.store = store
        if let ip = IPAddr(config.host) { address = ip }
    }

    /// Loads the data of the memory retention time from the database. Call before `start`.
    func restore() async {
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
        routeChanges = history.routeChanges
        if let last = rounds.last {
            lastLost = last.destination.status != .answered
            lastRTT = last.destination.rtt.map(Double.init)
            sparkline = rounds.suffix(60).map { $0.destination.rtt.map(Double.init) }
        }
        revision += 1
    }

    var displayName: String { config.displayName }

    func start(prober: Prober, budget: ResponderBudget, settings: AppSettings) {
        stop()
        thresholds = settings.thresholds
        generation += 1
        routeMap.removeAll()
        let gen = generation
        let s = TraceSession(config: config, prober: prober, budget: budget, settings: settings.engine,
                             address: nil) { [weak self] event in
            Task { @MainActor in self?.handle(event, generation: gen) }
        }
        session = s
        Task { await s.start() }
    }

    func stop() {
        generation += 1
        if let s = session { Task { await s.stop() } }
        session = nil
        if config.paused { status = .unknown }
    }

    func updateEngine(_ e: EngineSettings) {
        if let s = session { Task { await s.update(settings: e) } }
    }

    func clear() {
        history.removeAll()
        sendError = nil
        routeMap.removeAll()
        routeChanges.removeAll()
        sparkline.removeAll()
        alerts?.reset(target: id)
        lastRTT = nil
        status = .unknown
        revision += 1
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

    private func handle(_ event: SessionEvent, generation gen: Int) {
        guard gen == generation else { return }
        switch event {
        case .resolved(let ip):
            address = ip
            resolveError = nil
        case .resolveFailed(let msg):
            resolveError = msg
        case .sendError(let msg):
            sendError = msg
        case .routeChange(var c):
            c.oldRouteID = routeMap[c.oldRouteID] ?? c.oldRouteID
            maxRouteID += 1
            routeMap[c.newRouteID] = maxRouteID
            c.newRouteID = maxRouteID
            history.append(c)
            store?.append(c, target: id)
            routeChanges = history.routeChanges
            alerts?.process(c, target: self)
        case .round(var r):
            r.routeID = globalRouteID(for: r)
            history.append(r)
            store?.append(r, target: id)
            if routeChanges.count != history.routeChanges.count { routeChanges = history.routeChanges }
            lastLost = r.destination.status != .answered
            lastRTT = r.destination.rtt.map(Double.init)
            sparkline.append(r.destination.rtt.map(Double.init))
            if sparkline.count > 60 { sparkline.removeFirst(sparkline.count - 60) }
            status = Stats.status(history.rounds, now: r.time, thresholds: thresholds)
            let recent = history.window(from: r.time.addingTimeInterval(-300), to: .distantFuture)
            let sent = recent.filter { $0.destination.status == .answered || $0.destination.status == .lost }
            recentLossPct = sent.isEmpty ? 0 : Double(sent.filter { $0.destination.status == .lost }.count) / Double(sent.count) * 100
            revision += 1
            alerts?.process(r, target: self)
        }
    }
}
