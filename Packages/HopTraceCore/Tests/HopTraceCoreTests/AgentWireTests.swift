import Foundation
import Testing
@testable import HopTraceEngine

@Suite struct AgentWireTests {
    func roundTrip(_ m: AgentMessage) throws -> AgentMessage {
        var r = AgentWire.Reader(expectMagic: false)
        let frames = try r.feed(AgentWire.encode(m.frame))
        #expect(frames.count == 1)
        return try #require(try AgentMessage(frame: frames[0]))
    }

    @Test func skipsShellNoiseBeforeMagic() throws {
        var r = AgentWire.Reader(expectMagic: true)
        let noise = Array("Welcome to fish\nHOPTRC0 not yet\n".utf8)
        let frame = AgentWire.encode(AgentMessage.stop.frame)
        #expect(try r.feed(noise).isEmpty)
        #expect(!r.foundMagic)
        // Magic value split over two reads.
        #expect(try r.feed(AgentWire.magic.prefix(3)).isEmpty)
        let frames = try r.feed(Array(AgentWire.magic.dropFirst(3)) + frame)
        #expect(r.foundMagic)
        #expect(frames.count == 1)
        #expect(frames[0].type == AgentWire.FrameType.stop.rawValue)
    }

    @Test func framesSplitAtEveryByte() throws {
        let messages: [AgentMessage] = [.hello(AgentHello()), .ping(AgentPing(deadline: 3600)), .stop]
        let bytes = AgentWire.magic + messages.flatMap { AgentWire.encode($0.frame) }
        var r = AgentWire.Reader(expectMagic: true)
        var frames: [AgentWire.Frame] = []
        for b in bytes { frames += try r.feed([b]) }
        #expect(frames.map(\.type) == messages.map(\.frame.type))
    }

    @Test func oversizedFrameIsAnError() {
        var r = AgentWire.Reader(expectMagic: false)
        let n = AgentWire.maxFrameLength + 1
        let header: [UInt8] = [7, UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24)]
        #expect(throws: AgentWire.ReadError.oversized(n)) { try r.feed(header) }
    }

    @Test func unknownFrameTypeIsSkipped() throws {
        var r = AgentWire.Reader(expectMagic: false)
        let frames = try r.feed(AgentWire.encode(AgentWire.Frame(type: 200, body: [1, 2, 3]))
                                + AgentWire.encode(AgentMessage.stop.frame))
        #expect(frames.count == 2)
        #expect(try AgentMessage(frame: frames[0]) == nil)
        #expect(try AgentMessage(frame: frames[1]) != nil)
    }

    @Test func truncatedBinaryBodyIsAnError() {
        let f = AgentWire.Frame(type: AgentWire.FrameType.round.rawValue, body: [1, 2, 3])
        #expect(throws: AgentMessage.DecodeError.truncated) { try AgentMessage(frame: f) }
        let j = AgentWire.Frame(type: AgentWire.FrameType.config.rawValue, body: Array("{".utf8))
        #expect(throws: (any Error).self) { try AgentMessage(frame: j) }
    }

    @Test func roundRoundTrip() throws {
        let id = UUID()
        let time = Date(timeIntervalSince1970: 1_764_620_000.125)
        let rec = RoundRecord(index: 42, time: time,
                              hops: [HopResult(status: .answered, responder: IPAddr("192.168.1.1"), rtt: 1.5, unreachable: false),
                                     .lost,
                                     HopResult(status: .answered, responder: IPAddr("1.1.1.1"), rtt: 12.25, unreachable: false)],
                              destination: HopResult(status: .answered, responder: IPAddr("1.1.1.1"), rtt: 12.25, unreachable: false),
                              destinationTTL: 3, routeID: 7, target: IPAddr("1.1.1.1")!)
        guard case let .round(seq, target, r) = try roundTrip(.round(seq: 1 << 40, target: id, rec)) else {
            Issue.record("not a round")
            return
        }
        #expect(seq == 1 << 40)
        #expect(target == id)
        #expect(r.time == time)
        #expect(r.index == 42 && r.routeID == 7 && r.destinationTTL == 3 && r.target == rec.target)
        #expect(r.hops == rec.hops)
        #expect(r.destination == rec.destination)
    }

    @Test func routeChangeRoundTrip() throws {
        let c = RouteChange(time: Date(timeIntervalSince1970: 1_764_620_001), oldRouteID: 1, newRouteID: 2,
                            oldHops: [IPAddr("10.0.0.1"), nil, IPAddr("1.1.1.1")],
                            newHops: [IPAddr("10.0.0.1"), IPAddr("2001:db8::1"), nil, IPAddr("1.1.1.1")], multipath: true)
        guard case let .routeChange(seq, _, r) = try roundTrip(.routeChange(seq: 9, target: UUID(), c)) else {
            Issue.record("not a route change")
            return
        }
        #expect(seq == 9)
        #expect(r.oldHops == c.oldHops && r.newHops == c.newHops)
        #expect(r.oldRouteID == 1 && r.newRouteID == 2 && r.multipath && r.time == c.time)
    }

    @Test func jsonMessagesRoundTrip() throws {
        let target = TargetConfig(host: "1.1.1.1", interval: 1, proto: .udp)
        var settings = EngineSettings()
        settings.timeout = 2
        let config = AgentConfig(configVersion: 3, targets: [target], settings: settings)
        guard case .config(let c) = try roundTrip(.config(config)) else { Issue.record("config"); return }
        #expect(c == config)

        let reply = AgentHelloReply(version: 1, agentVersion: "0.1", runID: "r1", os: "linux", arch: "aarch64", pid: 42,
                                    icmpPermitted: false, binarySHA256: nil)
        guard case .helloReply(let h) = try roundTrip(.helloReply(reply)) else { Issue.record("helloReply"); return }
        #expect(h == reply)

        guard case .bye(let b) = try roundTrip(.bye(AgentBye(reason: .lease))) else { Issue.record("bye"); return }
        #expect(b.reason == .lease)

        guard case .event(let e) = try roundTrip(.event(AgentEvent(kind: .sendError, target: target.id, message: nil))) else {
            Issue.record("event"); return
        }
        #expect(e.message == nil && e.target == target.id)
    }
}
