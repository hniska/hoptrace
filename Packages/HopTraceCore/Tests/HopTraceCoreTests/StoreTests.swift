#if canImport(SQLite3)
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct RoundCodecTests {
    @Test func roundTrip() throws {
        var r = makeRound(7, route: 3, hops: [("192.168.1.1", 1.25), (nil, nil), ("-", nil), ("2001:db8::1", 20.5), ("9.9.9.9", 30)])
        r.hops[3].unreachable = true
        let t = Date(timeIntervalSince1970: 1_700_000_000.25)
        let back = try RoundCodec.decode(RoundCodec.encode(r), time: t)
        #expect(back.index == 7)
        #expect(back.routeID == 3)
        #expect(back.time == t)
        #expect(back.hops == r.hops)
        #expect(back.destination == r.destination)
        #expect(back.destinationTTL == 5)
        #expect(back.target == ip("9.9.9.9"))
    }

    @Test func lostDestinationHasNoTTL() throws {
        let r = makeRound(0, hops: [("10.0.0.1", 1), (nil, nil)], destinationAnswered: false)
        let back = try RoundCodec.decode(RoundCodec.encode(r), time: r.time)
        #expect(back.destinationTTL == nil)
        #expect(back.destination.status == .lost)
    }

    @Test func truncatedDataThrows() {
        let data = RoundCodec.encode(makeRound(0, hops: [("10.0.0.1", 1)]))
        #expect(throws: (any Error).self) { try RoundCodec.decode(data.prefix(data.count - 2), time: Date()) }
    }

    @Test func hopsRoundTrip() throws {
        let hops: [IPAddr?] = [ip("10.0.0.1"), nil, ip("::1")]
        #expect(try RoundCodec.decodeHops(RoundCodec.encodeHops(hops)) == hops)
    }
}

@Suite struct HistoryStoreTests {
    let a = UUID(), b = UUID()

    @Test func storesAndReadsWindows() throws {
        let store = try HistoryStore(url: nil, flushInterval: 0)
        for i in 0..<10 { store.append(makeRound(i, hops: [("10.0.0.1", 1), ("9.9.9.9", 5)]), target: a) }
        store.append(makeRound(0, target: "8.8.8.8", hops: [("8.8.8.8", 3)]), target: b)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        // Rounds are 2.5 s apart: [t0+5, t0+15) holds rounds 2, 3, 4, 5.
        let w = store.rounds(target: a, from: t0.addingTimeInterval(5), to: t0.addingTimeInterval(15))
        #expect(w.map(\.index) == [2, 3, 4, 5])
        #expect(store.rounds(target: b, from: .distantPast, to: .distantFuture).count == 1)
        #expect(store.oldest(target: a) == t0)
        #expect(store.roundCount() == 11)
    }

    @Test func persistsAcrossReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hoptrace-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite")
        do {
            let store = try HistoryStore(url: url)
            store.append(makeRound(0, route: 4, hops: [("9.9.9.9", 5)]), target: a)
            store.append(RouteChange(time: Date(timeIntervalSince1970: 1_000_000), oldRouteID: 3, newRouteID: 4,
                                     oldHops: [ip("10.0.0.1")], newHops: [nil], multipath: true), target: a)
            store.close()   // writes the buffer
        }
        let store = try HistoryStore(url: url)
        #expect(store.rounds(target: a, from: .distantPast, to: .distantFuture).first?.routeID == 4)
        let changes = store.routeChanges(target: a, from: .distantPast, to: .distantFuture)
        #expect(changes.count == 1)
        #expect(changes.first?.multipath == true)
        #expect(changes.first?.newHops == [nil])
        #expect(store.maxRouteID(target: a) == 4)
        #expect(store.fileSize() > 0)
    }

    @Test func pruneAndDelete() throws {
        let store = try HistoryStore(url: nil, flushInterval: 0)
        for i in 0..<10 { store.append(makeRound(i, hops: [("9.9.9.9", 5)]), target: a) }
        store.append(makeRound(0, hops: [("9.9.9.9", 5)]), target: b)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        store.prune(before: t0.addingTimeInterval(10))   // drops rounds 0...3 of a, and b
        #expect(store.rounds(target: a, from: .distantPast, to: .distantFuture).map(\.index) == Array(4..<10))
        #expect(store.roundCount(target: b) == 0)
        store.append(makeRound(20, hops: [("9.9.9.9", 5)]), target: b)
        store.deleteTargets(except: [b])
        #expect(store.roundCount(target: a) == 0)
        #expect(store.roundCount(target: b) == 1)
        store.delete(target: b)
        #expect(store.roundCount() == 0)
    }
}

@Suite struct HopSelectorTests {
    @Test func followsTheResponderOverRoutesAndCountsLoss() {
        let rounds = [
            makeRound(0, route: 1, hops: [("10.0.0.1", 1), ("80.0.0.1", 10), ("9.9.9.9", 20)]),
            makeRound(1, route: 1, hops: [("10.0.0.1", 1), (nil, nil), ("9.9.9.9", 20)]),
            // Route 2: one more hop before 80.0.0.1.
            makeRound(2, route: 2, hops: [("10.0.0.1", 1), ("80.0.0.7", 5), ("80.0.0.1", 12), ("9.9.9.9", 22)]),
            // Route 3 does not pass 80.0.0.1.
            makeRound(3, route: 3, hops: [("10.0.0.1", 1), ("81.0.0.1", 9), ("9.9.9.9", 20)]),
        ]
        let select = Stats.hopSelector(responder: ip("80.0.0.1"), rounds: rounds)
        #expect(select(rounds[0])?.rtt == 10)
        #expect(select(rounds[1])?.status == .lost)
        #expect(select(rounds[2])?.rtt == 12)
        #expect(select(rounds[3]) == nil)
        let t0 = rounds[0].time
        let buckets = Stats.timeline(rounds, from: t0, to: t0.addingTimeInterval(10), buckets: 1, select: select)
        #expect(buckets[0].sent == 3)
        #expect(buckets[0].lost == 1)
    }

    @Test func oldConfigurationsDecode() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","host":"1.1.1.1","label":"x","interval":1,"proto":"udp","udpPort":33434,"family":"auto","payloadLength":32,"paused":false,"icmpIdentifier":5,"flowSum":7}"#
        let c = try JSONDecoder().decode(TargetConfig.self, from: Data(json.utf8))
        #expect(c.proto == .udp)
        #expect(c.timelineHops.isEmpty)
        var c2 = c
        c2.timelineHops = ["10.0.0.1"]
        let back = try JSONDecoder().decode(TargetConfig.self, from: JSONEncoder().encode(c2))
        #expect(back.timelineHops == ["10.0.0.1"])
        #expect(back.icmpIdentifier == 5)
    }
}
#endif
