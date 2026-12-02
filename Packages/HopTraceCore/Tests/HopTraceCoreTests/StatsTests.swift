import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct StatsTests {
    @Test func wilsonInterval() {
        let w = StatMath.wilson(lost: 0, of: 100)
        #expect(w.lower == 0)
        #expect(abs(w.upper - 0.037) < 0.001)
        let w2 = StatMath.wilson(lost: 10, of: 100)
        #expect(abs(w2.lower - 0.0552) < 0.001)
        #expect(abs(w2.upper - 0.1744) < 0.001)
    }

    @Test func percentile() {
        let s = (1...100).map(Double.init)
        #expect(StatMath.percentile(s, 0.5) == 50.5)
        #expect(abs(StatMath.percentile(s, 0.95)! - 95.05) < 1e-9)
        #expect(StatMath.percentile([], 0.5) == nil)
    }

    @Test func mosMatchesDesignExample() {
        // Reference values: 11.7 ms p50, 1.0 ms jitter, 1.2 % loss → MOS ≈ 4.3.
        let m = StatMath.mos(rttP50: 11.7, jitter: 1.0, loss: 0.012)
        #expect(abs(m - 4.29) < 0.01)
        #expect(StatMath.mos(rttP50: 10, jitter: 0, loss: 0) > 4.3)
        #expect(StatMath.mos(rttP50: 600, jitter: 50, loss: 0.3) < 2)
    }

    @Test func hopTableBasics() {
        let rounds = (0..<10).map { i in
            makeRound(i, hops: [("192.168.1.1", 1 + Double(i % 2)), ("10.0.0.1", i == 3 ? nil : 5), ("9.9.9.9", 10)])
        }
        let w = Stats.compute(rounds)
        #expect(w.sections.count == 1)
        let rows = w.sections[0].rows
        #expect(rows.count == 3)
        #expect(rows[0].stats.avg == 1.5)
        #expect(rows[0].stats.min == 1)
        #expect(rows[0].stats.max == 2)
        #expect(rows[0].stats.jitter == 1.0)          // |1-2| every round
        #expect(rows[1].stats.lost == 1)
        #expect(rows[1].stats.lossPct == 10)
        #expect(rows[2].isDestination)
        #expect(rows[2].primary == ip("9.9.9.9"))
        #expect(w.destination.stats.lossPct == 0)
        #expect(w.destination.mos != nil)
    }

    @Test func jitterOnlyFromConsecutiveRounds() {
        // Rounds 0, 2, 4 answered (not consecutive) → no jitter.
        let rounds = [0, 2, 4].map { i in makeRound(i, hops: [("9.9.9.9", Double(i))]) }
        let w = Stats.compute(rounds)
        #expect(w.destination.stats.jitter == nil)
        // Not-probed rounds are not loss.
        let r2 = (0..<4).map { i in makeRound(i, hops: [i % 2 == 0 ? ("-", nil) : ("1.1.1.1", 1.0), ("9.9.9.9", 3)]) }
        let row = Stats.compute(r2).sections[0].rows[0]
        #expect(row.stats.notProbed == 2)
        #expect(row.stats.lost == 0)
        #expect(row.stats.sent == 2)
    }

    @Test func jitterChainBreaksAtLoss() {
        // samples 10, 12, (lost), 40, 41, 39 → pairs |12-10|, |41-40|, |39-41| → 5 / 3.
        // The jump 12 → 40 crosses a loss, so it is not jitter.
        let rtts: [Double?] = [10, 12, nil, 40, 41, 39]
        let rounds = rtts.enumerated().map { i, v in makeRound(i, hops: [("9.9.9.9", v)]) }
        let j = Stats.compute(rounds).sections[0].rows[0].stats.jitter
        #expect(j != nil && abs(j! - 5.0 / 3.0) < 1e-9)
    }

    @Test func jitterChainBreaksAtResponderChange() {
        // Two load-balanced routers at the same TTL: 5 ms and 50 ms. The difference
        // between the routers is not jitter.
        let rounds = (0..<6).map { i in
            makeRound(i, hops: [(i < 3 ? "10.0.0.1" : "10.0.0.2", i < 3 ? 5 + Double(i) : 50), ("9.9.9.9", 60)])
        }
        let j = Stats.compute(rounds).sections[0].rows[0].stats.jitter
        #expect(j == 0.5)   // pairs: |6-5|, |7-6|, |50-50|, |50-50| → 2 / 4
    }

    @Test func silentHopIsNoDataNotLoss() {
        // Hop 2 never answers (a router that drops traceroute probes). Hop 3 loses some.
        let rounds = (0..<10).map { i in
            makeRound(i, hops: [("192.168.1.1", 1), (nil, nil), ("10.0.0.3", i == 4 ? nil : 6), ("9.9.9.9", 10)])
        }
        let rows = Stats.compute(rounds).sections[0].rows
        #expect(rows[1].stats.sent == 10)
        #expect(rows[1].stats.received == 0)
        #expect(rows[1].isSilent)              // no data, not 100 % loss
        #expect(!rows[0].isSilent)
        #expect(!rows[2].isSilent)             // real loss among answers
        #expect(rows[2].stats.lost == 1)

        // A destination that does not answer is real loss (the target is down), not "no data".
        let down = (0..<5).map { i in
            makeRound(i, hops: [("192.168.1.1", 1), ("9.9.9.9", nil)], destinationAnswered: false)
        }
        let dest = Stats.compute(down).sections[0].rows.last!
        #expect(dest.isDestination)
        #expect(dest.stats.received == 0)
        #expect(!dest.isSilent)

        // A hop without probes is not silent: there is nothing to show.
        let skipped = (0..<4).map { i in makeRound(i, hops: [("-", nil), ("9.9.9.9", 3)]) }
        #expect(!Stats.compute(skipped).sections[0].rows[0].isSilent)
    }

    @Test func routesAreNotMixed() {
        let a = (0..<5).map { makeRound($0, route: 1, hops: [("10.0.0.1", 1), ("9.9.9.9", 5)]) }
        let b = (5..<10).map { makeRound($0, route: 2, hops: [("10.0.0.2", 2), ("9.9.9.9", 6)]) }
        let w = Stats.compute(a + b)
        #expect(w.sections.count == 2)
        #expect(w.sections[0].routeID == 2)    // newest first
        #expect(w.sections[0].rows[0].primary == ip("10.0.0.2"))
        #expect(w.sections[1].rows[0].primary == ip("10.0.0.1"))
        #expect(w.destination.stats.sent == 10)
    }

    @Test func rateLimitedHopGivesHintNotAttribution() {
        // Hop 2 drops 50 % (ICMP rate limiting), destination is clean.
        let rounds = (0..<200).map { i in
            makeRound(i, hops: [("192.168.1.1", 1), ("80.0.0.1", i % 2 == 0 ? nil : 5), ("80.0.1.1", 7), ("9.9.9.9", 10)])
        }
        let s = Stats.compute(rounds).sections[0]
        #expect(s.attribution.isEmpty)
        #expect(s.hints.map(\.ttl) == [2])
    }

    @Test func lossThatContinuesIsAttributedToFirstHop() {
        // Loss starts at hop 3 and continues to the destination.
        let rounds = (0..<300).map { i in
            let drop = i % 10 == 0
            return makeRound(i, hops: [("192.168.1.1", 1), ("80.0.0.1", 5), ("80.0.1.1", drop ? nil : 7),
                                       ("81.0.0.1", drop ? nil : 8), ("9.9.9.9", drop ? nil : 10)],
                             destinationAnswered: true)
        }
        // The destination "lost" rounds: destination result must be lost.
        let fixed = rounds.map { r -> RoundRecord in
            var r = r
            r.destination = r.hops.last!
            return r
        }
        let s = Stats.compute(fixed).sections[0]
        let loss = s.attribution.first { $0.kind == .loss }
        #expect(loss?.ttl == 3)
        #expect(loss?.location == .isp)
        #expect(loss?.confidence == .high)
    }

    @Test func latencyAttribution() {
        let rounds = (0..<100).map { i in
            makeRound(i, hops: [("192.168.1.1", 1), ("80.0.0.1", 5), ("80.0.1.1", 150), ("81.0.0.1", 155), ("9.9.9.9", 160)])
        }
        let s = Stats.compute(rounds).sections[0]
        let lat = s.attribution.first { $0.kind == .latency }
        #expect(lat?.ttl == 3)
    }

    @Test func timelineBuckets() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let rounds = (0..<8).map { i in makeRound(i, hops: [("9.9.9.9", i == 1 ? nil : Double(i))], start: base) }
        let fixed = rounds.map { r -> RoundRecord in var r = r; r.destination = r.hops[0]; return r }
        let b = Stats.timeline(fixed, from: base, to: base.addingTimeInterval(20), buckets: 4) { $0.destination }
        #expect(b.count == 4)
        #expect(b[0].sent == 2 && b[0].lost == 1 && b[0].avg == 0)
        #expect(b[1].min == 2 && b[1].max == 3)
    }

    /// Reported bug: in Live the graph changed shape at each refresh, and its y scale jumped,
    /// because the bucket edges moved with the window. A bucket that is complete in two
    /// windows must have the same values in both.
    @Test func liveBucketsDoNotChangeWhenTheWindowMoves() {
        let base = Date(timeIntervalSince1970: 1_700_000_000.3)
        let rounds = (0..<400).map { i -> RoundRecord in
            var r = makeRound(i, hops: [("9.9.9.9", Double(10 + (i * 7) % 23))], start: base)
            r.time = base.addingTimeInterval(Double(i) * 2.5 + Double(i % 3) * 0.05)
            r.destination = r.hops[0]
            return r
        }
        let range = 600.0, n = 240
        let end1 = base.addingTimeInterval(900)
        let end2 = end1.addingTimeInterval(0.9)   // the next refresh
        let a = Self.liveTimeline(rounds, from: end1.addingTimeInterval(-range), to: end1, buckets: n)
        let b = Self.liveTimeline(rounds, from: end2.addingTimeInterval(-range), to: end2, buckets: n)
        // Full buckets in both windows (the edge buckets are cut to the window).
        let width = range / Double(n)
        let inBoth = a.filter {
            $0.start >= end2.addingTimeInterval(-range) && $0.end <= end1 && $0.end.timeIntervalSince($0.start) > width - 1e-6
        }
        #expect(inBoth.count > n - 3)
        #expect(inBoth.allSatisfy { b.contains($0) })
    }

    static func liveTimeline(_ rounds: [RoundRecord], from: Date, to: Date, buckets: Int) -> [Stats.Bucket] {
        Stats.timeline(rounds, from: from, to: to, buckets: buckets, aligned: true) { $0.destination }
    }

    @Test func status() {
        let now = Date(timeIntervalSince1970: 1_000_000 + 100)
        let ok = (0..<20).map { makeRound($0, hops: [("9.9.9.9", 10)]) }
        #expect(Stats.status(ok, now: now) == .ok)
        var down = ok
        for i in 15..<20 { down[i].destination = .lost }
        #expect(Stats.status(down, now: now) == .down)
        let slow = (0..<20).map { makeRound($0, hops: [("9.9.9.9", 150)]) }
        if case .warning = Stats.status(slow, now: now) {} else { Issue.record("expected warning") }
        #expect(Stats.status([RoundRecord](), now: now) == .unknown)
    }

    @Test func historyKeepsTimeOrderAndTrims() {
        var h = RoundHistory(retention: 60)
        let base = Date(timeIntervalSince1970: 1_000_000)
        let rounds = (0..<100).map { makeRound($0, hops: [("9.9.9.9", 1)], start: base) }
        // Insert slightly out of order.
        for i in stride(from: 0, to: 100, by: 2) {
            h.append(rounds[i + 1])
            h.append(rounds[i])
        }
        #expect(zip(h.rounds, h.rounds.dropFirst()).allSatisfy { $0.time <= $1.time })
        let newest = rounds.last!.time
        #expect(h.rounds.first!.time >= newest.addingTimeInterval(-60 - 61))
        let w = h.window(from: newest.addingTimeInterval(-10), to: newest.addingTimeInterval(1))
        #expect(w.count == 5)
    }
}
