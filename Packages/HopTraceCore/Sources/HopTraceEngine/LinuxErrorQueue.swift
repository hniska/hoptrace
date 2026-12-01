/// Parses what Linux returns from the error queue of a socket with `IP_RECVERR` or
/// `IPV6_RECVERR` (`recvmsg` with `MSG_ERRQUEUE`): the ancillary data with the
/// `sock_extended_err` and the socket address of the original destination.
///
/// Pure byte parsing with the Linux constants and the layout of 64-bit Linux
/// (x86_64, aarch64), so the tests run on macOS with data recorded on Linux.
public enum LinuxErrorQueue {
    static let solIP: Int32 = 0
    static let ipRecvErr: Int32 = 11
    static let solIPv6: Int32 = 41
    static let ipv6RecvErr: Int32 = 25
    static let originICMP: UInt8 = 2
    static let originICMP6: UInt8 = 3
    static let afInet: UInt16 = 2
    static let afInet6: UInt16 = 10

    public struct ExtendedError: Equatable, Sendable {
        public var errno: UInt32
        public var origin: UInt8
        public var type: UInt8
        public var code: UInt8
        public var info: UInt32
        /// The router or host that sent the ICMP error (`SO_EE_OFFENDER`).
        public var offender: IPAddr?

        /// The ICMP message kind. Nil when the error is not an ICMP Time Exceeded or
        /// Destination Unreachable (for example a local error).
        public var kind: ICMPMessage.Kind? {
            switch (origin, type) {
            case (LinuxErrorQueue.originICMP, 11), (LinuxErrorQueue.originICMP6, 3): return .timeExceeded
            case (LinuxErrorQueue.originICMP, 3), (LinuxErrorQueue.originICMP6, 1): return .unreachable(code: code)
            default: return nil
            }
        }
    }

    /// Finds the extended error in the ancillary data. Each `cmsghdr` is
    /// `{ size_t len; int level; int type; }`, and the data is aligned to `size_t`.
    public static func extendedError(control: some Collection<UInt8>, wordSize: Int = 8) -> ExtendedError? {
        let c = Array(control)
        let header = wordSize + 8
        var off = 0
        while off + header <= c.count {
            let len = Int(truncatingIfNeeded: le(c, off, wordSize))
            guard len >= header, off + len <= c.count else { return nil }
            let level = Int32(bitPattern: UInt32(truncatingIfNeeded: le(c, off + wordSize, 4)))
            let type = Int32(bitPattern: UInt32(truncatingIfNeeded: le(c, off + wordSize + 4, 4)))
            let data = off + header
            if (level == solIP && type == ipRecvErr) || (level == solIPv6 && type == ipv6RecvErr), len - header >= 16 {
                return ExtendedError(
                    errno: UInt32(truncatingIfNeeded: le(c, data, 4)),
                    origin: c[data + 4], type: c[data + 5], code: c[data + 6],
                    info: UInt32(truncatingIfNeeded: le(c, data + 8, 4)),
                    offender: address(sockaddr: c[(data + 16)..<(off + len)]))
            }
            off += (len + wordSize - 1) / wordSize * wordSize
        }
        return nil
    }

    /// The IP address in a Linux `sockaddr_in` or `sockaddr_in6`.
    public static func address(sockaddr: some Collection<UInt8>) -> IPAddr? {
        let s = Array(sockaddr)
        guard s.count >= 2 else { return nil }
        switch UInt16(truncatingIfNeeded: le(s, 0, 2)) {
        case afInet where s.count >= 8: return IPAddr(bytes: s[4..<8])
        case afInet6 where s.count >= 24: return IPAddr(bytes: s[8..<24])
        default: return nil
        }
    }

    // MARK: Matching

    /// Identifier and sequence of the echo request that an ICMP ping socket quotes in
    /// its error queue. The data starts at the quoted ICMP header; the kernel has set
    /// the identifier to the local "port" of the socket.
    public static func quotedEcho(_ data: some Collection<UInt8>) -> (id: UInt16, seq: UInt16)? {
        let d = Array(data.prefix(8))
        guard d.count == 8, d[0] == 8 || d[0] == 128 else { return nil }
        return (UInt16(d[4]) << 8 | UInt16(d[5]), UInt16(d[6]) << 8 | UInt16(d[7]))
    }

    /// First bytes of the UDP payload. Linux gives only the payload that the router
    /// quoted (no UDP header, so no length), thus the payload itself marks the probe.
    public static func udpMarker(ttl: Int, round: Int) -> [UInt8] {
        [0xA5, UInt8(truncatingIfNeeded: ttl), UInt8(truncatingIfNeeded: round)]
    }

    /// False when the quoted payload shows that the error is for a different probe
    /// (a late reply). True when it matches, or when the router quoted too few bytes
    /// to know.
    public static func udpMarkerMatches(_ quoted: some Collection<UInt8>, ttl: Int, round: Int) -> Bool {
        let q = Array(quoted.prefix(3))
        guard q.count == 3 else { return true }
        return q == udpMarker(ttl: ttl, round: round)
    }

    private static func le(_ b: [UInt8], _ off: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in (0..<n).reversed() { v = v << 8 | UInt64(b[off + i]) }
        return v
    }
}
