import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct RouteTrackerTests {
    typealias Route = RouteTracker.Route
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func missingAnswerIsNotAChange() {
        var t = RouteTracker(confirmRounds: 3)
        #expect(t.observe(Route(hops: [ip("10.0.0.1"), ip("10.0.0.2"), ip("9.9.9.9")], reachedDestination: true), at: t0) == nil)
        for _ in 0..<5 {
            #expect(t.observe(Route(hops: [ip("10.0.0.1"), nil, ip("9.9.9.9")], reachedDestination: true), at: t0) == nil)
        }
        #expect(t.currentID == 1)
    }

    @Test func changeNeedsConfirmation() {
        var t = RouteTracker(confirmRounds: 3)
        let a = Route(hops: [ip("10.0.0.1"), ip("10.0.0.2"), ip("9.9.9.9")], reachedDestination: true)
        let b = Route(hops: [ip("10.0.0.1"), ip("10.0.0.3"), ip("9.9.9.9")], reachedDestination: true)
        _ = t.observe(a, at: t0)
        #expect(t.observe(b, at: t0) == nil)
        #expect(t.observe(a, at: t0) == nil)   // flap back resets
        #expect(t.observe(b, at: t0) == nil)
        #expect(t.observe(b, at: t0) == nil)
        let c = t.observe(b, at: t0.addingTimeInterval(10))
        #expect(c?.oldRouteID == 1)
        #expect(c?.newRouteID == 2)
        #expect(c?.newHops[1] == ip("10.0.0.3"))
        #expect(t.responder(atTTL: 2) == ip("10.0.0.3"))
    }

    @Test func refinementFillsUnknownHops() {
        var t = RouteTracker(confirmRounds: 3)
        _ = t.observe(Route(hops: [ip("10.0.0.1"), nil, ip("9.9.9.9")], reachedDestination: true), at: t0)
        _ = t.observe(Route(hops: [ip("10.0.0.1"), ip("10.0.0.2"), ip("9.9.9.9")], reachedDestination: true), at: t0)
        #expect(t.responder(atTTL: 2) == ip("10.0.0.2"))
        #expect(t.currentID == 1)
    }

    @Test func longerPathIsAChange() {
        var t = RouteTracker(confirmRounds: 2)
        _ = t.observe(Route(hops: [ip("10.0.0.1"), ip("9.9.9.9")], reachedDestination: true), at: t0)
        let longer = Route(hops: [ip("10.0.0.1"), ip("10.0.0.5"), ip("9.9.9.9")], reachedDestination: true)
        _ = t.observe(longer, at: t0)
        #expect(t.observe(longer, at: t0) != nil)
    }
}

@Suite struct TraceSessionTests {
    func session(_ net: SimulatedNetwork, proto: ProbeProtocol = .icmp, budget: ResponderBudget = ResponderBudget(rate: 0),
                 collector: Collector) -> TraceSession {
        var s = EngineSettings()
        s.pacingMs = 0
        s.routeConfirmRounds = 2
        let cfg = TargetConfig(host: "9.9.9.9", proto: proto)
        return TraceSession(config: cfg, prober: net, budget: budget, settings: s, address: ip("9.9.9.9")) { collector.add($0) }
    }

    @Test func discoveryThenSteadyState() async {
        let net = SimulatedNetwork(path: ["192.168.1.1", "80.0.0.1", "80.0.1.1", "81.0.0.1", "9.9.9.9"])
        let c = Collector()
        let s = session(net, collector: c)
        let r0 = await s.runRound(index: 0, at: Date())
        #expect(net.probes.count == 30)              // discovery probes TTL 1...30
        #expect(r0?.destinationTTL == 5)
        #expect(r0?.hops.count == 5)
        #expect(r0?.destination.status == .answered)
        net.resetProbes()
        _ = await s.runRound(index: 1, at: Date())
        #expect(net.probes.count == 5)               // steady state: TTL 1...5
        #expect(Set(net.probes.map(\.sequence)).count == 5)
    }

    @Test func udpDestinationIsPortUnreachable() async {
        let net = SimulatedNetwork(path: ["192.168.1.1", "9.9.9.9"])
        let c = Collector()
        let s = session(net, proto: .udp, collector: c)
        let r = await s.runRound(index: 0, at: Date())
        #expect(r?.destinationTTL == 2)
        #expect(net.probes.count == 30)
    }

    @Test func longerPathTriggersDiscoveryAndRouteChange() async {
        let net = SimulatedNetwork(path: ["192.168.1.1", "80.0.0.1", "9.9.9.9"])
        let c = Collector()
        let s = session(net, collector: c)
        let t0 = Date()
        _ = await s.runRound(index: 0, at: t0)
        _ = await s.runRound(index: 1, at: t0)
        net.path = [ip("192.168.1.1"), ip("80.0.0.1"), ip("80.0.0.7"), ip("9.9.9.9")]
        let r2 = await s.runRound(index: 2, at: t0)  // probes 1...3; TTL 3 is now Time Exceeded
        #expect(r2?.destination.status == .lost)
        net.resetProbes()
        let r3 = await s.runRound(index: 3, at: t0)  // discovery again
        #expect(net.probes.count == 30)
        #expect(r3?.destinationTTL == 4)
        _ = await s.runRound(index: 4, at: t0)
        #expect(c.changes.count == 1)
        #expect(c.rounds.last?.routeID == 2)
    }

    @Test func silentDestinationProbesBeyondLastAnswer() async {
        let net = SimulatedNetwork(path: ["192.168.1.1", "80.0.0.1", "9.9.9.9"])
        net.silent = [ip("9.9.9.9")]
        let c = Collector()
        let s = session(net, collector: c)
        _ = await s.runRound(index: 0, at: Date())
        net.resetProbes()
        let r = await s.runRound(index: 1, at: Date())
        // Last answering TTL is 2 (TTLs >= 3 reach the silent destination) → probe 2 + 3 = 5.
        #expect(net.probes.count == 5)
        #expect(r?.destination.status == .lost)
    }

    @Test func budgetSkipsSharedHopsButNeverTheDestination() async {
        let net = SimulatedNetwork(path: ["192.168.1.1", "80.0.0.1", "9.9.9.9"])
        let c = Collector()
        let budget = ResponderBudget(rate: 0.0001, burst: 1)
        let s = session(net, budget: budget, collector: c)
        _ = await s.runRound(index: 0, at: Date())   // discovery: no route yet, no budget
        _ = await s.runRound(index: 1, at: Date())   // uses the single token of each router
        let r = await s.runRound(index: 2, at: Date())
        #expect(r?.hops[0].status == .notProbed)
        #expect(r?.hops[1].status == .notProbed)
        #expect(r?.destination.status == .answered)
        let row = Stats.compute(c.rounds).sections[0].rows[0]
        #expect(row.stats.lost == 0)
        #expect(row.stats.notProbed >= 1)
    }

    /// A UDP probe to the destination gets an ICMP Port Unreachable, which uses the same
    /// ICMP rate limit of that router as Time Exceeded. When the destination is also the
    /// first hop of other targets (the gateway), its probes must use the shared budget, or
    /// the gateway drops the replies and the destination shows false loss.
    @Test func udpDestinationProbesUseTheSharedBudget() async {
        var settings = EngineSettings()
        settings.pacingMs = 0
        settings.routeConfirmRounds = 2
        let budget = ResponderBudget(rate: 0.0001, burst: 2)
        let gatewayNet = SimulatedNetwork(path: ["192.168.1.1"])
        let gateway = TraceSession(config: TargetConfig(host: "192.168.1.1", proto: .udp), prober: gatewayNet,
                                   budget: budget, settings: settings, address: ip("192.168.1.1")) { _ in }
        let farNet = SimulatedNetwork(path: ["192.168.1.1", "80.0.0.1", "9.9.9.9"])
        let far = TraceSession(config: TargetConfig(host: "9.9.9.9", proto: .icmp), prober: farNet,
                               budget: budget, settings: settings, address: ip("9.9.9.9")) { _ in }
        _ = await far.runRound(index: 0, at: Date())      // discovery: no budget
        _ = await gateway.runRound(index: 0, at: Date())  // discovery: no budget
        // Two destination probes to the gateway use both tokens of the gateway.
        #expect(await gateway.runRound(index: 1, at: Date())?.destination.status == .answered)
        #expect(await gateway.runRound(index: 2, at: Date())?.destination.status == .answered)
        let r = await far.runRound(index: 1, at: Date())
        #expect(r?.hops[0].status == .notProbed)
        #expect(r?.destination.status == .answered)
        // The destination probe is always sent, also when the budget is used up.
        #expect(await gateway.runRound(index: 3, at: Date())?.destination.status == .answered)
    }

    @Test func icmpDestinationProbesDoNotUseTheBudget() async {
        var settings = EngineSettings()
        settings.pacingMs = 0
        settings.routeConfirmRounds = 2
        let budget = ResponderBudget(rate: 0.0001, burst: 1)
        let gateway = TraceSession(config: TargetConfig(host: "192.168.1.1", proto: .icmp),
                                   prober: SimulatedNetwork(path: ["192.168.1.1"]),
                                   budget: budget, settings: settings, address: ip("192.168.1.1")) { _ in }
        for i in 0..<3 { _ = await gateway.runRound(index: i, at: Date()) }
        #expect(budget.take(ip("192.168.1.1")))   // Echo Reply is not an ICMP error
    }

    @Test func sendErrorsAreReportedOnceAndCleared() async {
        let net = SimulatedNetwork(path: ["192.168.1.1"])
        net.sendFailure = "No route to host"
        let c = Collector()
        let s = session(net, collector: c)
        _ = await s.runRound(index: 0, at: Date())
        _ = await s.runRound(index: 1, at: Date())
        #expect(c.sendErrors == ["No route to host"])
        net.sendFailure = nil
        _ = await s.runRound(index: 2, at: Date())
        #expect(c.sendErrors == ["No route to host", nil])
        #expect(c.rounds.last?.destination.status == .answered)
    }

    /// At app start, macOS can refuse the first sends ("No route to host") while it checks
    /// Local Network access. Such a round measured nothing, so it must not count as loss.
    @Test func roundWithFailedSendsIsNotLoss() async {
        let net = SimulatedNetwork(path: ["192.168.1.1"])
        net.sendFailure = "No route to host"
        let c = Collector()
        let s = session(net, collector: c)
        _ = await s.runRound(index: 0, at: Date())
        net.sendFailure = nil
        _ = await s.runRound(index: 1, at: Date().addingTimeInterval(1))
        let rounds = c.rounds
        #expect(rounds.first?.destination.status == .failed)
        let stats = Stats.compute(rounds)
        #expect(stats.destination.stats.sent == 1)
        #expect(stats.destination.stats.lost == 0)
        let t0 = rounds[0].time
        let buckets = Stats.timeline(rounds, from: t0, to: t0.addingTimeInterval(2), buckets: 1) { $0.destination }
        #expect(buckets[0].lost == 0)
    }

    /// Rounds that take longer than the interval overlap, except when the prober sends
    /// one probe at a time. Then a round must end before the next one starts, or
    /// probes from many rounds wait in the queue of the prober.
    @Test(arguments: [false, true]) func roundsOverlapOnlyWhenProberAllowsIt(oneAtATime: Bool) async throws {
        let net = SimulatedNetwork(path: ["192.168.1.1", "9.9.9.9"])
        net.oneAtATime = oneAtATime
        net.delay = .milliseconds(450)                 // longer than the interval (0.2 s)
        var settings = EngineSettings()
        settings.pacingMs = 0
        let cfg = TargetConfig(host: "9.9.9.9", interval: 0.2, proto: .udp)
        let s = TraceSession(config: cfg, prober: net, budget: ResponderBudget(rate: 0), settings: settings,
                             address: ip("9.9.9.9")) { _ in }
        await s.start()
        try await Task.sleep(for: .milliseconds(1200))
        await s.stop()
        if oneAtATime {
            #expect(net.maxActiveRounds == 1)
        } else {
            #expect(net.maxActiveRounds > 1)
        }
    }

    @Test func budgetTokenBucket() {
        let b = ResponderBudget(rate: 1, burst: 2)
        let r = ip("10.0.0.1")
        #expect(b.take(r, now: 0))
        #expect(b.take(r, now: 0))
        #expect(!b.take(r, now: 0.5))
        #expect(b.take(r, now: 1.6))
        #expect(ResponderBudget(rate: 0).take(r))
    }

    @Test func budgetChargeAlwaysSucceedsAndCanGoIntoDebt() {
        let b = ResponderBudget(rate: 1, burst: 2)
        let r = ip("10.0.0.1")
        for _ in 0..<4 { b.charge(r, now: 0) }   // 2 tokens, then 2 in debt
        #expect(!b.take(r, now: 2.5))           // debt paid back, 0.5 token
        #expect(b.take(r, now: 3.0))
        // The debt has a limit (one burst), so one spike does not block a router for long.
        for _ in 0..<100 { b.charge(r, now: 10) }
        #expect(b.take(r, now: 14.0))
    }
}
