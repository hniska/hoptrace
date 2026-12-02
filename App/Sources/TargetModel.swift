import Foundation
import HopTraceCore
import Observation

/// One monitored target for the views: configuration and live values. The
/// `TargetRecorder` of an `AgentHost` records the data; this model shows it.
@MainActor
@Observable
final class TargetModel: Identifiable {
    var config: TargetConfig {
        didSet { recorder.config = config }
    }
    nonisolated let id: UUID
    @ObservationIgnored let recorder: TargetRecorder
    private(set) var state: TargetState
    /// Name of the remote source. nil = this Mac.
    var sourceName: String?

    init(recorder: TargetRecorder) {
        self.recorder = recorder
        self.id = recorder.id
        self.config = recorder.config
        self.state = recorder.state
        recorder.onChange = { [weak self] in self?.state = $0 }
    }

    var address: IPAddr? { state.address }
    var resolveError: String? { state.resolveError }
    var sendError: String? { state.sendError }
    var status: TargetStatus { state.status }
    var lastRTT: Double? { state.lastRTT }
    var lastLost: Bool { state.lastLost }
    var recentLossPct: Double { state.recentLossPct }
    /// Destination RTT of the newest rounds (nil = lost), oldest first.
    var sparkline: [Double?] { state.sparkline }
    var routeChanges: [RouteChange] { state.routeChanges }
    /// Increases with every new round. Views observe it instead of the history.
    var revision: Int { state.revision }

    var history: RoundHistory { recorder.history }
    /// Database for long-term data (nil when storage is off).
    var store: HistoryStore? { recorder.store }

    var retention: TimeInterval {
        get { recorder.retention }
        set { recorder.retention = newValue }
    }

    /// Name of the target, with the source name for a remote target.
    var displayName: String {
        guard let sourceName else { return config.displayName }
        return "\(config.displayName) · \(sourceName)"
    }

    /// Name of the target without the source name.
    var baseName: String { config.displayName }

    /// Loads the data of the memory retention time from the database. Call before the start.
    func restore() async { await recorder.restore() }

    func clear() { recorder.clear() }
}
