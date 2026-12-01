import Foundation
@testable import HopTraceCore
@testable import HopTraceEngine

func ip(_ s: String) -> IPAddr { IPAddr(s)! }

/// Builds a round. Each hop: (responder, rtt) — nil rtt = lost, responder "-" = not probed.
func makeRound(_ index: Int, route: Int = 1, target: String = "9.9.9.9",
               hops: [(String?, Double?)], destinationAnswered: Bool = true, start: Date = Date(timeIntervalSince1970: 1_000_000)) -> RoundRecord {
    let results: [HopResult] = hops.map { h in
        if h.0 == "-" { return .notProbed }
        guard let rtt = h.1 else { return .lost }
        return HopResult(status: .answered, responder: h.0.map(ip), rtt: Float(rtt))
    }
    let destTTL = destinationAnswered ? results.count : nil
    return RoundRecord(index: index, time: start.addingTimeInterval(Double(index) * 2.5), hops: results,
                       destination: destinationAnswered ? results.last! : .lost,
                       destinationTTL: destTTL, routeID: route, target: ip(target))
}

final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [SessionEvent] = []
    func add(_ e: SessionEvent) { lock.withLock { _events.append(e) } }
    var events: [SessionEvent] { lock.withLock { _events } }
    var rounds: [RoundRecord] { events.compactMap { if case .round(let r) = $0 { return r } else { return nil } } }
    var sendErrors: [String?] { events.compactMap { if case .sendError(let m) = $0 { return .some(m) } else { return nil } } }
    var changes: [RouteChange] { events.compactMap { if case .routeChange(let c) = $0 { return c } else { return nil } } }
}

/// Simulated network: path[0..n-2] are routers, path[n-1] is the destination.
final class SimulatedNetwork: Prober, @unchecked Sendable {
    private let lock = NSLock()
    private var _path: [IPAddr]
    private var _silent: Set<IPAddr> = []
    private var _probes: [ProbeRequest] = []
    private var _sendFailure: String?
    private var _activeRounds: [Int: Int] = [:]
    private var _maxActiveRounds = 0
    /// Simulates a prober that sends one probe at a time (Linux UDP without root).
    var oneAtATime = false
    /// Time for each probe.
    var delay: Duration = .zero

    init(path: [String]) { _path = path.map(ip) }

    func sendsOneAtATime(_ proto: ProbeProtocol) -> Bool { oneAtATime }
    /// The largest number of rounds that had probes in flight at the same time.
    var maxActiveRounds: Int { lock.withLock { _maxActiveRounds } }

    var path: [IPAddr] {
        get { lock.withLock { _path } }
        set { lock.withLock { _path = newValue } }
    }
    var silent: Set<IPAddr> {
        get { lock.withLock { _silent } }
        set { lock.withLock { _silent = newValue } }
    }
    var sendFailure: String? {
        get { lock.withLock { _sendFailure } }
        set { lock.withLock { _sendFailure = newValue } }
    }
    var probes: [ProbeRequest] { lock.withLock { _probes } }
    func resetProbes() { lock.withLock { _probes.removeAll() } }

    func probe(_ r: ProbeRequest) async -> ProbeOutcome {
        let (path, silent, failure) = lock.withLock { () -> ([IPAddr], Set<IPAddr>, String?) in
            _probes.append(r)
            _activeRounds[r.round, default: 0] += 1
            _maxActiveRounds = max(_maxActiveRounds, _activeRounds.count)
            return (_path, _silent, _sendFailure)
        }
        defer {
            lock.withLock {
                _activeRounds[r.round]! -= 1
                if _activeRounds[r.round] == 0 { _activeRounds[r.round] = nil }
            }
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        if let failure { return .failed(failure) }
        let hopIndex = min(r.ttl, path.count) - 1
        let responder = path[hopIndex]
        if silent.contains(responder) { return .timeout }
        let rtt = Double(hopIndex + 1) * 2
        if hopIndex == path.count - 1 {
            return .reply(from: responder, rttMs: rtt, kind: r.flow.proto == .udp ? .unreachable(code: 3) : .echoReply)
        }
        return .reply(from: responder, rttMs: rtt, kind: .timeExceeded)
    }
}
