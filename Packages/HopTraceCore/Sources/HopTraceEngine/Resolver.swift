#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

public enum Resolver {
    public struct ResolveError: Error, CustomStringConvertible {
        public var description: String
    }

    /// All addresses for `host` (blocking; call off the main thread).
    public static func addresses(for host: String) throws -> [IPAddr] {
        if let ip = IPAddr(host) { return [ip] }
        var hints = addrinfo()
        hints.ai_socktype = Platform.sockDgram
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, nil, &hints, &res)
        guard rc == 0, let first = res else {
            throw ResolveError(description: String(cString: gai_strerror(rc)))
        }
        defer { freeaddrinfo(first) }
        var out: [IPAddr] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            if let sa = ai.pointee.ai_addr {
                switch ai.pointee.ai_family {
                case AF_INET:
                    let sin = UnsafeRawPointer(sa).load(as: sockaddr_in.self)
                    out.append(IPAddr(in4: sin.sin_addr))
                case AF_INET6:
                    let sin6 = UnsafeRawPointer(sa).load(as: sockaddr_in6.self)
                    out.append(IPAddr(in6: sin6.sin6_addr))
                default: break
                }
            }
            p = ai.pointee.ai_next
        }
        var seen = Set<IPAddr>()
        return out.filter { seen.insert($0).inserted }
    }

    /// Picks the address to probe. Keeps `current` while DNS still returns it, so CDN
    /// rotation does not look like a path change.
    public static func choose(from list: [IPAddr], family: TargetConfig.AddressFamily, current: IPAddr?) -> IPAddr? {
        let filtered: [IPAddr]
        switch family {
        case .auto: filtered = list.filter { $0.family == .v4 } + list.filter { $0.family == .v6 }
        case .v4: filtered = list.filter { $0.family == .v4 }
        case .v6: filtered = list.filter { $0.family == .v6 }
        }
        if let c = current, filtered.contains(c) { return c }
        return filtered.first
    }

    public static func resolve(_ host: String, family: TargetConfig.AddressFamily, current: IPAddr?) async throws -> IPAddr {
        let list = try await Task.detached(priority: .utility) { try addresses(for: host) }.value
        guard let ip = choose(from: list, family: family, current: current) else {
            throw ResolveError(description: "no \(family == .v6 ? "IPv6" : family == .v4 ? "IPv4" : "") address for \(host)")
        }
        return ip
    }

    /// Reverse DNS name (blocking). Nil when there is no PTR record.
    public static func reverseName(_ ip: IPAddr) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = Platform.withSockaddr(ip, port: 0) { sa, len in
            getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
        }
        guard rc == 0 else { return nil }
        let s = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return s.isEmpty || s == ip.description ? nil : s
    }
}
