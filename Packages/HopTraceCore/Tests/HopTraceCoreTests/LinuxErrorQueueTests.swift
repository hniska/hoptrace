import Testing
@testable import HopTraceEngine

private func hex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

/// Data recorded on Linux (2026-12-01): Ubuntu 24.04 x86_64 kernel 6.8 (UDP) and
/// Raspberry Pi Debian 13 aarch64 kernel 6.18 (ICMP). The ancillary data payloads are
/// the kernel bytes; the cmsg headers and socket names were rebuilt in the Linux layout.
/// LAN addresses are changed to 192.0.2.0/24 and fe80::1 (documentation addresses).
@Suite struct LinuxErrorQueueTests {
    @Test func udpTimeExceeded() throws {
        let e = try #require(LinuxErrorQueue.extendedError(control: hex(
            "3000000000000000000000000b00000071000000020b00000000000000000000020000002e3b75400000000000000000")))
        #expect(e.errno == 113)
        #expect(e.kind == .timeExceeded)
        #expect(e.offender == IPAddr("46.59.117.64"))
        #expect(LinuxErrorQueue.address(sockaddr: hex("0200829a010101010000000000000000")) == IPAddr("1.1.1.1"))
    }

    @Test func udpPortUnreachableFromDestination() throws {
        let e = try #require(LinuxErrorQueue.extendedError(control: hex(
            "3000000000000000000000000b0000006f00000002030300000000000000000002000000c000026e0000000000000000")))
        #expect(e.errno == 111)
        #expect(e.kind == .unreachable(code: 3))
        #expect(e.offender == IPAddr("192.0.2.110"))
    }

    @Test func icmp6NoRouteWithLinkLocalOffender() throws {
        // cmsg_len 60, padded to 64; offender is a sockaddr_in6 with a scope id.
        let e = try #require(LinuxErrorQueue.extendedError(control: hex(
            "3c000000000000002900000019000000650000000301000000000000000000000a00000000000000fe8000000000000000000000000000010300000000000000")))
        #expect(e.origin == 3)
        #expect(e.kind == .unreachable(code: 0))
        #expect(e.offender == IPAddr("fe80::1"))
        #expect(LinuxErrorQueue.address(sockaddr: hex("0a000000000000002606470047000000000000000000111100000000"))
                == IPAddr("2606:4700:4700::1111"))
    }

    @Test func skipsOtherControlMessages() throws {
        // A 16-byte SO_TIMESTAMP-like cmsg (level 1, type 29) before the extended error.
        let other = hex("2000000000000000010000001d000000" + "00112233445566770011223344556677")
        let err = hex("3000000000000000000000000b00000071000000020b0000000000000000000002000000c00002010000000000000000")
        let e = try #require(LinuxErrorQueue.extendedError(control: other + err))
        #expect(e.offender == IPAddr("192.0.2.1"))
    }

    @Test func rejectsTruncatedControl() {
        #expect(LinuxErrorQueue.extendedError(control: hex("30000000000000000000000000")) == nil)
        #expect(LinuxErrorQueue.extendedError(control: hex(
            "3000000000000000000000000b00000071000000020b0000")) == nil)
        #expect(LinuxErrorQueue.extendedError(control: []) == nil)
    }

    @Test func icmpQuotedEchoHasKernelIdentifier() throws {
        // Ping socket bound to local "port" 62776 (0xf538); probe with sequence 1.
        let q = try #require(LinuxErrorQueue.quotedEcho(hex("08006f32f538000145454545")))
        #expect(q.id == 62776)
        #expect(q.seq == 1)
        // An echo reply (type 0) is not a quoted request; 8-byte quote is enough.
        #expect(LinuxErrorQueue.quotedEcho(hex("00007726f538000d")) == nil)
        #expect(LinuxErrorQueue.quotedEcho(hex("8000771cf5390002"))?.seq == 2)
        #expect(LinuxErrorQueue.quotedEcho(hex("08006f32f538")) == nil)
    }

    @Test func udpMarker() {
        let quoted = hex("a50107484848")      // TTL 1, round 7
        #expect(LinuxErrorQueue.udpMarkerMatches(quoted, ttl: 1, round: 7))
        #expect(!LinuxErrorQueue.udpMarkerMatches(quoted, ttl: 2, round: 7))
        #expect(!LinuxErrorQueue.udpMarkerMatches(quoted, ttl: 1, round: 8))
        // Router quoted no payload: cannot check, so accept.
        #expect(LinuxErrorQueue.udpMarkerMatches([], ttl: 5, round: 0))
        #expect(LinuxErrorQueue.udpMarker(ttl: 1, round: 263) == [0xA5, 1, 7])
    }
}
