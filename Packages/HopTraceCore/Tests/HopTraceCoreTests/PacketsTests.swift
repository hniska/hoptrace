import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

private func hex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var it = s.makeIterator()
    while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
    return out
}

@Suite struct PacketsTests {
    @Test func echoRequestHasValidChecksum() {
        let p = Packets.echoRequest(family: .v4, identifier: 0x1234, sequence: 7, payloadLength: 32, flowSum: 0xBEEF)
        #expect(p[0] == 8)
        #expect(Packets.internetChecksum(p) == 0)
        #expect(p.count == 40)
    }

    @Test func checksumIsConstantPerFlow() {
        // Paris traceroute: the same checksum for every sequence number of a target.
        let sums = (0..<200).map { seq -> UInt16 in
            let p = Packets.echoRequest(family: .v4, identifier: 0x4242, sequence: UInt16(seq), payloadLength: 24, flowSum: 0x1357)
            #expect(Packets.internetChecksum(p) == 0)
            return UInt16(p[2]) << 8 | UInt16(p[3])
        }
        #expect(Set(sums).count == 1)
        // ICMPv6: message sum is constant, so the kernel checksum is constant too.
        let v6 = (0..<50).map { seq in
            Packets.onesComplementSum(Packets.echoRequest(family: .v6, identifier: 1, sequence: UInt16(seq), payloadLength: 24, flowSum: 0x1357))
        }
        #expect(Set(v6).count == 1)
    }

    @Test func parsesEchoReplyWithIPHeader() {
        // Captured on macOS: echo reply from 1.1.1.1 (id 0x1234, seq 64) incl. IPv4 header.
        let data = hex("45001800bf890000340102d501010101c00002710000902e12340040") + [UInt8](repeating: 0xab, count: 16)
        let m = Packets.parse(data, family: .v4)
        #expect(m == ICMPMessage(kind: .echoReply, key: .icmp(id: 0x1234, seq: 0x40), quotedDestination: nil))
    }

    @Test func parsesTimeExceededQuotingICMP() {
        let probe = Packets.echoRequest(family: .v4, identifier: 0xAAAA, sequence: 0x0102, payloadLength: 16, flowSum: 1)
        // Outer IP (20) + ICMP time exceeded (8) + quoted IP (20) + first 8 bytes of the probe.
        let outerIP = hex("45c0380091e500004001639dc0000201c0000271")
        let icmpHdr = hex("0b00f4ff00000000")
        let innerIP = hex("4500002c000000000101d6a8c000027101010101")
        let data = outerIP + icmpHdr + innerIP + Array(probe.prefix(8))
        let m = Packets.parse(data, family: .v4)
        #expect(m?.kind == .timeExceeded)
        #expect(m?.key == .icmp(id: 0xAAAA, seq: 0x0102))
        #expect(m?.quotedDestination == IPAddr("1.1.1.1"))
    }

    @Test func parsesCapturedUDPReplies() {
        // Real captures (macOS ICMP datagram socket) for a UDP probe with 20-byte payload.
        // LAN addresses are changed to 192.0.2.0/24; the checksums are updated (RFC 1624).
        let timeExceeded = hex("45c03800a61a000040014f64c0000201c00002710b00b9a00000000045003000ce610000011126e9c000027101010101f33e829a001c70145555555555555555555555555555555555555555")
        let m1 = Packets.parse(timeExceeded, family: .v4)
        #expect(m1?.kind == .timeExceeded)
        #expect(m1?.key == .udp(srcPort: 0xf33e, length: 28))
        #expect(m1?.quotedDestination == IPAddr("1.1.1.1"))

        // From the destination (behind NAT): port unreachable. The quoted UDP checksum
        // differs from the one we sent (NAT), but port and length are intact.
        let portUnreach = hex("4500380017a200003401aa9c01010101c0000271030380f50000000045003000f2f800003311abebc000027101010101f33e829a001cd5225555555555555555555555555555555555555555")
        let m2 = Packets.parse(portUnreach, family: .v4)
        #expect(m2?.kind == .unreachable(code: 3))
        #expect(m2?.key == .udp(srcPort: 0xf33e, length: 28))
    }

    @Test func parsesICMPv6TimeExceeded() {
        let probe = Packets.echoRequest(family: .v6, identifier: 0x0102, sequence: 9, payloadLength: 16, flowSum: 1)
        var inner = [UInt8](repeating: 0, count: 40)
        inner[0] = 0x60
        inner[6] = 58
        inner[24..<40] = ArraySlice(IPAddr("2606:4700:4700::1111")!.bytes)
        let data: [UInt8] = [3, 0, 0, 0, 0, 0, 0, 0] + inner + Array(probe.prefix(8))
        let m = Packets.parse(data, family: .v6)
        #expect(m == ICMPMessage(kind: .timeExceeded, key: .icmp(id: 0x0102, seq: 9), quotedDestination: IPAddr("2606:4700:4700::1111")))
    }

    @Test func udpLengthEncodesTTLAndRound() {
        var seen = Set<Int>()
        for round in 0..<4 { for ttl in 1...Packets.udpMaxTTL { seen.insert(Packets.udpPayloadLength(ttl: ttl, round: round)) } }
        #expect(seen.count == 4 * Packets.udpMaxTTL)
    }

    @Test func ipAddrRoundTripAndClasses() {
        #expect(IPAddr("192.168.1.1")?.description == "192.168.1.1")
        #expect(IPAddr("2001:db8::1")?.description == "2001:db8::1")
        #expect(IPAddr("192.168.1.1")!.isPrivate)
        #expect(IPAddr("10.0.0.1")!.isPrivate)
        #expect(!IPAddr("8.8.8.8")!.isPrivate)
        #expect(IPAddr("100.64.1.2")!.isCGNAT)
        #expect(!IPAddr("100.128.0.1")!.isCGNAT)
        #expect(IPAddr("fd7a::1")!.isPrivate)
        #expect(IPAddr("1.1.1.1")! < IPAddr("::1")!)
    }
}
