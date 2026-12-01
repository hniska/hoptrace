#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// In-memory history of one target. Old rounds are dropped after `retention`.
/// `HistoryStore` keeps the long-term data on disk.
public struct RoundHistory: Sendable {
    public private(set) var rounds: [RoundRecord] = []
    public private(set) var routeChanges: [RouteChange] = []
    public var retention: TimeInterval

    public init(retention: TimeInterval = 12 * 3600) {
        self.retention = retention
    }

    /// Adds a round. Rounds can finish out of order (a round with a silent hop closes at
    /// the timeout), so the round is inserted in time order.
    public mutating func append(_ r: RoundRecord) {
        var i = rounds.endIndex
        while i > rounds.startIndex, rounds[i - 1].time > r.time { i -= 1 }
        rounds.insert(r, at: i)
        trim(now: r.time)
    }

    public mutating func append(_ c: RouteChange) {
        routeChanges.append(c)
    }

    public mutating func trim(now: Date) {
        let cutoff = now.addingTimeInterval(-retention)
        // Trim in batches to keep appends cheap.
        guard let first = rounds.first, first.time < cutoff.addingTimeInterval(-max(60, retention * 0.02)) else { return }
        let idx = lowerBound(cutoff)
        rounds.removeFirst(idx)
        routeChanges.removeAll { $0.time < cutoff }
    }

    /// Time of the oldest round in memory.
    public var oldest: Date? { rounds.first?.time }

    public mutating func removeAll() {
        rounds.removeAll()
        routeChanges.removeAll()
    }

    /// Rounds with from <= time < to.
    public func window(from: Date, to: Date) -> ArraySlice<RoundRecord> {
        rounds[lowerBound(from)..<lowerBound(to)]
    }

    private func lowerBound(_ t: Date) -> Int {
        var lo = 0, hi = rounds.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rounds[mid].time < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
