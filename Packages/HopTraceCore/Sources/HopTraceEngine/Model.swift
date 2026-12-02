#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// User configuration of one monitored target. Stored as JSON.
public struct TargetConfig: Codable, Hashable, Identifiable, Sendable {
    public enum AddressFamily: String, Codable, Sendable, CaseIterable {
        case auto, v4, v6
    }

    public var id: UUID
    public var host: String
    public var label: String
    public var interval: Double          // seconds
    public var proto: ProbeProtocol
    public var udpPort: UInt16
    public var family: AddressFamily
    public var payloadLength: Int
    public var paused: Bool
    public var icmpIdentifier: UInt16
    public var flowSum: UInt16
    /// Hops (responder addresses) that have their own timeline graph.
    public var timelineHops: [String]
    /// Opt-out of the global alert rules for this target.
    public var alertsMuted = false
    /// The place the measurement comes from. nil = this Mac.
    public var sourceID: UUID?
    /// Links the same target on different sources. nil = no group.
    public var groupID: UUID?

    public init(id: UUID = UUID(), host: String, label: String = "", interval: Double = 2.5,
                proto: ProbeProtocol = .icmp, udpPort: UInt16 = 33434, family: AddressFamily = .auto,
                payloadLength: Int = 32, paused: Bool = false,
                icmpIdentifier: UInt16 = UInt16.random(in: 1...UInt16.max),
                flowSum: UInt16 = UInt16.random(in: 1...0xfffe), timelineHops: [String] = [],
                sourceID: UUID? = nil, groupID: UUID? = nil) {
        self.id = id
        self.host = host
        self.label = label
        self.interval = interval
        self.proto = proto
        self.udpPort = udpPort
        self.family = family
        self.payloadLength = payloadLength
        self.paused = paused
        self.icmpIdentifier = icmpIdentifier
        self.flowSum = flowSum
        self.timelineHops = timelineHops
        self.sourceID = sourceID
        self.groupID = groupID
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, label, interval, proto, udpPort, family, payloadLength, paused, icmpIdentifier, flowSum, timelineHops, alertsMuted, sourceID, groupID
    }

    /// Decodes configurations of older app versions too: missing keys get default values.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TargetConfig(host: "")
        id = try c.decode(UUID.self, forKey: .id)
        host = try c.decode(String.self, forKey: .host)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? d.label
        interval = try c.decodeIfPresent(Double.self, forKey: .interval) ?? d.interval
        proto = try c.decodeIfPresent(ProbeProtocol.self, forKey: .proto) ?? d.proto
        udpPort = try c.decodeIfPresent(UInt16.self, forKey: .udpPort) ?? d.udpPort
        family = try c.decodeIfPresent(AddressFamily.self, forKey: .family) ?? d.family
        payloadLength = try c.decodeIfPresent(Int.self, forKey: .payloadLength) ?? d.payloadLength
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? d.paused
        icmpIdentifier = try c.decodeIfPresent(UInt16.self, forKey: .icmpIdentifier) ?? d.icmpIdentifier
        flowSum = try c.decodeIfPresent(UInt16.self, forKey: .flowSum) ?? d.flowSum
        timelineHops = try c.decodeIfPresent([String].self, forKey: .timelineHops) ?? []
        alertsMuted = try c.decodeIfPresent(Bool.self, forKey: .alertsMuted) ?? false
        sourceID = try c.decodeIfPresent(UUID.self, forKey: .sourceID)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
    }

    /// The group of this target: the group id, or the own id when there is none.
    public var group: UUID { groupID ?? id }

    public var displayName: String { label.isEmpty ? host : label }

    public var flow: ProbeFlow {
        ProbeFlow(id: id, proto: proto, icmpIdentifier: icmpIdentifier, flowSum: flowSum, udpPort: udpPort)
    }
}

/// Engine settings shared by all targets.
public struct EngineSettings: Codable, Sendable, Equatable {
    public var timeout: Double = 3.0               // seconds
    public var maxHops: Int = 30
    /// Spread the probes of one round over this time (ms) instead of sending a burst.
    public var pacingMs: Double = 60
    /// Probes per second that one intermediate router may get from us (all targets together).
    /// 0 = no limit. Many routers answer only ~1 ICMP error per second.
    public var sharedHopBudget: Double = 1.0
    public var sharedHopBurst: Double = 6
    /// Rounds that must show a new path before it counts as a route change.
    public var routeConfirmRounds: Int = 3
    /// After this many rounds without a destination reply the destination counts as silent.
    public var silentAfterRounds: Int = 10
    /// A silent destination is searched for again after this time (seconds).
    public var rediscoverySeconds: Double = 60

    public init() {}
}

public enum HopStatus: UInt8, Sendable, Hashable {
    case answered
    case lost
    case notProbed
    case failed
}

public struct HopResult: Sendable, Hashable {
    public var status: HopStatus
    public var responder: IPAddr?
    /// Round-trip time in ms when answered.
    public var rtt: Float?
    public var unreachable: Bool

    public init(status: HopStatus, responder: IPAddr? = nil, rtt: Float? = nil, unreachable: Bool = false) {
        self.status = status
        self.responder = responder
        self.rtt = rtt
        self.unreachable = unreachable
    }

    public static let lost = HopResult(status: .lost)
    public static let notProbed = HopResult(status: .notProbed)
}

/// One probe round: one probe per TTL to one target.
public struct RoundRecord: Sendable {
    public var index: Int
    public var time: Date
    /// Index = TTL - 1. Ends at the destination when it answered.
    public var hops: [HopResult]
    /// Destination result. `.lost` when the destination did not answer.
    public var destination: HopResult
    /// TTL at which the destination answered.
    public var destinationTTL: Int?
    public var routeID: Int
    public var target: IPAddr

    public init(index: Int, time: Date, hops: [HopResult], destination: HopResult, destinationTTL: Int?, routeID: Int, target: IPAddr) {
        self.index = index
        self.time = time
        self.hops = hops
        self.destination = destination
        self.destinationTTL = destinationTTL
        self.routeID = routeID
        self.target = target
    }
}

public struct RouteChange: Sendable, Identifiable {
    public var id: Int { newRouteID }
    public var time: Date
    public var oldRouteID: Int
    public var newRouteID: Int
    public var oldHops: [IPAddr?]
    public var newHops: [IPAddr?]
    public var multipath: Bool

    public init(time: Date, oldRouteID: Int, newRouteID: Int, oldHops: [IPAddr?], newHops: [IPAddr?], multipath: Bool) {
        self.time = time
        self.oldRouteID = oldRouteID
        self.newRouteID = newRouteID
        self.oldHops = oldHops
        self.newHops = newHops
        self.multipath = multipath
    }
}

public enum SessionEvent: Sendable {
    case resolved(IPAddr)
    case resolveFailed(String)
    case round(RoundRecord)
    case routeChange(RouteChange)
    /// Sending probes failed (for example "No route to host"). Nil when sending works again.
    case sendError(String?)
}
