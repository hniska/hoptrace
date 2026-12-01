#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Small differences between the C libraries of macOS (Darwin), glibc and musl.
enum Platform {
    /// `SOCK_DGRAM` as `Int32`. glibc imports it as an enum, Darwin and musl as an integer.
    static var sockDgram: Int32 {
        #if canImport(Glibc)
        Int32(SOCK_DGRAM.rawValue)
        #else
        SOCK_DGRAM
        #endif
    }

    /// Monotonic time in nanoseconds (not affected by changes to the wall clock).
    static func monotonicNanos() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
    }

    /// Calls `body` with a socket address for `address` and `port`.
    static func withSockaddr<R>(_ address: IPAddr, port: UInt16,
                                _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        switch address {
        case .v4:
            var sin = sockaddr_in()
            #if canImport(Darwin)
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            sin.sin_addr = address.in4Addr
            return withUnsafePointer(to: &sin) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        case .v6:
            var sin6 = sockaddr_in6()
            #if canImport(Darwin)
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            sin6.sin6_addr = address.in6Addr
            return withUnsafePointer(to: &sin6) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
    }

    /// The IP address in a socket address, or nil for other families.
    static func address(from ss: sockaddr_storage) -> IPAddr? {
        var ss = ss
        return withUnsafeBytes(of: &ss) { raw in
            switch Int32(raw.load(as: sockaddr_storage.self).ss_family) {
            case AF_INET: return IPAddr(in4: raw.load(as: sockaddr_in.self).sin_addr)
            case AF_INET6: return IPAddr(in6: raw.load(as: sockaddr_in6.self).sin6_addr)
            default: return nil
            }
        }
    }
}
