/// Identifies one probe in flight. Replies (direct or quoted inside ICMP errors)
/// are matched back to the probe with this key.
public enum ProbeKey: Hashable, Sendable {
    /// ICMP echo: identifier + sequence. The identifier is constant per target.
    case icmp(id: UInt16, seq: UInt16)
    /// UDP: source port (constant per target) + UDP length.
    /// The length encodes TTL and round phase. NAT devices keep the length but
    /// can corrupt the quoted UDP checksum, so the checksum is not used.
    case udp(srcPort: UInt16, length: UInt16)
}

/// A parsed ICMP / ICMPv6 message that is relevant for probing.
public struct ICMPMessage: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case echoReply
        case timeExceeded
        case unreachable(code: UInt8)
    }

    public var kind: Kind
    public var key: ProbeKey
    /// Destination of the original probe (from the quoted header). Nil for echo replies.
    public var quotedDestination: IPAddr?
}

public enum Packets {
    // MARK: Checksum

    /// One's-complement sum of 16-bit big-endian words (not inverted).
    static func onesComplementSum(_ bytes: [UInt8], initial: UInt32 = 0) -> UInt16 {
        var sum = initial
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return UInt16(sum)
    }

    static func onesAdd(_ a: UInt16, _ b: UInt16) -> UInt16 {
        var s = UInt32(a) + UInt32(b)
        while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
        return UInt16(s)
    }

    public static func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
        ~onesComplementSum(bytes)
    }

    // MARK: ICMP echo request

    /// Builds an ICMP (v4) or ICMPv6 echo request.
    ///
    /// Paris-traceroute style: the first two payload bytes compensate the changing
    /// sequence number, so the checksum is the same for every probe of a target
    /// (`flowSum`). Load-balancing routers then keep all probes of one target on one path.
    /// For ICMPv6 the kernel writes the checksum, but it is constant too, because the
    /// pseudo-header is constant and the message sum is constant.
    public static func echoRequest(
        family: IPAddr.Family,
        identifier: UInt16,
        sequence: UInt16,
        payloadLength: Int,
        flowSum: UInt16
    ) -> [UInt8] {
        let payloadLength = max(payloadLength, 4)
        var msg = [UInt8](repeating: 0, count: 8 + payloadLength)
        msg[0] = family == .v4 ? 8 : 128
        msg[1] = 0
        msg[4] = UInt8(identifier >> 8)
        msg[5] = UInt8(identifier & 0xff)
        msg[6] = UInt8(sequence >> 8)
        msg[7] = UInt8(sequence & 0xff)
        for i in 10..<msg.count { msg[i] = UInt8(truncatingIfNeeded: 0x40 + i) }
        // Compensation word at payload[0..1] (msg[8..9]).
        let partial = onesComplementSum(msg)
        let comp = onesAdd(flowSum, ~partial)
        msg[8] = UInt8(comp >> 8)
        msg[9] = UInt8(comp & 0xff)
        if family == .v4 {
            let ck = internetChecksum(msg)
            msg[2] = UInt8(ck >> 8)
            msg[3] = UInt8(ck & 0xff)
        }
        return msg
    }

    // MARK: UDP probe

    public static let udpBasePayload = 12
    public static let udpMaxTTL = 31

    /// UDP payload length that encodes TTL (1...31) and round phase (0...3).
    public static func udpPayloadLength(ttl: Int, round: Int) -> Int {
        precondition((1...udpMaxTTL).contains(ttl))
        return udpBasePayload + ttl + 32 * (round & 3)
    }

    public static func udpPayload(length: Int) -> [UInt8] {
        (0..<length).map { UInt8(truncatingIfNeeded: 0x48 + $0) }
    }

    // MARK: Parsing

    /// Parses what an unprivileged ICMP datagram socket returns.
    /// IPv4 sockets include the IP header; IPv6 sockets start at the ICMPv6 header.
    public static func parse(_ data: [UInt8], family: IPAddr.Family) -> ICMPMessage? {
        var icmp = ArraySlice(data)
        if family == .v4, let first = data.first, first >> 4 == 4 {
            let ihl = Int(first & 0x0f) * 4
            guard ihl >= 20, data.count >= ihl + 8 else { return nil }
            icmp = data[ihl...]
        }
        guard icmp.count >= 8 else { return nil }
        let b = Array(icmp)
        let type = b[0], code = b[1]
        func u16(_ a: [UInt8], _ o: Int) -> UInt16 { UInt16(a[o]) << 8 | UInt16(a[o + 1]) }

        switch (family, type) {
        case (.v4, 0), (.v6, 129):
            return ICMPMessage(kind: .echoReply, key: .icmp(id: u16(b, 4), seq: u16(b, 6)), quotedDestination: nil)
        case (.v4, 11), (.v6, 3):
            return parseQuoted(Array(b[8...]), family: family, kind: .timeExceeded)
        case (.v4, 3), (.v6, 1):
            return parseQuoted(Array(b[8...]), family: family, kind: .unreachable(code: code))
        default:
            return nil
        }
    }

    private static func parseQuoted(_ q: [UInt8], family: IPAddr.Family, kind: ICMPMessage.Kind) -> ICMPMessage? {
        func u16(_ o: Int) -> UInt16 { UInt16(q[o]) << 8 | UInt16(q[o + 1]) }
        let proto: UInt8
        let dst: IPAddr
        let l4: Int
        switch family {
        case .v4:
            guard q.count >= 20, q[0] >> 4 == 4 else { return nil }
            l4 = Int(q[0] & 0x0f) * 4
            guard l4 >= 20 else { return nil }
            proto = q[9]
            dst = IPAddr(bytes: q[16..<20])
        case .v6:
            guard q.count >= 40, q[0] >> 4 == 6 else { return nil }
            l4 = 40
            proto = q[6]
            dst = IPAddr(bytes: q[24..<40])
        }
        guard q.count >= l4 + 8 else { return nil }
        switch proto {
        case 1 where family == .v4, 58 where family == .v6:
            let innerType = q[l4]
            guard innerType == (family == .v4 ? 8 : 128) else { return nil }
            return ICMPMessage(kind: kind, key: .icmp(id: u16(l4 + 4), seq: u16(l4 + 6)), quotedDestination: dst)
        case 17:
            return ICMPMessage(kind: kind, key: .udp(srcPort: u16(l4), length: u16(l4 + 4)), quotedDestination: dst)
        default:
            return nil
        }
    }
}
