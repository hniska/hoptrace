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
    /// The sheet "Trace from Remote Host" is open.
    var showRemoteSheet = false
    /// Source whose agent log is open.
    var logSource: TraceSource?
    /// Remote sources (hosts that run targets over SSH). This Mac is not a source.
    private(set) var sources: [TraceSource] = []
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
    /// Hosts and drivers of the remote sources, by source ID.
    @ObservationIgnored private var hosts: [UUID: AgentHost] = [:]
    @ObservationIgnored private var drivers: [UUID: RemoteTraceDriver] = [:]
    /// The agent programs that the app uploads to remote hosts.
    @ObservationIgnored let agentBinaries: AgentBinaries
    @ObservationIgnored private(set) var store: HistoryStore?
    @ObservationIgnored private var pruneTask: Task<Void, Never>?

    /// Application Support/HopTrace. A test copy (another bundle ID) gets its own folder.
    static var dataFolderURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent(
            AppDataFolder.name(bundleID: Bundle.main.bundleIdentifier), isDirectory: true)
    }

    static var databaseURL: URL {
        dataFolderURL.appendingPathComponent("history.sqlite")
    }
    @ObservationIgnored let budget: ResponderBudget

    // MARK: Timeline comments
    /// Comments live in their own JSON file, so they stay when the database is off.
    @ObservationIgnored let commentStore = CommentStore(
        url: AppModel.dataFolderURL.appendingPathComponent("comments.json"))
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
    private static let sourcesKey = "sources.v1"
    private static let settingsKey = "settings.v1"
    private static let selectionKey = "selection"

    init() {
        let dispatcher = ProbeDispatcher()
        let budget = ResponderBudget()
        self.dispatcher = dispatcher
        self.budget = budget
        localHost = AgentHost(driver: LocalTraceDriver(prober: dispatcher, budget: budget))
        if let dir = ProcessInfo.processInfo.environment["HOPTRACE_AGENT_DIR"], !dir.isEmpty {
            agentBinaries = AgentBinaries(directory: URL(fileURLWithPath: dir, isDirectory: true))
        } else {
            agentBinaries = AgentBinaries(directory: (Bundle.main.resourceURL ?? URL(fileURLWithPath: "/"))
                .appendingPathComponent("agents", isDirectory: true))
        }
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = s
        } else {
            settings = AppSettings()
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        alerts.configure(settings)
        if settings.storeHistory { openStore() }
        localHost.onRecord = recordHook
        loadSources()

        if let data = UserDefaults.standard.data(forKey: Self.targetsKey),
           let configs = try? JSONDecoder().decode([TargetConfig].self, from: data) {
            // A target of a source that does not exist any more has no host. Skip it.
            for c in configs where c.sourceID == nil || hosts[c.sourceID!] != nil { attach(c) }
        } else {
            addDefaultTargets()
        }
        let saved = UserDefaults.standard.string(forKey: Self.selectionKey).flatMap(UUID.init(uuidString:))
        selection = saved == Self.summaryID ? saved : (targets.first { $0.id == saved }?.id ?? targets.first?.id)
        // Write the buffered rounds when the app quits.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.store?.close() }
        }
        // After a sleep the connections are dead. Start the runs again at once.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retrySources() }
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
        targets.filter { !$0.config.paused && isActive(source: $0.config.sourceID) }.map(\.status).max { $0.severity < $1.severity } ?? .unknown
    }

    // MARK: Target management

    /// Adds a target of this Mac. `remoteSources` are active sources that also run a copy.
    func add(_ config: TargetConfig, remoteSources: [UUID] = []) {
        attach(config)
        for id in remoteSources { runCopy(of: config, on: id) }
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
        let host = host(for: config)
        host.stop(config.id)
        host.release(config.id)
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
        host(for: targets[i].config).remove(id)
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

    /// Moves targets of this Mac. The targets of the sources keep their order.
    func move(from source: IndexSet, to destination: Int) {
        var local = localTargets
        local.move(fromOffsets: source, toOffset: destination)
        targets = local + targets.filter { $0.config.sourceID != nil }
        saveTargets()
    }

    private func attach(_ config: TargetConfig) {
        let host = host(for: config)
        let t = TargetModel(recorder: host.add(config, retention: settings.retentionHours * 3600, store: store))
        t.sourceName = config.sourceID.flatMap { id in sources.first { $0.id == id }?.name }
        targets.append(t)
        // Load the recent data from the database first, so the route IDs continue.
        Task {
            await t.restore()
            if !t.config.paused { start(t.id) }
        }
    }

    /// Starts the target. A target of a stopped source does not start.
    private func start(_ id: UUID) {
        guard let config = targets.first(where: { $0.id == id })?.config,
              isActive(source: config.sourceID) else { return }
        host(for: config).start(id, settings: settings.engine, thresholds: settings.thresholds)
    }

    /// The host that runs the target: the host of its source, or this Mac.
    func host(for config: TargetConfig) -> AgentHost {
        config.sourceID.flatMap { hosts[$0] } ?? localHost
    }

    private func isActive(source id: UUID?) -> Bool {
        guard let id else { return true }
        return sources.first { $0.id == id }?.active ?? false
    }

    private var recordHook: (TargetRecorder, AgentHost.Record) -> Void {
        { [weak self] recorder, record in
            guard let self, let t = self.targets.first(where: { $0.id == recorder.id }) else { return }
            switch record {
            case .round(let r): self.alerts.process(r, target: t)
            case .routeChange(let c): self.alerts.process(c, target: t)
            }
        }
    }

    // MARK: Remote sources

    /// Targets of this Mac.
    var localTargets: [TargetModel] { targets.filter { $0.config.sourceID == nil } }

    func targets(of source: TraceSource) -> [TargetModel] { targets.filter { $0.config.sourceID == source.id } }

    func driver(for source: TraceSource) -> RemoteTraceDriver? { drivers[source.id] }

    /// The targets of the same group (the same target on different sources), this Mac first.
    func groupTargets(of target: TargetModel) -> [TargetModel] {
        let group = target.config.group
        let same = targets.filter { $0.config.group == group }
        return same.filter { $0.config.sourceID == nil }
            + sources.flatMap { s in same.filter { $0.config.sourceID == s.id } }
    }

    private func loadSources() {
        if let data = UserDefaults.standard.data(forKey: Self.sourcesKey),
           let list = try? JSONDecoder().decode([TraceSource].self, from: data) {
            sources = list
        }
        // A source whose time ended does not start again.
        for i in sources.indices {
            if sources[i].active, let until = sources[i].until, until <= Date() { sources[i].active = false }
        }
        saveSources()
        for s in sources { makeHost(for: s) }
    }

    private func saveSources() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Self.sourcesKey)
        }
    }

    private func makeHost(for source: TraceSource) {
        let driver = RemoteTraceDriver(source: source, binaries: agentBinaries, store: store)
        let host = AgentHost(sourceID: source.id, driver: driver)
        host.onRecord = recordHook
        drivers[source.id] = driver
        hosts[source.id] = host
    }

    private func setSource(_ id: UUID, _ change: (inout TraceSource) -> Void) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        change(&sources[i])
        saveSources()
    }

    /// Starts copies of local targets on a remote host. Uses the source of the host when
    /// it exists. A copy that exists for the host and the group is used again.
    func startSource(name: String, host: String, targets locals: [TargetConfig], until: Date?, proto: ProbeProtocol) {
        let sourceID: UUID
        if let s = sources.first(where: { $0.host == host }) {
            sourceID = s.id
            setSource(s.id) { $0.until = until; $0.active = true }
        } else {
            let s = TraceSource(name: name.isEmpty ? host : name, host: host, until: until, active: true)
            sources.append(s)
            saveSources()
            makeHost(for: s)
            sourceID = s.id
        }
        drivers[sourceID]?.until = until
        var first: UUID?
        for local in locals {
            let id = runCopy(of: local, on: sourceID, proto: proto)
            first = first ?? id
        }
        saveTargets()
        if let first { selection = first }
    }

    /// The active sources that can also run the local target (see `RemoteCopy.sourcesWithoutCopy`).
    func sourcesWithoutCopy(of config: TargetConfig) -> [TraceSource] {
        RemoteCopy.sourcesWithoutCopy(of: config, sources: sources, targets: targets.map(\.config))
    }

    /// Starts a copy of the local target on an active source. The copy uses the protocol of
    /// the other targets of the source.
    func runCopy(of localID: UUID, on sourceID: UUID) {
        guard let local = targets.first(where: { $0.id == localID })?.config else { return }
        runCopy(of: local, on: sourceID)
        saveTargets()
    }

    private func runCopy(of local: TargetConfig, on sourceID: UUID) {
        guard local.sourceID == nil, isActive(source: sourceID), hosts[sourceID] != nil else { return }
        let proto = RemoteCopy.proto(on: sourceID, targets: targets.map(\.config), fallback: local.proto)
        runCopy(of: local, on: sourceID, proto: proto)
    }

    /// Starts a copy of the local target on the source. A copy that exists for the source and
    /// the group is used again. Returns the ID of the copy. The caller saves the targets.
    @discardableResult
    private func runCopy(of local: TargetConfig, on sourceID: UUID, proto: ProbeProtocol) -> UUID {
        if let old = targets.first(where: { $0.config.sourceID == sourceID && $0.config.group == local.group }) {
            var c = old.config
            let changed = c.paused || c.proto != proto
            c.paused = false
            c.proto = proto
            if changed { update(c) } else { start(c.id) }   // `update` starts the target
            return c.id
        }
        let c = RemoteCopy.config(of: local, source: sourceID, proto: proto)
        attach(c)   // starts the target
        return c.id
    }

    /// Stops the targets of the source. The source stays in the list.
    func stopSource(_ id: UUID) {
        for t in targets where t.config.sourceID == id { hosts[id]?.stop(t.id) }
        setSource(id) { $0.active = false }
    }

    /// Starts the targets of a stopped source again.
    func runSourceAgain(_ id: UUID) {
        guard let driver = drivers[id] else { return }
        // A time that ended before does not apply to the new run.
        if let until = driver.until, until <= Date() {
            driver.until = nil
            setSource(id) { $0.until = nil }
        }
        setSource(id) { $0.active = true }
        for t in targets where t.config.sourceID == id && !t.config.paused { start(t.id) }
        driver.retry()
    }

    /// Stops the source and removes it, its targets and their data.
    func removeSource(_ id: UUID) {
        stopSource(id)
        for t in targets where t.config.sourceID == id { remove(t.id) }
        hosts[id] = nil
        drivers[id] = nil
        store?.delete(source: id)
        sources.removeAll { $0.id == id }
        if logSource?.id == id { logSource = nil }
        saveSources()
    }

    /// Starts new runs at once for the sources that wait for a retry.
    private func retrySources() {
        for s in sources where s.active { drivers[s.id]?.retry() }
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
            for h in hosts.values { h.setStore(store) }
            for d in drivers.values { d.store = store }
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        alerts.configure(settings)
        for t in targets {
            t.retention = settings.retentionHours * 3600
            t.recorder.thresholds = settings.thresholds
        }
        localHost.update(settings: settings.engine)
        for h in hosts.values { h.update(settings: settings.engine) }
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
