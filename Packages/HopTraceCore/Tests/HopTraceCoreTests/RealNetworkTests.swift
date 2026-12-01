import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

/// Uses real sockets. Loopback tests always run (no root needed on macOS).
/// Internet tests run only with HOPTRACE_NETWORK_TESTS=1.
@Suite(.serialized) struct RealNetworkTests {
    static let internet = ProcessInfo.processInfo.environment["HOPTRACE_NETWORK_TESTS"] == "1"

    /// Unprivileged ICMP sockets: always on macOS; on Linux only when the group of the
    /// user is in net.ipv4.ping_group_range (not on a standard Ubuntu installation).
    static let icmpPermitted: Bool = {
        #if os(Linux)
        guard let text = try? String(contentsOfFile: "/proc/sys/net/ipv4/ping_group_range", encoding: .utf8) else { return false }
        let r = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).compactMap { UInt32($0) }
        return r.count == 2 && r[0] <= getgid() && getgid() <= r[1]
        #else
        return true
        #endif
    }()
    static let protocols = ProbeProtocol.allCases.filter { $0 == .udp || icmpPermitted }

    func request(_ dest: String, ttl: Int, proto: ProbeProtocol, seq: UInt16 = 1) -> ProbeRequest {
        let flow = ProbeFlow(id: UUID(), proto: proto, icmpIdentifier: UInt16.random(in: 1...0xffff), flowSum: 0x1234, udpPort: 33434)
        return ProbeRequest(destination: ip(dest), ttl: ttl, round: 0, sequence: seq, flow: flow, timeout: .seconds(2), payloadLength: 32)
    }

    @Test(.enabled(if: RealNetworkTests.icmpPermitted)) func icmpEchoOnLoopback() async {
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

    @Test(.enabled(if: RealNetworkTests.icmpPermitted)) func manyConcurrentProbesAreMatched() async {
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
        var r = request("192.0.2.1", ttl: 64, proto: Self.icmpPermitted ? .icmp : .udp)    // TEST-NET-1, never answers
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
        for proto in Self.protocols {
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
        for proto in Self.protocols {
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

    #if os(Linux)
    /// Linux UDP: one probe in flight for each flow socket. Parallel calls must all get
    /// their own reply (the error queue cannot tell the TTL of a reply).
    @Test func linuxUDPParallelCallsOnOneFlowAreAllMatched() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        #expect(d.sendsOneAtATime(.udp))
        let flow = ProbeFlow(id: UUID(), proto: .udp, icmpIdentifier: 0, flowSum: 0, udpPort: 33434)
        let results = await withTaskGroup(of: ProbeOutcome.self) { g in
            for i in 0..<10 {
                g.addTask {
                    await d.probe(ProbeRequest(destination: ip("127.0.0.1"), ttl: 64, round: i, sequence: UInt16(i),
                                               flow: flow, timeout: .seconds(2), payloadLength: 0))
                }
            }
            return await g.reduce(into: []) { $0.append($1) }
        }
        #expect(results.allSatisfy { $0 == .reply(from: ip("127.0.0.1"), rttMs: rtt($0), kind: .unreachable(code: 3)) },
                "\(results)")
    }

    /// Linux UDP: when the destination answers at TTL d, the higher TTLs of the same
    /// round are not sent.
    @Test func linuxUDPSkipsTTLsAboveTheDestination() async {
        let d = ProbeDispatcher()
        defer { d.stop() }
        let flow = ProbeFlow(id: UUID(), proto: .udp, icmpIdentifier: 0, flowSum: 0, udpPort: 33434)
        var outcomes: [Int: ProbeOutcome] = [:]
        await withTaskGroup(of: (Int, ProbeOutcome).self) { g in
            for ttl in 1...5 {
                g.addTask {
                    if ttl > 1 { try? await Task.sleep(for: .milliseconds(5)) }   // TTL 1 first
                    return (ttl, await d.probe(ProbeRequest(destination: ip("127.0.0.1"), ttl: ttl, round: 3, sequence: UInt16(ttl),
                                                            flow: flow, timeout: .seconds(2), payloadLength: 0)))
                }
            }
            for await (t, o) in g { outcomes[t] = o }
        }
        #expect(outcomes[1].map { if case .reply(_, _, .unreachable) = $0 { true } else { false } } == true, "\(outcomes)")
        for ttl in 2...5 { #expect(outcomes[ttl] == .notProbed, "TTL \(ttl): \(String(describing: outcomes[ttl]))") }
    }

    /// A closed socket's file descriptor number is soon used again by a new socket. The
    /// receive loop must not read the new socket with the data of the old one (the
    /// reply was lost: regression).
    @Test func linuxReleasedSocketsDoNotStealReplies() async {
        var lost: [String] = []
        for i in 0..<40 {
            let d = ProbeDispatcher()
            let flow = ProbeFlow(id: UUID(), proto: .udp, icmpIdentifier: 0, flowSum: 0, udpPort: 33434)
            let out = await d.probe(ProbeRequest(destination: ip("127.0.0.1"), ttl: 64, round: i, sequence: 1,
                                                 flow: flow, timeout: .seconds(1), payloadLength: 0))
            if case .reply = out {} else { lost.append("dispatcher \(i): \(out)") }
            d.release(flow: flow.id)
            let flow2 = ProbeFlow(id: UUID(), proto: .udp, icmpIdentifier: 0, flowSum: 0, udpPort: 33434)
            let out2 = await d.probe(ProbeRequest(destination: ip("127.0.0.1"), ttl: 64, round: i, sequence: 2,
                                                  flow: flow2, timeout: .seconds(1), payloadLength: 0))
            if case .reply = out2 {} else { lost.append("flow after release \(i): \(out2)") }
            d.stop()
        }
        #expect(lost.isEmpty, "\(lost)")
    }

    private func rtt(_ o: ProbeOutcome) -> Double {
        if case let .reply(_, r, _) = o { return r }
        return -1
    }
    #endif
}
