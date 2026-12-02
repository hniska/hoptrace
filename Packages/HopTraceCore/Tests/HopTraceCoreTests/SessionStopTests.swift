import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct SessionStopTests {
    /// After stop() returns, no round may emit an event. This includes rounds in flight.
    @Test(arguments: [false, true]) func noEventsAfterStop(oneAtATime: Bool) async throws {
        let net = SimulatedNetwork(path: ["192.168.1.1", "9.9.9.9"])
        net.oneAtATime = oneAtATime
        net.delay = .milliseconds(300)
        var settings = EngineSettings()
        settings.pacingMs = 0
        let collector = Collector()
        let cfg = TargetConfig(host: "9.9.9.9", interval: 0.2, proto: .udp)
        let s = TraceSession(config: cfg, prober: net, budget: ResponderBudget(rate: 0), settings: settings,
                             address: ip("9.9.9.9")) { collector.add($0) }
        await s.start()
        for _ in 0..<100 where net.probes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!net.probes.isEmpty)
        await s.stop()
        let count = collector.events.count
        try await Task.sleep(for: .milliseconds(900))
        #expect(collector.events.count == count)
    }

    @Test(arguments: [false, true]) func startAfterStopEmitsAgain(oneAtATime: Bool) async throws {
        let net = SimulatedNetwork(path: ["192.168.1.1", "9.9.9.9"])
        net.oneAtATime = oneAtATime
        net.delay = .milliseconds(50)
        var settings = EngineSettings()
        settings.pacingMs = 0
        let collector = Collector()
        let cfg = TargetConfig(host: "9.9.9.9", interval: 0.2, proto: .udp)
        let s = TraceSession(config: cfg, prober: net, budget: ResponderBudget(rate: 0), settings: settings,
                             address: ip("9.9.9.9")) { collector.add($0) }
        await s.start()
        try await Task.sleep(for: .milliseconds(100))
        await s.stop()
        let count = collector.rounds.count
        await s.start()
        try await Task.sleep(for: .milliseconds(500))
        await s.stop()
        #expect(collector.rounds.count > count)
    }
}
