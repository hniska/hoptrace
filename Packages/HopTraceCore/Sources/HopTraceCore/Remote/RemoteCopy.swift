import Foundation

/// Copies of a local target on remote sources. A copy is a target of the source with the
/// group of the local target, so the compare view shows them together.
public enum RemoteCopy {
    /// A new copy of the local target for the source.
    public static func config(of local: TargetConfig, source: UUID, proto: ProbeProtocol) -> TargetConfig {
        var c = TargetConfig(host: local.host, label: local.label, interval: local.interval, proto: proto,
                             udpPort: local.udpPort, family: local.family, payloadLength: local.payloadLength,
                             sourceID: source, groupID: local.group)
        c.alertsMuted = local.alertsMuted
        return c
    }

    /// The protocol for a new copy on the source: the protocol that most of its targets use.
    /// For example, a host where ICMP is not permitted runs its targets with UDP.
    /// When the source has no targets, or when there is a tie, the result is `fallback`.
    public static func proto(on source: UUID, targets: [TargetConfig], fallback: ProbeProtocol) -> ProbeProtocol {
        let own = targets.filter { $0.sourceID == source }
        let udp = own.filter { $0.proto == .udp }.count
        let icmp = own.count - udp
        if udp > icmp { return .udp }
        if icmp > udp { return .icmp }
        return fallback
    }

    #if os(macOS)
    /// The active sources where the local target does not run: they have no copy, or the copy
    /// is paused. A remote target has no copies. (`TraceSource` is macOS only.)
    public static func sourcesWithoutCopy(of local: TargetConfig, sources: [TraceSource],
                                          targets: [TargetConfig]) -> [TraceSource] {
        guard local.sourceID == nil else { return [] }
        let running = Set(targets.filter { $0.group == local.group && !$0.paused }.compactMap(\.sourceID))
        return sources.filter { $0.active && !running.contains($0.id) }
    }
    #endif
}
