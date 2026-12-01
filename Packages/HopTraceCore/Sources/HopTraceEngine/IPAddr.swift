#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// An IPv4 or IPv6 address. Small, hashable and sendable.
public enum IPAddr: Hashable, Sendable, Comparable, CustomStringConvertible {
    case v4(UInt32)             // host byte order
    case v6(UInt64, UInt64)     // high, low; host byte order

    public enum Family: String, Sendable, Codable, CaseIterable {
        case v4, v6
    }

    public var family: Family {
        switch self {
        case .v4: return .v4
        case .v6: return .v6
        }
    }

    // MARK: Parsing / formatting

    public init?(_ string: String) {
        var a4 = in_addr()
        if inet_pton(AF_INET, string, &a4) == 1 {
            self = .v4(UInt32(bigEndian: a4.s_addr))
            return
        }
        var a6 = in6_addr()
        if inet_pton(AF_INET6, string, &a6) == 1 {
            self.init(in6: a6)
            return
        }
        return nil
    }

    public init(bytes: some Collection<UInt8>) {
        let b = Array(bytes)
        if b.count == 4 {
            self = .v4(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        } else {
            precondition(b.count == 16, "IPAddr needs 4 or 16 bytes")
            var hi: UInt64 = 0, lo: UInt64 = 0
            for i in 0..<8 { hi = hi << 8 | UInt64(b[i]) }
            for i in 8..<16 { lo = lo << 8 | UInt64(b[i]) }
            self = .v6(hi, lo)
        }
    }

    public init(in4: in_addr) {
        self = .v4(UInt32(bigEndian: in4.s_addr))
    }

    public init(in6: in6_addr) {
        self.init(bytes: withUnsafeBytes(of: in6) { Array($0) })
    }

    public var bytes: [UInt8] {
        switch self {
        case .v4(let v):
            return [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)]
        case .v6(let hi, let lo):
            var out = [UInt8]()
            out.reserveCapacity(16)
            for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8(hi >> UInt64(s) & 0xff)) }
            for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8(lo >> UInt64(s) & 0xff)) }
            return out
        }
    }

    public var description: String {
        switch self {
        case .v4:
            let b = bytes
            return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
        case .v6:
            var a = in6Addr
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count))
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    var in4Addr: in_addr {
        guard case .v4(let v) = self else { return in_addr() }
        return in_addr(s_addr: v.bigEndian)
    }

    var in6Addr: in6_addr {
        var a = in6_addr()
        let b = bytes
        withUnsafeMutableBytes(of: &a) { raw in
            for i in 0..<16 { raw[i] = b[i] }
        }
        return a
    }

    // MARK: Classification

    /// RFC 1918, loopback, link-local (v4) and ULA / link-local / loopback (v6).
    public var isPrivate: Bool {
        switch self {
        case .v4(let v):
            let a = v >> 24, b = (v >> 16) & 0xff
            return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || a == 127 || (a == 169 && b == 254)
        case .v6(let hi, let lo):
            let top = hi >> 56
            return top == 0xfc || top == 0xfd || (hi >> 54) == (0xfe80 >> 6) || (hi == 0 && lo == 1)
        }
    }

    /// Carrier-grade NAT space 100.64.0.0/10.
    public var isCGNAT: Bool {
        guard case .v4(let v) = self else { return false }
        return v >> 22 == (100 << 2 | 1)
    }

    public static func < (lhs: IPAddr, rhs: IPAddr) -> Bool {
        let l = lhs.bytes, r = rhs.bytes
        if l.count != r.count { return l.count < r.count }
        return l.lexicographicallyPrecedes(r)
    }
}
