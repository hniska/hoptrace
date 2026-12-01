import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct SummaryTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func change(at s: Double) -> RouteChange {
        RouteChange(time: start.addingTimeInterval(s), oldRouteID: 1, newRouteID: 2, oldHops: [], newHops: [], multipath: false)
    }

    @Test func emptyWindow() {
        let s = TargetSummary.compute(rounds: [RoundRecord](), routeChanges: [], from: start, to: start.addingTimeInterval(60))
        #expect(s == .empty)
        #expect(s.avg == nil && s.mos == nil && s.hopCount == 0 && s.lossPct == 0)
    }

    @Test func latencyAndLoss() {
        // RTTs 10, 20, lost, 30 on a 2-hop path.
        let rtts: [Double?] = [10, 20, nil, 30]
        let rounds = rtts.enumerated().map { i, v in
            makeRound(i, hops: [("10.0.0.1", 1), ("9.9.9.9", v)], destinationAnswered: v != nil)
        }
        let s = TargetSummary.compute(rounds: rounds, routeChanges: [], from: start, to: start.addingTimeInterval(100))
        #expect(s.sent == 4 && s.received == 3)
        #expect(s.lossPct == 25)
        #expect(s.avg == 20 && s.min == 10 && s.max == 30)
        #expect(s.currentRTT == 30 && !s.currentLost)
        #expect(s.hopCount == 2)
        // Only the pair 10 → 20 is consecutive: jitter 10. The lost round breaks the chain.
        #expect(s.jitter == 10)
        let m = try! #require(s.mos)
        #expect(m > 1 && m < 4.5)
        #expect(m < StatMath.mos(rttP50: 20, jitter: 10, loss: 0))
    }

    @Test func windowFiltersRounds() {
        let rounds = (0..<10).map { i in makeRound(i, hops: [("9.9.9.9", Double(i))]) }
        // Rounds are 2.5 s apart: [5, 15) holds indexes 2...5.
        let s = TargetSummary.compute(rounds: rounds, routeChanges: [], from: start.addingTimeInterval(5), to: start.addingTimeInterval(15))
        #expect(s.sent == 4)
        #expect(s.min == 2 && s.max == 5)
    }

    @Test func lostNewestRound() {
        let rounds = [makeRound(0, hops: [("9.9.9.9", 5)]),
                      makeRound(1, hops: [("10.0.0.1", 1), ("9.9.9.9", nil), ("-", nil)], destinationAnswered: false)]
        let s = TargetSummary.compute(rounds: rounds, routeChanges: [], from: start, to: start.addingTimeInterval(100))
        #expect(s.currentLost && s.currentRTT == nil)
        #expect(s.hopCount == 2)
        #expect(s.lossPct == 50)
    }

    @Test func routeChangesCounting() {
        let changes = [change(at: -100), change(at: 10), change(at: 30), change(at: 90)]
        let rounds = [makeRound(0, hops: [("9.9.9.9", 5)])]
        let s = TargetSummary.compute(rounds: rounds, routeChanges: changes, from: start, to: start.addingTimeInterval(60))
        #expect(s.routeChanges == 2)
        #expect(s.lastRouteChange == start.addingTimeInterval(90))
        let none = TargetSummary.compute(rounds: [RoundRecord](), routeChanges: [change(at: 5)], from: start, to: start.addingTimeInterval(60))
        #expect(none.routeChanges == 1 && none.sent == 0)
    }
}
