import Foundation
import Testing
@testable import HopTraceCore

/// Uses real sockets. Loopback tests always run (no root needed on macOS).
/// Internet tests run only with HOPTRACE_NETWORK_TESTS=1.
@Suite(.serialized) struct RealNetworkTests {
    static let internet = ProcessInfo.processInfo.environment["HOPTRACE_NETWORK_TESTS"] == "1"

    func request(_ dest: String, ttl: Int, proto: ProbeProtocol, seq: UInt16 = 1) -> ProbeRequest {
        let flow = ProbeFlow(id: UUID(), proto: proto, icmpIdentifier: UInt16.random(in: 1...0xffff), flowSum: 0x1234, udpPort: 33434)
        return ProbeRequest(destination: ip(dest), ttl: ttl, round: 0, sequence: seq, flow: flow, timeout: .seconds(2), payloadLength: 32)
    }

    @Test func icmpEchoOnLoopback() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        let out = await d.probe(request("127.0.0.1", ttl: 64, proto: .icmp))
        guard case let .reply(from, rtt, kind) = out else {
            Issue.record("no reply: \(out)")
            return
        }
        #expect(from == ip("127.0.0.1"))
        #expect(kind == .echoReply)
        #expect(rtt > 0 && rtt < 50)
    }

    @Test func udpPortUnreachableOnLoopback() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        let out = await d.probe(request("127.0.0.1", ttl: 64, proto: .udp))
        guard case let .reply(from, _, kind) = out else {
            Issue.record("no reply: \(out)")
            return
        }
        #expect(from == ip("127.0.0.1"))
        #expect(kind == .unreachable(code: 3))
    }

    @Test func manyConcurrentProbesAreMatched() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        let flow = ProbeFlow(id: UUID(), proto: .icmp, icmpIdentifier: 0x5151, flowSum: 0x1111, udpPort: 33434)
        let results = await withTaskGroup(of: ProbeOutcome.self) { g in
            for i in 0..<50 {
                g.addTask {
                    await d.probe(ProbeRequest(destination: ip("127.0.0.1"), ttl: 64, round: i, sequence: UInt16(i),
                                               flow: flow, timeout: .seconds(2), payloadLength: 16))
                }
            }
            return await g.reduce(into: []) { $0.append($1) }
        }
        #expect(results.count == 50)
        #expect(results.allSatisfy { if case .reply = $0 { true } else { false } })
    }

    @Test func timeoutForUnroutableAddress() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        var r = request("192.0.2.1", ttl: 64, proto: .icmp)    // TEST-NET-1, never answers
        r.timeout = .milliseconds(300)
        let start = Date()
        let out = await d.probe(r)
        let ok: Bool
        switch out {
        case .timeout, .failed: ok = true
        case .reply(_, _, .unreachable): ok = true
        default: ok = false
        }
        #expect(ok, "got \(out)")
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test(.enabled(if: RealNetworkTests.internet)) func ttlOneReachesFirstRouter() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        for proto in ProbeProtocol.allCases {
            let out = await d.probe(request("1.1.1.1", ttl: 1, proto: proto))
            guard case let .reply(_, _, kind) = out else {
                Issue.record("\(proto): no reply \(out)")
                continue
            }
            #expect(kind == .timeExceeded)
        }
    }

    @Test(.enabled(if: RealNetworkTests.internet)) func fullTraceToCloudflare() async throws {
        let d = ProbeDispatcher()
        defer { d.stop() }
        for proto in ProbeProtocol.allCases {
            let c = Collector()
            var settings = EngineSettings()
            settings.sharedHopBudget = 0
            let s = TraceSession(config: TargetConfig(host: "1.1.1.1", proto: proto), prober: d, budget: ResponderBudget(rate: 0),
                                 settings: settings, address: ip("1.1.1.1")) { c.add($0) }
            let r = await s.runRound(index: 0, at: Date())
            #expect(r?.destination.status == .answered, "\(proto)")
            #expect((r?.destinationTTL ?? 0) >= 2, "\(proto)")
            #expect(r?.hops.first?.responder?.isPrivate == true, "\(proto): first hop should be the local gateway")
        }
    }
}
