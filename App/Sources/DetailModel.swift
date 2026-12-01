import Foundation
import HopTraceCore
import Observation

enum TimeRange: Int, CaseIterable, Identifiable {
    case m1 = 60, m5 = 300, m10 = 600, m30 = 1800, h1 = 3600, h3 = 10800, h6 = 21600, h12 = 43200, h24 = 86400, h48 = 172800

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }
    var label: String {
        rawValue < 3600 ? "\(rawValue / 60) min" : "\(rawValue / 3600) h"
    }
}

/// Computes the hop table and the timelines for the selected target, off the main thread.
@MainActor
@Observable
final class DetailModel {
    var range: TimeRange = .m10
    /// Focus period: the hop table uses only this window.
    var focus: ClosedRange<Date>?
    /// Selected hop row (shows its timeline).
    var selectedRowID: String?
    /// Freezes the view (no live scrolling).
    var frozenAt: Date?

    private(set) var stats: WindowStats = .empty
    private(set) var destination: [Stats.Bucket] = []
    private(set) var hop: [Stats.Bucket] = []
    private(set) var hopTitle: String?
    private(set) var from = Date()
    private(set) var to = Date()

    @ObservationIgnored private var lastRun = Date.distantPast
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var rerun = false

    var selectedRow: HopRow? {
        guard let id = selectedRowID else { return nil }
        for s in stats.sections { if let r = s.rows.first(where: { $0.id == id }) { return r } }
        return nil
    }

    /// Recomputes. Live updates are limited to one per second; user changes run at once.
    func refresh(_ target: TargetModel, settings: AppSettings, force: Bool = false) {
        if !force, Date().timeIntervalSince(lastRun) < 1 {
            if scheduled == nil {
                scheduled = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    self.scheduled = nil
                    self.refresh(target, settings: settings, force: true)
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

        let history = target.history
        let end = frozenAt ?? Date()
        let start = end.addingTimeInterval(-range.seconds)
        let focus = self.focus
        let row = selectedRow
        var attr = AttributionSettings()
        attr.latencyThresholdMs = settings.latencyWarnP95Ms
        let attrSettings = attr

        Task.detached(priority: .userInitiated) {
            let tableWindow = focus.map { history.window(from: $0.lowerBound, to: $0.upperBound) }
                ?? history.window(from: start, to: end.addingTimeInterval(1))
            let stats = Stats.compute(tableWindow, settings: attrSettings)
            let buckets = 300
            let dest = Stats.timeline(history.window(from: start, to: end), from: start, to: end, buckets: buckets) { $0.destination }
            var hop: [Stats.Bucket] = []
            var title: String?
            if let row, !row.isDestination {
                let ttl = row.ttl
                let responder = row.primary
                title = "Hop \(ttl) — \(responder?.description ?? "*")"
                hop = Stats.timeline(history.window(from: start, to: end), from: start, to: end, buckets: buckets) { r in
                    guard ttl <= r.hops.count, r.destinationTTL.map({ ttl < $0 }) ?? true else { return nil }
                    let h = r.hops[ttl - 1]
                    if h.status == .answered, let responder, h.responder != responder { return nil }
                    return h
                }
            }
            await MainActor.run {
                self.stats = stats
                self.destination = dest
                self.hop = hop
                self.hopTitle = title
                self.from = start
                self.to = end
                self.running = false
                if self.rerun {
                    self.rerun = false
                    self.refresh(target, settings: settings, force: true)
                }
            }
        }
    }
}
