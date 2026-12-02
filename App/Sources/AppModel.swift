import Foundation
import HopTraceCore
import Observation
import SwiftUI

/// Settings that the user can change in the Settings window. Stored in UserDefaults.
struct AppSettings: Codable, Equatable {
    /// Hours of data in memory. Older data stays in the database (when it is on).
    var retentionHours: Double = 12
    var timeout: Double = 3
    var pacingMs: Double = 60
    var maxHops: Int = 30
    var sharedHopBudget: Double = 1
    var sharedHopBurst: Double = 6
    var routeConfirmRounds: Int = 3
    /// Latency colors: below `goodMs` green, below `warnMs` yellow, else red.
    var goodMs: Double = 50
    var warnMs: Double = 150
    var lossWarnPct: Double = 3
    var latencyWarnP95Ms: Double = 100
    var jitterWarnMs: Double = 30
    var defaultInterval: Double = 2.5
    /// Protocol and UDP port of new targets.
    var defaultProto: ProbeProtocol = .icmp
    var defaultUdpPort: UInt16 = 33434
    /// Write all rounds to the SQLite database.
    var storeHistory = true
    /// Days of data in the database.
    var storeDays: Int = 30
    // MARK: Alerts
    var alertsEnabled = true
    var alertSound = true
    var alertRules: [AlertRule] = AlertRule.defaults

    init() {}

    private enum CodingKeys: String, CodingKey {
        case retentionHours, timeout, pacingMs, maxHops, sharedHopBudget, sharedHopBurst, routeConfirmRounds
        case goodMs, warnMs, lossWarnPct, latencyWarnP95Ms, jitterWarnMs, defaultInterval
        case defaultProto, defaultUdpPort, storeHistory, storeDays
        case alertsEnabled, alertSound, alertRules
    }

    /// Settings of older app versions decode too: missing keys keep the default value.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ current: inout T) {
            if let x = try? c.decodeIfPresent(T.self, forKey: key) { current = x }
        }
        v(.retentionHours, &retentionHours); v(.timeout, &timeout); v(.pacingMs, &pacingMs)
        v(.maxHops, &maxHops); v(.sharedHopBudget, &sharedHopBudget); v(.sharedHopBurst, &sharedHopBurst)
        v(.routeConfirmRounds, &routeConfirmRounds); v(.goodMs, &goodMs); v(.warnMs, &warnMs)
        v(.lossWarnPct, &lossWarnPct); v(.latencyWarnP95Ms, &latencyWarnP95Ms); v(.jitterWarnMs, &jitterWarnMs)
        v(.defaultInterval, &defaultInterval); v(.defaultProto, &defaultProto); v(.defaultUdpPort, &defaultUdpPort)
        v(.storeHistory, &storeHistory); v(.storeDays, &storeDays)
        v(.alertsEnabled, &alertsEnabled); v(.alertSound, &alertSound); v(.alertRules, &alertRules)
    }

    /// Configuration of a new target.
    func newTarget(host: String = "", label: String = "", interval: Double? = nil) -> TargetConfig {
        TargetConfig(host: host, label: label, interval: interval ?? defaultInterval, proto: defaultProto, udpPort: defaultUdpPort)
    }

    /// Range of data that can be shown: the database range, or the memory range.
    var historySeconds: TimeInterval {
        storeHistory ? Double(storeDays) * 86400 : retentionHours * 3600
    }

    var engine: EngineSettings {
        var e = EngineSettings()
        e.timeout = timeout
        e.pacingMs = pacingMs
        e.maxHops = maxHops
        e.sharedHopBudget = sharedHopBudget
        e.sharedHopBurst = sharedHopBurst
        e.routeConfirmRounds = routeConfirmRounds
        return e
    }

    var thresholds: StatusThresholds {
        var t = StatusThresholds()
        t.lossPct = lossWarnPct
        t.latencyP95Ms = latencyWarnP95Ms
        t.jitterMs = jitterWarnMs
        return t
    }

    func color(forLatency ms: Double?) -> Color {
        guard let ms else { return .secondary }
        if ms < goodMs { return .green }
        if ms < warnMs { return .yellow }
        return .red
    }
}

@MainActor
@Observable
final class AppModel {
    var targets: [TargetModel] = []
    var selection: UUID? {
        didSet { UserDefaults.standard.set(selection?.uuidString, forKey: Self.selectionKey) }
    }
    var showAddSheet = false
    /// Target whose configuration is being edited.
    var editing: TargetConfig?
    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            applySettings()
            if settings.storeDays < oldValue.storeDays, store != nil { startPruning() }
        }
    }
    let names = NameCache()
    /// Evaluates alert rules and keeps the alert log.
    let alerts = AlertMonitor()
    /// Error of the history database (nil when it works or is off).
    private(set) var storeError: String?

    @ObservationIgnored let dispatcher: ProbeDispatcher
    /// Runs the targets of this Mac and records their results.
    @ObservationIgnored let localHost: AgentHost
    @ObservationIgnored private(set) var store: HistoryStore?
    @ObservationIgnored private var pruneTask: Task<Void, Never>?

    static var databaseURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("HopTrace", isDirectory: true)
            .appendingPathComponent("history.sqlite")
    }
    @ObservationIgnored let budget: ResponderBudget

    // MARK: Timeline comments
    /// Comments live in their own JSON file, so they stay when the database is off.
    @ObservationIgnored let commentStore = CommentStore(
        url: URL.applicationSupportDirectory.appendingPathComponent("HopTrace", isDirectory: true)
            .appendingPathComponent("comments.json"))
    /// Changes at every comment change, so views that read comments update.
    private(set) var commentRevision = 0

    func comments(for target: UUID, from: Date? = nil, to: Date? = nil) -> [TimelineComment] {
        _ = commentRevision
        return commentStore.comments(target: target, from: from, to: to)
    }

    func addComment(target: UUID, time: Date, text: String) {
        commentStore.add(target: target, time: time, text: text)
        commentRevision += 1
    }

    func editComment(_ id: UUID, text: String) {
        commentStore.edit(id, text: text)
        commentRevision += 1
    }

    func deleteComment(_ id: UUID) {
        commentStore.delete(id)
        commentRevision += 1
    }

    private static let targetsKey = "targets.v1"
    private static let settingsKey = "settings.v1"
    private static let selectionKey = "selection"

    init() {
        let dispatcher = ProbeDispatcher()
        let budget = ResponderBudget()
        self.dispatcher = dispatcher
        self.budget = budget
        localHost = AgentHost(driver: LocalTraceDriver(prober: dispatcher, budget: budget))
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = s
        } else {
            settings = AppSettings()
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        alerts.configure(settings)
        if settings.storeHistory { openStore() }
        localHost.onRecord = { [weak self] recorder, record in
            guard let self, let t = self.targets.first(where: { $0.id == recorder.id }) else { return }
            switch record {
            case .round(let r): self.alerts.process(r, target: t)
            case .routeChange(let c): self.alerts.process(c, target: t)
            }
        }

        if let data = UserDefaults.standard.data(forKey: Self.targetsKey),
           let configs = try? JSONDecoder().decode([TargetConfig].self, from: data) {
            for c in configs { attach(c) }
        } else {
            addDefaultTargets()
        }
        let saved = UserDefaults.standard.string(forKey: Self.selectionKey).flatMap(UUID.init(uuidString:))
        selection = saved == Self.summaryID ? saved : (targets.first { $0.id == saved }?.id ?? targets.first?.id)
        // Write the buffered rounds when the app quits.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.store?.close() }
        }
        if let store {
            let keep = Set(targets.map(\.id))
            Task.detached(priority: .utility) { store.deleteTargets(except: keep) }
        }
    }

    // MARK: History database

    private func openStore() {
        do {
            store = try HistoryStore(url: Self.databaseURL)
            storeError = nil
            startPruning()
        } catch {
            store = nil
            storeError = "\(error)"
        }
    }

    private func closeStore() {
        pruneTask?.cancel()
        pruneTask = nil
        store?.close()
        store = nil
    }

    /// Deletes data older than the storage time, at start and then every hour.
    private func startPruning() {
        pruneTask?.cancel()
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let store = self.store else { return }
                let cutoff = Date().addingTimeInterval(-Double(self.settings.storeDays) * 86400)
                await Task.detached(priority: .utility) { store.prune(before: cutoff) }.value
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Deletes all stored and in-memory measurements of all targets.
    func deleteAllData() {
        store?.deleteAll()
        for t in targets {
            t.clear()
            alerts.reset(target: t.id)
        }
    }

    func clearData(_ id: UUID) {
        guard let t = targets.first(where: { $0.id == id }) else { return }
        t.clear()
        alerts.reset(target: id)
        store?.delete(target: id)
    }

    var selectedTarget: TargetModel? { targets.first { $0.id == selection } }

    var worstStatus: TargetStatus {
        targets.filter { !$0.config.paused }.map(\.status).max { $0.severity < $1.severity } ?? .unknown
    }

    // MARK: Target management

    func add(_ config: TargetConfig) {
        attach(config)
        selection = config.id
        saveTargets()
    }

    func update(_ config: TargetConfig) {
        guard let t = targets.first(where: { $0.id == config.id }) else { return }
        // A new host is a different path: the old data does not apply. A protocol change
        // keeps the data, so you can compare ICMP and UDP on the timeline.
        let hostChanged = t.config.host != config.host || t.config.family != config.family
        let probeChanged = hostChanged || t.config.proto != config.proto || t.config.udpPort != config.udpPort
            || t.config.interval != config.interval || t.config.payloadLength != config.payloadLength
            || t.config.paused != config.paused
        guard probeChanged else {
            if t.config.alertsMuted != config.alertsMuted { alerts.reset(target: config.id) }
            t.config = config   // for example timeline hops or label
            saveTargets()
            return
        }
        localHost.stop(config.id)
        localHost.release(config.id)
        t.config = config
        if hostChanged {
            t.clear()
            alerts.reset(target: config.id)
            store?.delete(target: config.id)
        }
        if !config.paused { start(config.id) }
        saveTargets()
    }

    func remove(_ id: UUID) {
        guard let i = targets.firstIndex(where: { $0.id == id }) else { return }
        localHost.remove(id)
        alerts.reset(target: id)
        targets.remove(at: i)
        store?.delete(target: id)
        commentStore.delete(target: id)
        commentRevision += 1
        if selection == id { selection = targets.first?.id }
        saveTargets()
    }

    func togglePause(_ id: UUID) {
        guard var c = targets.first(where: { $0.id == id })?.config else { return }
        c.paused.toggle()
        update(c)
    }

    func setProtocol(_ id: UUID, _ proto: ProbeProtocol) {
        guard var c = targets.first(where: { $0.id == id })?.config, c.proto != proto else { return }
        c.proto = proto
        update(c)
    }

    /// Uses the default protocol of the settings for all targets.
    func applyDefaultProtocolToAll() {
        for t in targets {
            var c = t.config
            c.proto = settings.defaultProto
            c.udpPort = settings.defaultUdpPort
            update(c)
        }
    }

    func toggleTimelineHop(_ id: UUID, _ hop: IPAddr) {
        guard var c = targets.first(where: { $0.id == id })?.config else { return }
        let key = hop.description
        if let i = c.timelineHops.firstIndex(of: key) { c.timelineHops.remove(at: i) } else { c.timelineHops.append(key) }
        update(c)
    }

    func move(from source: IndexSet, to destination: Int) {
        targets.move(fromOffsets: source, toOffset: destination)
        saveTargets()
    }

    private func attach(_ config: TargetConfig) {
        let t = TargetModel(recorder: localHost.add(config, retention: settings.retentionHours * 3600, store: store))
        targets.append(t)
        // Load the recent data from the database first, so the route IDs continue.
        Task {
            await t.restore()
            if !t.config.paused { start(t.id) }
        }
    }

    private func start(_ id: UUID) {
        localHost.start(id, settings: settings.engine, thresholds: settings.thresholds)
    }

    private func addDefaultTargets() {
        if let gw = Resolver.defaultGateway() {
            attach(settings.newTarget(host: gw.description, label: "Gateway", interval: 1))
        }
        attach(settings.newTarget(host: "1.1.1.1", label: "Cloudflare DNS"))
        attach(settings.newTarget(host: "google.com", label: "Google"))
        saveTargets()
    }

    // MARK: Persistence

    private func saveTargets() {
        if let data = try? JSONEncoder().encode(targets.map(\.config)) {
            UserDefaults.standard.set(data, forKey: Self.targetsKey)
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    private func applySettings() {
        if settings.storeHistory != (store != nil) {
            if settings.storeHistory { openStore() } else { closeStore() }
            localHost.setStore(store)
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        alerts.configure(settings)
        for t in targets {
            t.retention = settings.retentionHours * 3600
            t.recorder.thresholds = settings.thresholds
        }
        localHost.update(settings: settings.engine)
    }
}

/// Reverse DNS names, looked up in the background and cached.
@MainActor
@Observable
final class NameCache {
    private var names: [IPAddr: String] = [:]
    @ObservationIgnored private var pending: Set<IPAddr> = []
    @ObservationIgnored private var missing: Set<IPAddr> = []

    func name(_ ip: IPAddr) -> String? {
        if let n = names[ip] { return n }
        if !pending.contains(ip) && !missing.contains(ip) {
            pending.insert(ip)
            Task.detached(priority: .utility) {
                let n = Resolver.reverseName(ip)
                await MainActor.run {
                    self.pending.remove(ip)
                    if let n { self.names[ip] = n } else { self.missing.insert(ip) }
                }
            }
        }
        return nil
    }

    /// Name without triggering a lookup (safe to call from non-UI code).
    func cached(_ ip: IPAddr) -> String? { names[ip] }
}
