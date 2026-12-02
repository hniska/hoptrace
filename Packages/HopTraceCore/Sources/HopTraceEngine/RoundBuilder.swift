#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// The round logic of one target, without I/O:
/// - which TTLs the next round probes (path length state),
/// - the expected path (for the responder budget),
/// - the change from probe outcomes to a `RoundRecord`, route changes and send errors.
///
/// `TraceSession` uses it for the rounds that it runs. `RemoteRun` uses it for the raw
/// rounds of the Windows agent, which runs the rounds but does not make the records.
/// The Windows agent has its own copy of the path length state (`agent-windows/planner.go`).
public struct RoundBuilder: Sendable {
    public private(set) var tracker: RouteTracker

    // Path length state (see probeLimit()).
    public private(set) var knownDestinationTTL: Int?
    private var lastAnsweredTTL = 0
    public private(set) var discovery = true
    private var lastDiscovery = Date.distantPast
    private var roundsWithoutDestination = 0
    private var lastSendError: String?

    public init(confirmRounds: Int) {
        tracker = RouteTracker(confirmRounds: confirmRounds)
    }

    public mutating func setConfirmRounds(_ rounds: Int) {
        tracker.confirmRounds = rounds
    }

    /// The target has a new address: the path is unknown again.
    public mutating func addressChanged(confirmRounds: Int) {
        tracker = RouteTracker(confirmRounds: confirmRounds)
        knownDestinationTTL = nil
        discovery = true
    }

    /// TTLs to probe in the next round.
    public func probeLimit(proto: ProbeProtocol, settings: EngineSettings) -> Int {
        let cap = proto == .udp ? min(settings.maxHops, Packets.udpMaxTTL) : settings.maxHops
        if discovery { return cap }
        if let d = knownDestinationTTL { return min(cap, d) }
        return min(cap, max(lastAnsweredTTL + 3, 4))
    }

    /// Call when a round starts.
    public mutating func roundStarted(at time: Date) {
        if discovery { lastDiscovery = time }
    }

    /// Expected responder at a TTL on the current route.
    public func expectedResponder(atTTL ttl: Int) -> IPAddr? {
        tracker.responder(atTTL: ttl)
    }

    /// Makes the record of a round from its outcomes (index = TTL - 1) and updates the state.
    /// `events` has, in this order: a send error change, a route change, the round.
    public mutating func finish(index: Int, time: Date, destination dest: IPAddr, outcomes: [ProbeOutcome],
                                settings: EngineSettings) -> (record: RoundRecord, events: [SessionEvent]) {
        var events: [SessionEvent] = []
        var results: [HopResult] = []
        results.reserveCapacity(outcomes.count)
        var destTTL: Int?
        for (i, o) in outcomes.enumerated() {
            switch o {
            case let .reply(from, rtt, kind):
                var unreachable = false
                var isDest = false
                switch kind {
                case .echoReply: isDest = true
                case .unreachable: unreachable = true; isDest = from == dest
                case .timeExceeded: break
                }
                results.append(HopResult(status: .answered, responder: from, rtt: Float(rtt), unreachable: unreachable))
                if isDest && destTTL == nil { destTTL = i + 1 }
            case .timeout: results.append(.lost)
            case .notProbed: results.append(.notProbed)
            case .failed: results.append(HopResult(status: .failed))
            }
        }

        // Report send errors once, and report when they stop.
        let failure = outcomes.lazy.compactMap { o -> String? in if case .failed(let m) = o { return m } else { return nil } }.first
        let anyReply = outcomes.contains { if case .reply = $0 { return true } else { return false } }
        if failure != lastSendError, failure != nil || anyReply {
            lastSendError = failure
            events.append(.sendError(failure))
        }

        let hops = destTTL.map { Array(results.prefix($0)) } ?? results
        // No reply from the destination: it is lost, unless the probe that had to reach it
        // (the highest TTL) was never sent. Then nothing was measured.
        let lastNotSent = outcomes.last.map { if case .failed = $0 { true } else { false } } ?? false
        let destination = destTTL.map { results[$0 - 1] } ?? (lastNotSent ? HopResult(status: .failed) : .lost)

        // Path length state.
        if let answered = hops.lastIndex(where: { $0.status == .answered }) { lastAnsweredTTL = answered + 1 }
        if let d = destTTL {
            knownDestinationTTL = d
            discovery = false
            roundsWithoutDestination = 0
        } else {
            roundsWithoutDestination += 1
            if let k = knownDestinationTTL, k <= results.count, results[k - 1].status == .answered,
               results[k - 1].responder != dest, !results[k - 1].unreachable {
                // Time Exceeded at the old destination TTL: the path became longer.
                discovery = true
            } else if discovery {
                discovery = false
            }
            if roundsWithoutDestination >= settings.silentAfterRounds { knownDestinationTTL = nil }
            if knownDestinationTTL == nil, time.timeIntervalSince(lastDiscovery) >= settings.rediscoverySeconds {
                discovery = true
            }
        }

        let change = tracker.observe(RouteTracker.Route(hops: hops.map(\.responder), reachedDestination: destTTL != nil), at: time)
        let record = RoundRecord(index: index, time: time, hops: hops, destination: destination,
                                 destinationTTL: destTTL, routeID: tracker.currentID, target: dest)
        if let change { events.append(.routeChange(change)) }
        events.append(.round(record))
        return (record, events)
    }
}
