import Foundation
import HopTraceCore
import Observation
import SwiftUI

/// Settings that the user can change in the Settings window. Stored in UserDefaults.
struct AppSettings: Codable, Equatable {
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
        }
    }
    let names = NameCache()

    @ObservationIgnored let dispatcher = ProbeDispatcher()
    @ObservationIgnored let budget = ResponderBudget()

    private static let targetsKey = "targets.v1"
    private static let settingsKey = "settings.v1"
    private static let selectionKey = "selection"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = s
        } else {
            settings = AppSettings()
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)

        if let data = UserDefaults.standard.data(forKey: Self.targetsKey),
           let configs = try? JSONDecoder().decode([TargetConfig].self, from: data) {
            for c in configs { attach(c) }
        } else {
            addDefaultTargets()
        }
        let saved = UserDefaults.standard.string(forKey: Self.selectionKey).flatMap(UUID.init(uuidString:))
        selection = targets.first { $0.id == saved }?.id ?? targets.first?.id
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
        let pathChanged = t.config.host != config.host || t.config.proto != config.proto
            || t.config.family != config.family || t.config.udpPort != config.udpPort
        t.stop()
        dispatcher.release(flow: config.id)
        t.config = config
        if pathChanged { t.clear() }
        if !config.paused { t.start(prober: dispatcher, budget: budget, settings: settings) }
        saveTargets()
    }

    func remove(_ id: UUID) {
        guard let i = targets.firstIndex(where: { $0.id == id }) else { return }
        targets[i].stop()
        dispatcher.release(flow: id)
        targets.remove(at: i)
        if selection == id { selection = targets.first?.id }
        saveTargets()
    }

    func togglePause(_ id: UUID) {
        guard var c = targets.first(where: { $0.id == id })?.config else { return }
        c.paused.toggle()
        update(c)
    }

    func move(from source: IndexSet, to destination: Int) {
        targets.move(fromOffsets: source, toOffset: destination)
        saveTargets()
    }

    private func attach(_ config: TargetConfig) {
        let t = TargetModel(config: config, retention: settings.retentionHours * 3600)
        targets.append(t)
        if !config.paused { t.start(prober: dispatcher, budget: budget, settings: settings) }
    }

    private func addDefaultTargets() {
        if let gw = Resolver.defaultGateway() {
            attach(TargetConfig(host: gw.description, label: "Gateway", interval: 1))
        }
        attach(TargetConfig(host: "1.1.1.1", label: "Cloudflare DNS"))
        attach(TargetConfig(host: "google.com", label: "Google"))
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
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        for t in targets {
            t.retention = settings.retentionHours * 3600
            t.thresholds = settings.thresholds
            t.updateEngine(settings.engine)
        }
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
