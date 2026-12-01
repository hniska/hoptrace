#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// Detects path changes. A route is the list of responders per TTL (nil = no answer).
/// A missing answer never makes a route different; a different responder at a TTL, or a
/// different path length to the destination, does. A new route must be seen in
/// `confirmRounds` consecutive rounds before it counts.
public struct RouteTracker: Sendable {
    public struct Route: Equatable, Sendable {
        public var hops: [IPAddr?]
        public var reachedDestination: Bool

        public init(hops: [IPAddr?], reachedDestination: Bool) {
            self.hops = hops
            self.reachedDestination = reachedDestination
        }

        public init(_ r: RoundRecord) {
            self.init(hops: r.hops.map(\.responder), reachedDestination: r.destinationTTL != nil)
        }
    }

    public private(set) var current: Route?
    public private(set) var currentID = 0
    private var candidate: Route?
    private var candidateCount = 0
    private var changeTimes: [Date] = []
    public private(set) var multipath = false
    private var lastChange: Date?

    public var confirmRounds: Int
    public var multipathChanges = 3
    public var multipathWindow: TimeInterval = 600
    public var multipathExit: TimeInterval = 3600

    public init(confirmRounds: Int = 3) {
        self.confirmRounds = confirmRounds
    }

    public static func compatible(_ a: Route, _ b: Route) -> Bool {
        if a.reachedDestination && b.reachedDestination && a.hops.count != b.hops.count { return false }
        for i in 0..<min(a.hops.count, b.hops.count) {
            if let x = a.hops[i], let y = b.hops[i], x != y { return false }
        }
        return true
    }

    /// Fill unknown hops of `base` with known hops of `other`.
    static func refined(_ base: Route, with other: Route) -> Route {
        var r = base
        if other.reachedDestination && !base.reachedDestination {
            r.hops = Array(r.hops.prefix(other.hops.count))
            r.reachedDestination = true
        }
        if r.hops.count < other.hops.count && !r.reachedDestination {
            r.hops += Array(repeating: nil, count: other.hops.count - r.hops.count)
        }
        for i in 0..<min(r.hops.count, other.hops.count) where r.hops[i] == nil {
            r.hops[i] = other.hops[i]
        }
        return r
    }

    /// Feeds one round. Returns a change when a new route is confirmed.
    public mutating func observe(_ obs: Route, at time: Date) -> RouteChange? {
        if obs.hops.allSatisfy({ $0 == nil }) { return nil }
        if multipath, let last = lastChange, time.timeIntervalSince(last) > multipathExit {
            multipath = false
        }
        guard let cur = current else {
            current = obs
            currentID = 1
            return nil
        }
        if Self.compatible(obs, cur) {
            current = Self.refined(cur, with: obs)
            candidate = nil
            candidateCount = 0
            return nil
        }
        if let c = candidate, Self.compatible(obs, c) {
            candidate = Self.refined(c, with: obs)
            candidateCount += 1
        } else {
            candidate = obs
            candidateCount = 1
        }
        guard candidateCount >= confirmRounds, let newRoute = candidate else { return nil }
        let change = RouteChange(time: time, oldRouteID: currentID, newRouteID: currentID + 1,
                                 oldHops: cur.hops, newHops: newRoute.hops, multipath: false)
        current = newRoute
        currentID += 1
        candidate = nil
        candidateCount = 0
        lastChange = time
        changeTimes.append(time)
        changeTimes.removeAll { time.timeIntervalSince($0) > multipathWindow }
        if changeTimes.count > multipathChanges { multipath = true }
        var out = change
        out.multipath = multipath
        return out
    }

    /// Expected responder at a TTL on the current route.
    public func responder(atTTL ttl: Int) -> IPAddr? {
        guard let cur = current, ttl >= 1, ttl <= cur.hops.count else { return nil }
        return cur.hops[ttl - 1]
    }
}
