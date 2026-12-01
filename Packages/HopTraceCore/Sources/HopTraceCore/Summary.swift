import Foundation

/// Destination statistics of one target over a time window. Used by the summary view.
public struct TargetSummary: Sendable, Equatable {
    public var sent: Int
    public var received: Int
    public var lossPct: Double
    public var avg: Double?
    public var min: Double?
    public var max: Double?
    public var jitter: Double?
    public var stdDev: Double?
    /// Estimated MOS; nil without answers.
    public var mos: Double?
    /// RTT of the newest round in the window (nil = lost or no data).
    public var currentRTT: Double?
    /// True when the newest destination probe in the window was lost.
    public var currentLost: Bool
    /// Number of hops (TTL of the destination, or the deepest TTL that was probed); 0 without data.
    public var hopCount: Int
    /// Route changes inside the window.
    public var routeChanges: Int
    /// Time of the newest route change in the given list (also outside the window).
    public var lastRouteChange: Date?

    public static let empty = TargetSummary(sent: 0, received: 0, lossPct: 0, avg: nil, min: nil, max: nil, jitter: nil,
                                            stdDev: nil, mos: nil, currentRTT: nil, currentLost: false, hopCount: 0,
                                            routeChanges: 0, lastRouteChange: nil)

    /// Computes the summary of the rounds with from <= time < to.
    public static func compute(rounds: some Collection<RoundRecord>, routeChanges: [RouteChange],
                               from: Date, to: Date) -> TargetSummary {
        var acc = HopAccumulator()
        var newest: RoundRecord?
        for r in rounds where r.time >= from && r.time < to {
            acc.add(r.destination, roundIndex: r.index, time: r.time)
            if newest.map({ r.time >= $0.time }) ?? true { newest = r }
        }
        let st = HopStats(acc)
        var s = TargetSummary.empty
        s.sent = st.sent
        s.received = st.received
        s.lossPct = st.lossPct
        s.avg = st.avg
        s.min = st.min
        s.max = st.max
        s.jitter = st.jitter
        s.stdDev = st.stdDev
        if let p50 = st.p50 {
            s.mos = StatMath.mos(rttP50: p50, jitter: st.jitter ?? 0, loss: st.lossPct / 100)
        }
        if let r = newest {
            s.currentRTT = r.destination.status == .answered ? r.destination.rtt.map(Double.init) : nil
            s.currentLost = r.destination.status == .lost
            if let ttl = r.destinationTTL {
                s.hopCount = ttl
            } else if let i = r.hops.lastIndex(where: { $0.status != .notProbed }) {
                s.hopCount = i + 1
            }
        }
        s.routeChanges = routeChanges.filter { $0.time >= from && $0.time < to }.count
        s.lastRouteChange = routeChanges.map(\.time).max()
        return s
    }
}
