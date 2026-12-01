import Foundation

/// Condition types of an alert rule.
public enum AlertKind: String, Codable, Sendable, CaseIterable {
    /// Average destination latency over the last N rounds is above the threshold (ms).
    case avgLatency
    /// Destination packet loss over the last N rounds is above the threshold (%).
    case loss
    /// Estimated MOS over the last N rounds is below the threshold.
    case mos
    /// The route changed. One-shot event, has no clear.
    case routeChange
    /// The destination did not answer for N rounds in a row.
    case down
}

/// One alert rule. Rules are global; a target can opt out.
public struct AlertRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var kind: AlertKind
    public var enabled: Bool
    /// ms for `avgLatency`, % for `loss`, MOS for `mos`. Not used by `routeChange` and `down`.
    public var threshold: Double
    /// Rounds in the window (`down`: rounds in a row). Not used by `routeChange`.
    public var rounds: Int

    public init(id: UUID = UUID(), kind: AlertKind, enabled: Bool = true, threshold: Double = 0, rounds: Int = 20) {
        self.id = id
        self.kind = kind
        self.enabled = enabled
        self.threshold = threshold
        self.rounds = max(1, rounds)
    }

    private enum CodingKeys: String, CodingKey { case id, kind, enabled, threshold, rounds }

    /// Tolerant decoding: missing keys get default values.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decode(AlertKind.self, forKey: .kind)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? 0
        rounds = max(1, try c.decodeIfPresent(Int.self, forKey: .rounds) ?? 20)
    }

    /// Default rule set. Route change and MOS are off.
    public static var defaults: [AlertRule] {
        [AlertRule(kind: .loss, threshold: 10, rounds: 20),
         AlertRule(kind: .avgLatency, threshold: 150, rounds: 20),
         AlertRule(kind: .down, rounds: 5),
         AlertRule(kind: .mos, enabled: false, threshold: 3.6, rounds: 20),
         AlertRule(kind: .routeChange, enabled: false)]
    }

    /// Short description of the condition, for lists and notifications.
    public var title: String {
        switch kind {
        case .avgLatency: return "Average latency above \(Self.num(threshold)) ms over \(rounds) rounds"
        case .loss: return "Packet loss above \(Self.num(threshold)) % over \(rounds) rounds"
        case .mos: return "MOS below \(Self.num(threshold)) over \(rounds) rounds"
        case .routeChange: return "Route change"
        case .down: return "Destination down for \(rounds) rounds"
        }
    }

    static func num(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }
}

public enum AlertState: String, Codable, Sendable { case triggered, cleared }

/// A state change of one rule.
public struct AlertEvent: Sendable, Identifiable, Equatable {
    public var id = UUID()
    public var ruleID: UUID
    public var kind: AlertKind
    public var state: AlertState
    public var time: Date
    /// Measured value (ms, %, MOS, or rounds in a row). Nil for a route change.
    public var value: Double?
    public var detail: String

    /// Value with its unit, for display.
    public var valueText: String {
        guard let v = value else { return detail }
        switch kind {
        case .avgLatency: return String(format: "%.1f ms", v)
        case .loss: return String(format: "%.1f %%", v)
        case .mos: return String(format: "%.2f", v)
        case .down: return "\(Int(v)) rounds"
        case .routeChange: return detail
        }
    }
}

/// Evaluates alert rules for one target. Pure: feed it rounds and route changes, and it
/// returns the state changes. A rule fires once when its condition starts and clears
/// when the condition ends. A rule that is not met in a full window stays clear.
public struct AlertEvaluator: Sendable {
    public private(set) var rules: [AlertRule]
    /// Rules that are active now.
    public private(set) var active: Set<UUID> = []
    private var window: [RoundRecord] = []
    private var downRun = 0

    public init(rules: [AlertRule] = []) {
        self.rules = rules
    }

    /// Replaces the rules. State of unchanged rules stays. Active state of changed or
    /// removed rules is dropped without a `.cleared` event.
    public mutating func update(rules new: [AlertRule]) {
        let old = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        active = active.filter { id in
            guard let n = new.first(where: { $0.id == id }), n.enabled else { return false }
            return old[id] == n
        }
        rules = new
    }

    /// Forgets all state (rounds and active rules).
    public mutating func reset() {
        window.removeAll()
        downRun = 0
        active.removeAll()
    }

    /// Handles a new round. Returns the new events.
    public mutating func process(_ round: RoundRecord) -> [AlertEvent] {
        guard round.destination.status == .answered || round.destination.status == .lost else { return [] }
        window.append(round)
        let keep = max(1, rules.filter { $0.enabled && $0.kind != .routeChange && $0.kind != .down }.map(\.rounds).max() ?? 1)
        if window.count > keep { window.removeFirst(window.count - keep) }
        downRun = round.destination.status == .lost ? downRun + 1 : 0

        var events: [AlertEvent] = []
        for rule in rules where rule.enabled && rule.kind != .routeChange {
            guard let (met, value) = evaluate(rule) else { continue }
            let wasActive = active.contains(rule.id)
            if met && !wasActive {
                active.insert(rule.id)
                events.append(event(rule, .triggered, value, round.time))
            } else if !met && wasActive {
                active.remove(rule.id)
                events.append(event(rule, .cleared, value, round.time))
            }
        }
        return events
    }

    /// Handles a route change: one `.triggered` event for each enabled route-change rule.
    public mutating func process(_ change: RouteChange) -> [AlertEvent] {
        rules.filter { $0.enabled && $0.kind == .routeChange }.map {
            var e = event($0, .triggered, nil, change.time)
            e.detail = "Route \(change.oldRouteID) to \(change.newRouteID)"
            return e
        }
    }

    /// (condition met, value), or nil when there is not enough data.
    private func evaluate(_ rule: AlertRule) -> (Bool, Double)? {
        if rule.kind == .down { return (downRun >= rule.rounds, Double(downRun)) }
        guard window.count >= rule.rounds else { return nil }
        let w = window.suffix(rule.rounds)
        switch rule.kind {
        case .avgLatency:
            let rtts = w.compactMap { $0.destination.rtt.map(Double.init) }
            guard !rtts.isEmpty else { return nil }
            let avg = rtts.reduce(0, +) / Double(rtts.count)
            return (avg > rule.threshold, avg)
        case .loss:
            let lost = Double(w.filter { $0.destination.status == .lost }.count)
            let pct = lost / Double(w.count) * 100
            return (pct > rule.threshold, pct)
        case .mos:
            guard let m = Stats.compute(w).destination.mos else { return nil }
            return (m < rule.threshold, m)
        default:
            return nil
        }
    }

    private func event(_ rule: AlertRule, _ state: AlertState, _ value: Double?, _ time: Date) -> AlertEvent {
        AlertEvent(ruleID: rule.id, kind: rule.kind, state: state, time: time, value: value, detail: rule.title)
    }
}
