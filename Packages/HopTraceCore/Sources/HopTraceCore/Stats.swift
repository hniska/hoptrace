import Foundation

// MARK: - Basic math

public enum StatMath {
    /// 95 % Wilson score interval for `k` losses in `n` probes (fractions 0...1).
    public static func wilson(lost k: Int, of n: Int, z: Double = 1.96) -> (lower: Double, upper: Double) {
        guard n > 0 else { return (0, 1) }
        let n = Double(n), p = Double(k) / n
        let z2 = z * z
        let denom = 1 + z2 / n
        let center = (p + z2 / (2 * n)) / denom
        let half = z * ((p * (1 - p) / n + z2 / (4 * n * n)).squareRoot()) / denom
        return (max(0, center - half), min(1, center + half))
    }

    /// Percentile with linear interpolation; `sorted` must be ascending.
    public static func percentile(_ sorted: [Double], _ q: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        if sorted.count == 1 { return sorted[0] }
        let pos = q * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
        let f = pos - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * f
    }

    /// Estimated MOS. Simplified E-model for G.711 (Cole & Rosenbluth 2001).
    /// - Parameters: rttP50 and jitter in ms, loss as a fraction 0...1.
    public static func mos(rttP50: Double, jitter: Double, loss: Double) -> Double {
        let d = rttP50 / 2 + 2 * jitter
        var id = 0.024 * d
        if d > 177.3 { id += 0.11 * (d - 177.3) }
        let ie = 30 * log(1 + 15 * loss)
        let r = min(100, max(0, 93.2 - id - ie))
        let m = 1 + 0.035 * r + 7e-6 * r * (r - 60) * (100 - r)
        return min(4.5, max(1, m))
    }
}

// MARK: - Accumulator

/// Collects results for one hop (or the destination) over a window.
struct HopAccumulator {
    var rtts: [Double] = []
    var lost = 0
    var notProbed = 0
    var failed = 0
    var responders: [IPAddr: Int] = [:]
    var unreachable = 0
    var jitterSum = 0.0
    var jitterCount = 0
    var prevIndex: Int?
    var prevRTT: Double?
    var prevResponder: IPAddr?
    var current: HopResult?
    var currentTime = Date.distantPast

    mutating func add(_ r: HopResult, roundIndex: Int, time: Date) {
        if time >= currentTime {
            current = r
            currentTime = time
        }
        switch r.status {
        case .answered:
            guard let rtt = r.rtt.map(Double.init) else { return }
            rtts.append(rtt)
            if let ip = r.responder { responders[ip, default: 0] += 1 }
            if r.unreachable { unreachable += 1 }
            if let pi = prevIndex, let pr = prevRTT, pi == roundIndex - 1, prevResponder == r.responder {
                jitterSum += abs(rtt - pr)
                jitterCount += 1
            }
            prevIndex = roundIndex
            prevRTT = rtt
            prevResponder = r.responder
        case .lost:
            lost += 1
            prevIndex = nil
        case .notProbed:
            notProbed += 1
            prevIndex = nil
        case .failed:
            failed += 1
            prevIndex = nil
        }
    }

    var sent: Int { rtts.count + lost }
}

// MARK: - Results

public struct HopStats: Sendable, Equatable {
    public var sent: Int
    public var received: Int
    public var lost: Int
    public var notProbed: Int
    public var lossPct: Double
    public var lossLowerPct: Double
    public var lossUpperPct: Double
    public var min: Double?
    public var max: Double?
    public var avg: Double?
    public var p50: Double?
    public var p95: Double?
    public var stdDev: Double?
    public var jitter: Double?
    public var current: HopResult?

    init(_ a: HopAccumulator) {
        let sorted = a.rtts.sorted()
        sent = a.sent
        received = a.rtts.count
        lost = a.lost
        notProbed = a.notProbed
        lossPct = sent > 0 ? Double(lost) / Double(sent) * 100 : 0
        let w = StatMath.wilson(lost: lost, of: sent)
        lossLowerPct = w.lower * 100
        lossUpperPct = w.upper * 100
        min = sorted.first
        max = sorted.last
        if !sorted.isEmpty {
            let mean = sorted.reduce(0, +) / Double(sorted.count)
            avg = mean
            stdDev = (sorted.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(sorted.count)).squareRoot()
        }
        p50 = StatMath.percentile(sorted, 0.5)
        p95 = StatMath.percentile(sorted, 0.95)
        jitter = a.jitterCount > 0 ? a.jitterSum / Double(a.jitterCount) : nil
        current = a.current
    }

    /// Low-sample marker (statistics of fewer than 30 probes are noisy).
    public var lowSample: Bool { sent < 30 }
}

public struct HopRow: Identifiable, Sendable {
    public var id: String { "\(routeID)-\(isDestination ? "d" : String(ttl))" }
    public var routeID: Int
    public var ttl: Int
    public var isDestination: Bool
    /// Responders at this TTL with their share of answers, most frequent first.
    public var responders: [(ip: IPAddr, share: Double)]
    public var stats: HopStats

    public var primary: IPAddr? { responders.first?.ip }

    /// An intermediate hop that got probes but never answered. Many routers do not send
    /// Time Exceeded. This is "no data", not 100 % loss: the packets went through.
    /// A destination without answers is real loss, so it is never silent.
    public var isSilent: Bool { !isDestination && stats.sent > 0 && stats.received == 0 }
}

public struct Attribution: Sendable, Equatable {
    public enum Kind: String, Sendable { case loss, latency }
    public enum Location: String, Sendable {
        case localNetwork = "your local network"
        case isp = "your ISP"
        case internet = "the internet / destination network"
    }
    public enum Confidence: String, Sendable { case high = "High", medium = "Medium", low = "Low" }

    public var kind: Kind
    public var ttl: Int
    public var responder: IPAddr?
    public var location: Location
    public var confidence: Confidence
    public var message: String
}

public struct HopHint: Sendable, Equatable {
    public var ttl: Int
    public var message: String
}

public struct RouteSection: Identifiable, Sendable {
    public var id: Int { routeID }
    public var routeID: Int
    public var firstSeen: Date
    public var lastSeen: Date
    public var roundCount: Int
    public var rows: [HopRow]
    public var attribution: [Attribution]
    public var hints: [HopHint]
}

public struct DestinationSummary: Sendable {
    public var stats: HopStats
    /// Estimated MOS; nil without answers.
    public var mos: Double?
}

public struct WindowStats: Sendable {
    public var from: Date
    public var to: Date
    public var roundCount: Int
    /// Newest route first.
    public var sections: [RouteSection]
    public var destination: DestinationSummary

    public static let empty = WindowStats(from: .distantPast, to: .distantPast, roundCount: 0, sections: [],
                                          destination: DestinationSummary(stats: HopStats(HopAccumulator()), mos: nil))
}

public struct AttributionSettings: Sendable, Equatable {
    /// Destination loss (%) that counts as a problem.
    public var lossThresholdPct: Double = 1.0
    /// Tolerance (percentage points) when loss "continues downstream".
    public var lossTolerancePct: Double = 1.0
    /// Destination p95 latency (ms) that counts as a problem.
    public var latencyThresholdMs: Double = 100
    public var minSamples = 30

    public init() {}
}

// MARK: - Computation

public enum Stats {
    /// Statistics for a window. Rounds are split by route, so one TTL never mixes two routers.
    public static func compute(_ rounds: some Collection<RoundRecord>, settings: AttributionSettings = .init()) -> WindowStats {
        guard let first = rounds.first else { return .empty }
        var byRoute: [Int: [RoundRecord]] = [:]
        var destAcc = HopAccumulator()
        var from = first.time, to = first.time
        for r in rounds {
            byRoute[r.routeID, default: []].append(r)
            destAcc.add(r.destination, roundIndex: r.index, time: r.time)
            from = Swift.min(from, r.time)
            to = Swift.max(to, r.time)
        }
        var sections: [RouteSection] = []
        for (routeID, list) in byRoute {
            sections.append(section(routeID: routeID, rounds: list, settings: settings))
        }
        sections.sort { $0.lastSeen > $1.lastSeen }

        let dstats = HopStats(destAcc)
        var mos: Double?
        if let p50 = dstats.p50 {
            mos = StatMath.mos(rttP50: p50, jitter: dstats.jitter ?? 0, loss: dstats.lossPct / 100)
        }
        return WindowStats(from: from, to: to, roundCount: rounds.count, sections: sections,
                           destination: DestinationSummary(stats: dstats, mos: mos))
    }

    static func section(routeID: Int, rounds: [RoundRecord], settings: AttributionSettings) -> RouteSection {
        // Destination TTL of the route = most common TTL where the destination answered.
        var ttlVotes: [Int: Int] = [:]
        for r in rounds { if let d = r.destinationTTL { ttlVotes[d, default: 0] += 1 } }
        let destTTL = ttlVotes.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key

        let maxLen = rounds.map(\.hops.count).max() ?? 0
        let intermediateCount = destTTL.map { $0 - 1 } ?? maxLen
        var accs = [HopAccumulator](repeating: HopAccumulator(), count: intermediateCount)
        var destAcc = HopAccumulator()
        for r in rounds {
            for ttl in stride(from: 1, through: intermediateCount, by: 1)
                where ttl <= r.hops.count && (r.destinationTTL.map { ttl < $0 } ?? true) {
                accs[ttl - 1].add(r.hops[ttl - 1], roundIndex: r.index, time: r.time)
            }
            destAcc.add(r.destination, roundIndex: r.index, time: r.time)
        }

        var rows: [HopRow] = []
        for (i, a) in accs.enumerated() {
            rows.append(HopRow(routeID: routeID, ttl: i + 1, isDestination: false,
                               responders: shares(a.responders), stats: HopStats(a)))
        }
        // Without a destination answer, trailing hops that never answered add nothing.
        if destTTL == nil {
            while let last = rows.last, last.stats.received == 0, rows.count > 1,
                  rows[rows.count - 2].stats.received == 0 {
                rows.removeLast()
            }
        }
        let target = rounds.last?.target
        var destResponders = shares(destAcc.responders)
        if destResponders.isEmpty, let t = target { destResponders = [(t, 0)] }
        rows.append(HopRow(routeID: routeID, ttl: destTTL ?? (rows.count + 1), isDestination: true,
                           responders: destResponders, stats: HopStats(destAcc)))

        let (attr, hints) = attribute(rows: rows, settings: settings)
        return RouteSection(routeID: routeID, firstSeen: rounds.map(\.time).min() ?? .distantPast,
                            lastSeen: rounds.map(\.time).max() ?? .distantPast, roundCount: rounds.count,
                            rows: rows, attribution: attr, hints: hints)
    }

    static func shares(_ counts: [IPAddr: Int]) -> [(ip: IPAddr, share: Double)] {
        let total = Double(counts.values.reduce(0, +))
        guard total > 0 else { return [] }
        return counts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .map { ($0.key, Double($0.value) / total) }
    }

    // MARK: Attribution

    /// Loss or latency at a hop matters only when it continues to every later hop,
    /// including the destination. Routers often rate-limit their own ICMP answers while
    /// they forward traffic without problems.
    static func attribute(rows: [HopRow], settings: AttributionSettings) -> ([Attribution], [HopHint]) {
        guard let dest = rows.last, dest.isDestination else { return ([], []) }
        var out: [Attribution] = []
        var hints: [HopHint] = []
        let localCount = rows.prefix { $0.primary?.isPrivate ?? false }.count
        let firstPublic = rows.firstIndex { r in r.primary.map { !$0.isPrivate && !$0.isCGNAT } ?? false }

        func location(_ row: HopRow) -> Attribution.Location {
            if row.ttl <= localCount { return .localNetwork }
            if row.primary?.isCGNAT == true { return .isp }
            if let fp = firstPublic, row.ttl <= rows[fp].ttl + 1 { return .isp }
            if firstPublic == nil { return .isp }
            return .internet
        }

        let silentDest = dest.stats.received == 0
        let reference: HopRow? = silentDest
            ? rows.dropLast().last { $0.stats.received > 0 }
            : dest
        let usable = rows.filter { $0.stats.received > 0 && $0.stats.sent >= settings.minSamples }

        // Loss.
        if let ref = reference, ref.stats.lossPct >= settings.lossThresholdPct, ref.stats.lost > 0 || silentDest {
            let refLoss = silentDest ? 100.0 : ref.stats.lossPct
            let need = refLoss - settings.lossTolerancePct
            let candidates = usable.filter { $0.ttl <= ref.ttl || $0.isDestination }
            func continues(from idx: Int) -> Bool {
                candidates[idx...].allSatisfy { $0.stats.lossUpperPct >= need || ($0.isDestination && silentDest) }
            }
            if let k = candidates.indices.first(where: { continues(from: $0) }) {
                let row = candidates[k]
                var conf: Attribution.Confidence
                if silentDest {
                    conf = .low
                } else if k > 0 {
                    let prev = candidates[k - 1]
                    let separated = prev.stats.lossUpperPct < row.stats.lossLowerPct
                    conf = (prev.stats.sent >= 100 && row.stats.sent >= 100 && separated) ? .high : .medium
                } else {
                    conf = .medium
                }
                let where_ = row.isDestination ? "at the destination" : "at hop \(row.ttl)"
                var msg = String(format: "%.1f %% loss at the destination likely starts %@ (%@).", refLoss, where_, location(row).rawValue)
                if silentDest {
                    msg = "The destination does not answer. The last answering hop is \(row.ttl) (\(location(row).rawValue)). Try a UDP probe."
                }
                out.append(Attribution(kind: .loss, ttl: row.ttl, responder: row.primary, location: location(row),
                                       confidence: conf, message: msg))
            }
        }

        // Latency.
        if !silentDest, let dp95 = dest.stats.p95, dp95 > settings.latencyThresholdMs, let dp50 = dest.stats.p50 {
            let tol = Swift.max(5, dp50 * 0.25)
            let candidates = usable
            if let k = candidates.indices.first(where: { idx in
                candidates[idx...].allSatisfy { ($0.stats.p50 ?? 0) >= dp50 - tol }
            }) {
                let row = candidates[k]
                let where_ = row.isDestination ? "at the destination" : "at hop \(row.ttl)"
                out.append(Attribution(kind: .latency, ttl: row.ttl, responder: row.primary, location: location(row),
                                       confidence: k > 0 && row.stats.sent >= 100 ? .medium : .low,
                                       message: String(format: "High latency (p95 %.0f ms) likely starts %@ (%@).", dp95, where_, location(row).rawValue)))
            }
        }

        // Hints: intermediate loss that does not continue downstream.
        for (i, row) in rows.enumerated() where !row.isDestination && row.stats.lost > 0 && row.stats.received > 0 {
            let later = rows[(i + 1)...].filter { $0.stats.received > 0 }
            guard let minLater = later.map(\.stats.lossPct).min() else { continue }
            if row.stats.lossLowerPct > minLater + settings.lossTolerancePct {
                hints.append(HopHint(ttl: row.ttl, message: String(format: "Hop %d: %.0f %% loss does not continue to later hops. This is likely ICMP rate limiting at that router, not real loss.", row.ttl, row.stats.lossPct)))
            }
        }
        return (out, hints)
    }

    // MARK: Timeline

    public struct Bucket: Identifiable, Sendable, Equatable {
        public var id: Date { start }
        public var start: Date
        public var end: Date
        public var min: Double?
        public var avg: Double?
        public var max: Double?
        public var sent: Int
        public var lost: Int
        public var lossPct: Double { sent > 0 ? Double(lost) / Double(sent) * 100 : 0 }
        public var hasData: Bool { sent > 0 }
    }

    /// Buckets results of one hop over [from, to). `select` returns the hop result of a
    /// round, or nil when the round has no result for that hop (not counted at all).
    ///
    /// `aligned`: the bucket edges are at multiples of the bucket width (Unix time), not at
    /// `from`. Then a bucket has the same rounds when the window moves (Live), so the graph
    /// does not change its shape at each refresh. The first and the last bucket are cut to
    /// [from, to), and there can be one bucket more than `n`.
    public static func timeline(_ rounds: some Collection<RoundRecord>, from: Date, to: Date, buckets n: Int,
                                aligned: Bool = false, select: (RoundRecord) -> HopResult?) -> [Bucket] {
        let n = Swift.max(1, n)
        let span = to.timeIntervalSince(from)
        guard span > 0 else { return [] }
        let width = span / Double(n)
        // Grid index of the first bucket (aligned), and the bucket count.
        let k0 = aligned ? (from.timeIntervalSince1970 / width).rounded(.down) : 0
        let count = aligned ? Swift.max(1, Int((to.timeIntervalSince1970 / width).rounded(.up) - k0)) : n
        func index(_ time: Date) -> Int {
            let i = aligned ? Int(time.timeIntervalSince1970 / width - k0) : Int(time.timeIntervalSince(from) / width)
            return Swift.min(count - 1, Swift.max(0, i))
        }
        var mins = [Double](repeating: .infinity, count: count)
        var maxs = [Double](repeating: -.infinity, count: count)
        var sums = [Double](repeating: 0, count: count)
        var answered = [Int](repeating: 0, count: count)
        var sent = [Int](repeating: 0, count: count)
        var lost = [Int](repeating: 0, count: count)
        for r in rounds {
            let t = r.time.timeIntervalSince(from)
            guard t >= 0, t < span, let h = select(r) else { continue }
            let b = index(r.time)
            switch h.status {
            case .answered:
                guard let v = h.rtt.map(Double.init) else { continue }
                sent[b] += 1
                answered[b] += 1
                sums[b] += v
                mins[b] = Swift.min(mins[b], v)
                maxs[b] = Swift.max(maxs[b], v)
            case .lost:
                sent[b] += 1
                lost[b] += 1
            case .notProbed, .failed:
                continue
            }
        }
        let all = (0..<count).map { i in
            let s: Date, e: Date
            if aligned {
                s = Swift.max(from, Date(timeIntervalSince1970: (k0 + Double(i)) * width))
                e = Swift.min(to, Date(timeIntervalSince1970: (k0 + Double(i) + 1) * width))
            } else {
                s = from.addingTimeInterval(Double(i) * width)
                e = s.addingTimeInterval(width)
            }
            return Bucket(start: s, end: e,
                          min: answered[i] > 0 ? mins[i] : nil,
                          avg: answered[i] > 0 ? sums[i] / Double(answered[i]) : nil,
                          max: answered[i] > 0 ? maxs[i] : nil,
                          sent: sent[i], lost: lost[i])
        }
        // A rounding error can add an empty bucket at `to`.
        return aligned ? all.filter { $0.end > $0.start } : all
    }

    /// Selects the result of the hop where `responder` answers, for `timeline`.
    /// For each route it uses the TTL where the responder answered most often, so lost
    /// probes at that hop count as loss. Rounds of routes without the responder give nil.
    public static func hopSelector(responder: IPAddr, rounds: some Collection<RoundRecord>) -> @Sendable (RoundRecord) -> HopResult? {
        var counts: [Int: [Int: Int]] = [:]   // route → ttl → answers
        for r in rounds {
            for (i, h) in r.hops.enumerated() where h.status == .answered && h.responder == responder {
                counts[r.routeID, default: [:]][i + 1, default: 0] += 1
            }
        }
        let ttlByRoute = counts.mapValues { $0.max { $0.value < $1.value }!.key }
        return { r in
            guard let ttl = ttlByRoute[r.routeID], ttl <= r.hops.count else { return nil }
            let h = r.hops[ttl - 1]
            if h.status == .answered, h.responder != responder { return nil }
            return h
        }
    }
}

// MARK: - Status

public enum TargetStatus: Sendable, Equatable {
    case unknown
    case ok
    case warning(String)
    case down

    public var severity: Int {
        switch self {
        case .unknown: return 0
        case .ok: return 1
        case .warning: return 2
        case .down: return 3
        }
    }
}

public struct StatusThresholds: Sendable, Equatable {
    public var downConsecutiveLosses = 5
    public var lossPct = 3.0
    public var lossWindow: TimeInterval = 300
    public var latencyP95Ms = 100.0
    public var latencyWindow: TimeInterval = 180
    public var jitterMs = 30.0
    public var jitterWindow: TimeInterval = 300

    public init() {}
}

public extension Stats {
    /// OK / Warning / Down from the newest rounds (ordered by time, oldest first).
    static func status(_ rounds: some BidirectionalCollection<RoundRecord>, now: Date, thresholds t: StatusThresholds = .init()) -> TargetStatus {
        guard !rounds.isEmpty else { return .unknown }
        let tail = rounds.suffix(t.downConsecutiveLosses)
        if tail.count >= t.downConsecutiveLosses, tail.allSatisfy({ $0.destination.status == .lost }) { return .down }

        func window(_ seconds: TimeInterval) -> HopStats {
            var recent: [RoundRecord] = []
            for r in rounds.reversed() {
                if now.timeIntervalSince(r.time) > seconds { break }
                recent.append(r)
            }
            var acc = HopAccumulator()
            for r in recent.reversed() { acc.add(r.destination, roundIndex: r.index, time: r.time) }
            return HopStats(acc)
        }
        let loss = window(t.lossWindow)
        if loss.sent >= 10, loss.lossPct > t.lossPct { return .warning(String(format: "Loss %.1f %%", loss.lossPct)) }
        let lat = window(t.latencyWindow)
        if lat.received >= 10, let p95 = lat.p95, p95 > t.latencyP95Ms { return .warning(String(format: "p95 %.0f ms", p95)) }
        let jit = window(t.jitterWindow)
        if let j = jit.jitter, jit.received >= 10, j > t.jitterMs { return .warning(String(format: "Jitter %.0f ms", j)) }
        return .ok
    }
}
