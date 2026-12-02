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

/// One timeline graph: the destination or one hop.
struct TimelineSeries: Identifiable, Sendable {
    enum Kind: Sendable, Equatable { case destination, pinned, selected }
    var id: String
    var kind: Kind
    var ttl: Int?
    var address: IPAddr?
    var buckets: [Stats.Bucket]
}

/// Computes the hop table and the timelines for the selected target, off the main thread.
/// Data comes from memory, or from the database when the window is older than the memory.
@MainActor
@Observable
final class DetailModel {
    var range: TimeRange = .m10
    /// Focus period: the hop table uses only this window.
    var focus: ClosedRange<Date>?
    /// Selected hop row (shows its timeline).
    var selectedRowID: String?
    /// End of the shown window. Nil = live (the window ends now).
    var frozenAt: Date?

    private(set) var stats: WindowStats = .empty
    private(set) var series: [TimelineSeries] = []
    private(set) var routeChanges: [RouteChange] = []
    private(set) var from = Date()
    private(set) var to = Date()
    /// True when the data of the window came from the database.
    private(set) var fromDatabase = false
    private(set) var loading = false

    @ObservationIgnored private var lastRun = Date.distantPast
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var rerun = false

    var isLive: Bool { frozenAt == nil }

    var selectedRow: HopRow? {
        guard let id = selectedRowID else { return nil }
        for s in stats.sections { if let r = s.rows.first(where: { $0.id == id }) { return r } }
        return nil
    }

    // MARK: Navigation

    /// Moves the window back by half its length.
    func goBack(limit: TimeInterval) {
        let end = (frozenAt ?? Date()).addingTimeInterval(-range.seconds / 2)
        frozenAt = max(end, Date().addingTimeInterval(-limit + range.seconds))
    }

    func goForward() {
        guard let end = frozenAt else { return }
        let next = end.addingTimeInterval(range.seconds / 2)
        frozenAt = next >= Date() ? nil : next
    }

    /// Shows the window that ends at `date` (nil = live).
    func show(endingAt date: Date?) {
        if let date, date < Date() { frozenAt = date } else { frozenAt = nil }
    }

    /// Centers a focus period on `date`. Its length is a tenth of the shown range (minimum 10 s).
    func focus(around date: Date) {
        let half = max(5, range.seconds / 20)
        focus = date.addingTimeInterval(-half)...date.addingTimeInterval(half)
    }

    // MARK: Computing

    /// Recomputes. Live updates are limited to one per second (one per 10 s for
    /// windows from the database); user changes run at once.
    func refresh(_ target: TargetModel, settings: AppSettings, force: Bool = false) {
        let minGap: TimeInterval = fromDatabase ? 10 : 1
        if !force, Date().timeIntervalSince(lastRun) < minGap {
            if scheduled == nil {
                scheduled = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(minGap))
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
        let store = target.store
        let targetID = target.id
        let end = frozenAt ?? Date()
        let start = end.addingTimeInterval(-range.seconds)
        let focus = self.focus
        let row = selectedRow
        let pinned = target.config.timelineHops.compactMap(IPAddr.init)
        // About one round per bucket: more buckets than rounds break the line into pieces.
        let buckets = min(300, max(20, Int(range.seconds / max(0.2, target.config.interval))))
        var attr = AttributionSettings()
        attr.latencyThresholdMs = settings.latencyWarnP95Ms
        let attrSettings = attr

        // Load the union of the shown range and the focus period.
        let loadFrom = min(start, focus?.lowerBound ?? start)
        let loadTo = max(end.addingTimeInterval(1), focus?.upperBound ?? end)
        // The memory holds all data of the retention time (`TargetModel.restore` loads it
        // at start), so the database is necessary only for older windows.
        let useDB = store != nil && loadFrom < Date().addingTimeInterval(-history.retention)
        if useDB { loading = true }

        Task.detached(priority: .userInitiated) {
            let rounds: [RoundRecord]
            let changes: [RouteChange]
            if useDB, let store {
                rounds = store.rounds(target: targetID, from: loadFrom, to: loadTo)
                changes = store.routeChanges(target: targetID, from: loadFrom, to: loadTo)
            } else {
                rounds = Array(history.window(from: loadFrom, to: loadTo))
                changes = history.routeChanges.filter { $0.time >= loadFrom && $0.time < loadTo }
            }
            let shown = rounds.filter { $0.time >= start && $0.time < end }
            let tableWindow = focus.map { f in rounds.filter { $0.time >= f.lowerBound && $0.time <= f.upperBound } }
                ?? rounds.filter { $0.time >= start && $0.time < end.addingTimeInterval(1) }
            let stats = Stats.compute(tableWindow, settings: attrSettings)
            var series = [TimelineSeries(id: "destination", kind: .destination, ttl: shown.last?.destinationTTL,
                                         address: shown.last?.target,
                                         buckets: Stats.timeline(shown, from: start, to: end, buckets: buckets, aligned: true) { $0.destination })]
            func ttl(of ip: IPAddr) -> Int? {
                stats.sections.lazy.flatMap(\.rows).first { $0.primary == ip }?.ttl
            }
            for ip in pinned {
                let select = Stats.hopSelector(responder: ip, rounds: shown)
                series.append(TimelineSeries(id: "pin-\(ip)", kind: .pinned, ttl: ttl(of: ip), address: ip,
                                             buckets: Stats.timeline(shown, from: start, to: end, buckets: buckets, aligned: true, select: select)))
            }
            if let row, !row.isDestination, row.primary.map({ !pinned.contains($0) }) ?? true {
                let ttl = row.ttl
                let responder = row.primary
                let b: [Stats.Bucket]
                if let responder {
                    b = Stats.timeline(shown, from: start, to: end, buckets: buckets, aligned: true,
                                       select: Stats.hopSelector(responder: responder, rounds: shown))
                } else {
                    b = Stats.timeline(shown, from: start, to: end, buckets: buckets, aligned: true) { r in
                        guard ttl <= r.hops.count, r.destinationTTL.map({ ttl < $0 }) ?? true else { return nil }
                        return r.hops[ttl - 1]
                    }
                }
                series.append(TimelineSeries(id: "selected", kind: .selected, ttl: ttl, address: responder, buckets: b))
            }
            await MainActor.run {
                self.stats = stats
                self.series = series
                self.routeChanges = changes
                self.from = start
                self.to = end
                self.fromDatabase = useDB
                self.loading = false
                self.running = false
                if self.rerun {
                    self.rerun = false
                    self.refresh(target, settings: settings, force: true)
                }
            }
        }
    }
}
