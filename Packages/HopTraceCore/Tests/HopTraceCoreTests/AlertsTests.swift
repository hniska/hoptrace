import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct AlertsTests {
    /// Round with a destination RTT (nil = lost).
    func round(_ i: Int, _ rtt: Double?) -> RoundRecord {
        makeRound(i, hops: [("9.9.9.9", rtt)], destinationAnswered: rtt != nil)
    }

    func feed(_ ev: inout AlertEvaluator, _ values: [Double?], from: Int = 0) -> [AlertEvent] {
        values.enumerated().flatMap { ev.process(round(from + $0.offset, $0.element)) }
    }

    @Test func avgLatencyTriggersAndClears() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .avgLatency, threshold: 100, rounds: 4)])
        #expect(feed(&ev, [10, 10, 10, 10]).isEmpty)
        // Window (10, 10, 10, 400) has an average of 107.5.
        let t = feed(&ev, [400], from: 4)
        #expect(t.count == 1 && t[0].state == .triggered)
        #expect(abs(t[0].value! - 107.5) < 0.01)
        // Stays active: no second event.
        #expect(feed(&ev, [400], from: 5).isEmpty)
        let c = feed(&ev, [10, 10, 10, 10], from: 6)
        #expect(c.count == 1 && c[0].state == .cleared)
        #expect(ev.active.isEmpty)
    }

    @Test func noEventBeforeWindowIsFull() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .avgLatency, threshold: 100, rounds: 4)])
        #expect(feed(&ev, [500, 500, 500]).isEmpty)
        #expect(feed(&ev, [500], from: 3).count == 1)
    }

    @Test func lossTriggersAndClears() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .loss, threshold: 20, rounds: 10)])
        #expect(feed(&ev, Array(repeating: 5, count: 10)).isEmpty)
        // 2 of 10 lost = 20 %, not above 20 %.
        #expect(feed(&ev, [nil, nil], from: 10).isEmpty)
        let t = feed(&ev, [nil], from: 12)   // 3 of 10
        #expect(t.count == 1 && t[0].state == .triggered)
        #expect(abs(t[0].value! - 30) < 0.001)
        let c = feed(&ev, Array(repeating: 5, count: 10), from: 13)
        #expect(c.count == 1 && c[0].state == .cleared)
    }

    @Test func downNeedsRoundsInARow() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .down, rounds: 3)])
        #expect(feed(&ev, [nil, nil, 5, nil, nil]).isEmpty)
        let t = feed(&ev, [nil], from: 5)
        #expect(t.count == 1 && t[0].state == .triggered && t[0].value == 3)
        #expect(feed(&ev, [nil, nil], from: 6).isEmpty)
        let c = feed(&ev, [5], from: 8)
        #expect(c.count == 1 && c[0].state == .cleared)
    }

    @Test func mosBelowThreshold() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .mos, threshold: 4.0, rounds: 5)])
        #expect(feed(&ev, Array(repeating: 10, count: 5)).isEmpty)
        let t = feed(&ev, Array(repeating: 800, count: 5), from: 5)
        #expect(t.count == 1 && t[0].state == .triggered && t[0].value! < 4.0)
        let c = feed(&ev, Array(repeating: 10, count: 5), from: 10)
        #expect(c.last?.state == .cleared)
    }

    @Test func routeChangeIsOneShot() {
        var ev = AlertEvaluator(rules: [AlertRule(kind: .routeChange)])
        let change = RouteChange(time: Date(), oldRouteID: 1, newRouteID: 2, oldHops: [], newHops: [], multipath: false)
        let e1 = ev.process(change)
        let e2 = ev.process(change)
        #expect(e1.count == 1 && e1[0].state == .triggered && e2.count == 1)
        #expect(ev.active.isEmpty)
    }

    @Test func disabledRuleAndRuleUpdate() {
        var rule = AlertRule(kind: .down, rounds: 2)
        rule.enabled = false
        var ev = AlertEvaluator(rules: [rule])
        #expect(feed(&ev, [nil, nil, nil]).isEmpty)
        rule.enabled = true
        ev.update(rules: [rule])
        #expect(feed(&ev, [nil], from: 3).count == 1)
        #expect(ev.active.count == 1)
        rule.rounds = 9   // changed rule: active state is dropped
        ev.update(rules: [rule])
        #expect(ev.active.isEmpty)
    }

    @Test func tolerantDecoding() throws {
        let r = try JSONDecoder().decode(AlertRule.self, from: Data(#"{"kind":"loss"}"#.utf8))
        #expect(r.kind == .loss && r.enabled && r.rounds == 20)
        let all = try JSONDecoder().decode([AlertRule].self, from: JSONEncoder().encode(AlertRule.defaults))
        #expect(all.map(\.kind) == AlertRule.defaults.map(\.kind) && all.map(\.enabled) == AlertRule.defaults.map(\.enabled))
    }
}
