#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

public enum ProbeProtocol: String, Codable, Sendable, CaseIterable {
    case icmp
    case udp
}

/// Per-target constants that keep all probes of a target in one network "flow"
/// (Paris-traceroute style), so load balancers keep them on one path.
public struct ProbeFlow: Hashable, Sendable {
    public var id: UUID
    public var proto: ProbeProtocol
    /// ICMP identifier. Constant per target.
    public var icmpIdentifier: UInt16
    /// Constant one's-complement sum of the ICMP message (gives a constant checksum).
    public var flowSum: UInt16
    /// UDP destination port.
    public var udpPort: UInt16

    public init(id: UUID, proto: ProbeProtocol, icmpIdentifier: UInt16, flowSum: UInt16, udpPort: UInt16) {
        self.id = id
        self.proto = proto
        self.icmpIdentifier = icmpIdentifier
        self.flowSum = flowSum
        self.udpPort = udpPort
    }
}

public struct ProbeRequest: Sendable {
    public var destination: IPAddr
    public var ttl: Int
    /// Round number of the target. Used for the ICMP sequence and the UDP length phase.
    public var round: Int
    public var sequence: UInt16
    public var flow: ProbeFlow
    public var timeout: Duration
    public var payloadLength: Int

    public init(destination: IPAddr, ttl: Int, round: Int, sequence: UInt16, flow: ProbeFlow, timeout: Duration, payloadLength: Int) {
        self.destination = destination
        self.ttl = ttl
        self.round = round
        self.sequence = sequence
        self.flow = flow
        self.timeout = timeout
        self.payloadLength = payloadLength
    }
}

public enum ProbeOutcome: Equatable, Sendable {
    case reply(from: IPAddr, rttMs: Double, kind: ICMPMessage.Kind)
    case timeout
    case notProbed
    case failed(String)
}

/// Sends one probe and waits for its result. The real implementation is
/// `ProbeDispatcher`; tests use a simulated network.
public protocol Prober: Sendable {
    func probe(_ request: ProbeRequest) async -> ProbeOutcome
    /// Frees resources of a flow (for example the UDP socket of a removed target).
    func release(flow: UUID)
    /// True when the prober sends only one probe at a time for this protocol
    /// (Linux UDP without root). Then a round must end before the next round starts.
    func sendsOneAtATime(_ proto: ProbeProtocol) -> Bool
}

public extension Prober {
    func release(flow: UUID) {}
    func sendsOneAtATime(_ proto: ProbeProtocol) -> Bool { false }
}
