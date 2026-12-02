import Foundation
import HopTraceCore
import Observation

extension AppModel {
    /// Reserved selection value of the "Summary" item in the sidebar.
    static let summaryID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    var showsSummary: Bool { selection == Self.summaryID }
}

/// One row of the summary table.
struct SummaryRow: Identifiable {
    var id: UUID
    var name: String
    var host: String
    var address: String
    var proto: String
    var paused: Bool
    var summary: TargetSummary
    var sparkline: [Double?]
    var buckets: [Stats.Bucket]
    var routeChanges: [RouteChange]

    // Sort keys. Missing values sort first.
    var currentKey: Double { summary.currentLost ? .infinity : summary.currentRTT ?? -1 }
    var avgKey: Double { summary.avg ?? -1 }
    var minKey: Double { summary.min ?? -1 }
    var maxKey: Double { summary.max ?? -1 }
    var jitterKey: Double { summary.jitter ?? -1 }
    var mosKey: Double { summary.mos ?? 0 }
    var lastChangeKey: Date { summary.lastRouteChange ?? .distantPast }
}

/// Computes the summary rows of all targets, off the main thread. Uses the memory history only.
@MainActor
@Observable
final class SummaryModel {
    var range: TimeRange = .m10
    private(set) var rows: [SummaryRow] = []
    private(set) var from = Date()
    private(set) var to = Date()

    @ObservationIgnored private var lastRun = Date.distantPast
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var rerun = false

    /// Ranges that the memory retention covers (at least the shortest one).
    static func ranges(retention: TimeInterval) -> [TimeRange] {
        let list = TimeRange.allCases.filter { $0.seconds <= retention }
        return list.isEmpty ? [.m1] : list
    }

    /// Recomputes. Live updates are limited to one per 2 s; user changes run at once.
    func refresh(_ targets: [TargetModel], settings: AppSettings, force: Bool = false) {
        let minGap: TimeInterval = 2
        if !force, Date().timeIntervalSince(lastRun) < minGap {
            if scheduled == nil {
                scheduled = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(minGap))
                    guard let self, !Task.isCancelled else { return }
                    self.scheduled = nil
                    self.refresh(targets, settings: settings, force: true)
                }
            }
            return
        }
        if running {
            rerun = true
            return
        }
        scheduled?.cancel()
        scheduled = nil
        lastRun = Date()
        running = true

        let end = Date()
        let start = end.addingTimeInterval(-range.seconds)
        struct Input: Sendable {
            var id: UUID
            var name: String
            var host: String
            var address: String
            var proto: String
            var paused: Bool
            var history: RoundHistory
        }
        let inputs = targets.map {
            Input(id: $0.id, name: $0.displayName, host: $0.config.host, address: $0.address?.description ?? "",
                  proto: $0.config.proto.rawValue.uppercased(), paused: $0.config.paused, history: $0.history)
        }
        let chartBuckets = 120
        Task.detached(priority: .userInitiated) {
            let rows = inputs.map { i -> SummaryRow in
                let rounds = Array(i.history.window(from: start, to: end))
                let changes = i.history.routeChanges
                let s = TargetSummary.compute(rounds: rounds, routeChanges: changes, from: start, to: end)
                let buckets = Stats.timeline(rounds, from: start, to: end, buckets: chartBuckets, aligned: true) { $0.destination }
                let spark = Stats.timeline(rounds, from: start, to: end, buckets: 40, aligned: true) { $0.destination }
                    .filter(\.hasData).map(\.avg)
                return SummaryRow(id: i.id, name: i.name, host: i.host, address: i.address, proto: i.proto, paused: i.paused,
                                  summary: s, sparkline: spark, buckets: buckets,
                                  routeChanges: changes.filter { $0.time >= start && $0.time <= end })
            }
            await MainActor.run {
                self.rows = rows
                self.from = start
                self.to = end
                self.running = false
                if self.rerun {
                    self.rerun = false
                    self.refresh(targets, settings: settings, force: true)
                }
            }
        }
    }
}
