#if os(macOS)
import Foundation
import Testing
@testable import HopTraceCore

/// Copies of a local target on remote sources (hosts that run targets over SSH).
@Suite struct RemoteCopyTests {
    let hostA = TraceSource(name: "a", host: "user@a", active: true)
    let hostB = TraceSource(name: "b", host: "user@b", active: true)
    let stopped = TraceSource(name: "c", host: "user@c", active: false)

    @Test func theCopyKeepsTheProbeSettingsAndLinksToTheGroup() {
        var local = TargetConfig(host: "example.com", label: "Example", interval: 5, proto: .icmp, udpPort: 40000,
                                 family: .v6, payloadLength: 64)
        local.alertsMuted = true
        local.timelineHops = ["10.0.0.1"]
        let c = RemoteCopy.config(of: local, source: hostA.id, proto: .udp)
        #expect(c.id != local.id)
        #expect(c.host == "example.com")
        #expect(c.label == "Example")
        #expect(c.interval == 5)
        #expect(c.proto == .udp)
        #expect(c.udpPort == 40000)
        #expect(c.family == .v6)
        #expect(c.payloadLength == 64)
        #expect(c.alertsMuted)
        #expect(c.sourceID == hostA.id)
        #expect(c.group == local.group)
        // Hops of this Mac are not hops of the remote host.
        #expect(c.timelineHops.isEmpty)
    }

    /// A host where ICMP is not permitted runs its targets with UDP. A new copy uses UDP too.
    @Test func theProtocolOfTheHostIsTheProtocolOfItsCopies() {
        let existing = [TargetConfig(host: "x", proto: .udp, sourceID: hostA.id),
                        TargetConfig(host: "y", proto: .icmp, sourceID: hostB.id)]
        #expect(RemoteCopy.proto(on: hostA.id, targets: existing, fallback: .icmp) == .udp)
        #expect(RemoteCopy.proto(on: hostB.id, targets: existing, fallback: .udp) == .icmp)
    }

    @Test func aHostWithoutCopiesUsesTheFallbackProtocol() {
        let existing = [TargetConfig(host: "x", proto: .udp)]   // a local target
        #expect(RemoteCopy.proto(on: hostA.id, targets: existing, fallback: .icmp) == .icmp)
    }

    @Test func theMostUsedProtocolOfTheHostWins() {
        let existing = [TargetConfig(host: "x", proto: .icmp, sourceID: hostA.id),
                        TargetConfig(host: "y", proto: .udp, sourceID: hostA.id),
                        TargetConfig(host: "z", proto: .udp, sourceID: hostA.id)]
        #expect(RemoteCopy.proto(on: hostA.id, targets: existing, fallback: .icmp) == .udp)
    }

    @Test func onlyActiveHostsWithoutARunningCopyAreOffered() {
        let local = TargetConfig(host: "example.com")
        let other = TargetConfig(host: "other.com")
        let targets = [local,
                       RemoteCopy.config(of: local, source: hostA.id, proto: .icmp),
                       RemoteCopy.config(of: other, source: hostB.id, proto: .icmp)]
        let offered = RemoteCopy.sourcesWithoutCopy(of: local, sources: [hostA, hostB, stopped], targets: targets)
        #expect(offered.map(\.id) == [hostB.id])
    }

    /// A paused copy does not run. The host is offered, and "add" resumes the copy.
    @Test func aHostWithAPausedCopyIsOffered() {
        let local = TargetConfig(host: "example.com")
        var copy = RemoteCopy.config(of: local, source: hostA.id, proto: .icmp)
        copy.paused = true
        let offered = RemoteCopy.sourcesWithoutCopy(of: local, sources: [hostA], targets: [local, copy])
        #expect(offered.map(\.id) == [hostA.id])
    }

    @Test func aRemoteTargetIsNotCopied() {
        let remote = TargetConfig(host: "example.com", sourceID: hostA.id)
        #expect(RemoteCopy.sourcesWithoutCopy(of: remote, sources: [hostA, hostB], targets: [remote]).isEmpty)
    }
}
#endif
