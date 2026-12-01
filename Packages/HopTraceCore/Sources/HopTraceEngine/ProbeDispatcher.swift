#if canImport(Darwin)
import Darwin
import Foundation
import Synchronization

/// Real prober. Uses unprivileged ICMP datagram sockets (`SOCK_DGRAM` + `IPPROTO_ICMP`),
/// which macOS allows without root. One shared ICMP socket per address family receives
/// echo replies and all ICMP errors (Time Exceeded, Unreachable) — also those caused by
/// UDP probes. UDP probes go out from one UDP socket per target (fixed source port).
public final class ProbeDispatcher: Prober, @unchecked Sendable {
    private struct Pending {
        var destination: IPAddr
        var sentAt: UInt64          // mach ticks; 0 until the probe is sent
        var deadline: UInt64        // mach ticks
        var continuation: CheckedContinuation<ProbeOutcome, Never>
    }

    private struct UDPKey: Hashable {
        var flow: UUID
        var family: IPAddr.Family
    }

    private struct State {
        var pending: [ProbeKey: Pending] = [:]
        var icmpSockets: [IPAddr.Family: Int32] = [:]
        var udpSockets: [UDPKey: (fd: Int32, port: UInt16)] = [:]
        var stopped = false
    }

    private let state = Mutex(State())
    private let sendLock = NSLock()
    private let timebase: mach_timebase_info_data_t
    private var sweeper: DispatchSourceTimer?

    /// Diagnostics.
    public let lateOrUnmatchedReplies = Atomic<Int>(0)

    public init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebase = tb
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "hoptrace.sweeper", qos: .userInitiated))
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.sweepTimeouts() }
        timer.resume()
        sweeper = timer
    }

    deinit {
        sweeper?.cancel()
    }

    public func stop() {
        sweeper?.cancel()
        let toResume: [Pending] = state.withLock { s in
            s.stopped = true
            let all = Array(s.pending.values)
            s.pending.removeAll()
            for fd in s.icmpSockets.values { close(fd) }
            for u in s.udpSockets.values { close(u.fd) }
            s.icmpSockets.removeAll()
            s.udpSockets.removeAll()
            return all
        }
        for p in toResume { p.continuation.resume(returning: .timeout) }
    }

    // MARK: Prober

    public func probe(_ r: ProbeRequest) async -> ProbeOutcome {
        let family = r.destination.family
        let icmpFD: Int32
        do {
            icmpFD = try icmpSocket(family)
        } catch {
            return .failed("\(error)")
        }

        let key: ProbeKey
        let packet: [UInt8]
        let sendFD: Int32
        switch r.flow.proto {
        case .icmp:
            key = .icmp(id: r.flow.icmpIdentifier, seq: r.sequence)
            packet = Packets.echoRequest(family: family, identifier: r.flow.icmpIdentifier, sequence: r.sequence,
                                         payloadLength: r.payloadLength, flowSum: r.flow.flowSum)
            sendFD = icmpFD
        case .udp:
            let sock: (fd: Int32, port: UInt16)
            do {
                sock = try udpSocket(flow: r.flow.id, family: family)
            } catch {
                return .failed("\(error)")
            }
            let len = Packets.udpPayloadLength(ttl: min(r.ttl, Packets.udpMaxTTL), round: r.round)
            key = .udp(srcPort: sock.port, length: UInt16(8 + len))
            packet = Packets.udpPayload(length: len)
            sendFD = sock.fd
        }
        let port: UInt16 = r.flow.proto == .udp ? r.flow.udpPort : 0

        return await withCheckedContinuation { (cont: CheckedContinuation<ProbeOutcome, Never>) in
            let timeoutTicks = nanosToTicks(UInt64(r.timeout.components.seconds) * 1_000_000_000
                                            + UInt64(r.timeout.components.attoseconds / 1_000_000_000))
            let (inserted, displaced): (Bool, Pending?) = state.withLock { s in
                if s.stopped { return (false, nil) }
                let old = s.pending.removeValue(forKey: key)
                s.pending[key] = Pending(destination: r.destination, sentAt: 0, deadline: mach_absolute_time() + timeoutTicks,
                                         continuation: cont)
                return (true, old)
            }
            guard inserted else {
                cont.resume(returning: .failed("stopped"))
                return
            }
            displaced?.continuation.resume(returning: .timeout)

            sendLock.lock()
            let err = Self.setTTL(fd: sendFD, family: family, ttl: r.ttl)
            var sent = -1
            var sendErrno: Int32 = err
            if err == 0 {
                let t0 = mach_absolute_time()
                state.withLock { s in s.pending[key]?.sentAt = t0 }
                sent = Self.sendTo(fd: sendFD, packet: packet, address: r.destination, port: port)
                sendErrno = sent < 0 ? errno : 0
            }
            sendLock.unlock()

            if sent < 0 {
                let p = state.withLock { s in s.pending.removeValue(forKey: key) }
                p?.continuation.resume(returning: .failed(String(cString: strerror(sendErrno))))
            }
        }
    }

    public func release(flow: UUID) {
        state.withLock { s in
            for fam in IPAddr.Family.allCases {
                if let u = s.udpSockets.removeValue(forKey: UDPKey(flow: flow, family: fam)) { close(u.fd) }
            }
        }
    }

    // MARK: Sockets

    public struct SocketError: Error, CustomStringConvertible {
        public var description: String
    }

    private func icmpSocket(_ family: IPAddr.Family) throws -> Int32 {
        try state.withLock { s -> Int32 in
            if let fd = s.icmpSockets[family] { return fd }
            if s.stopped { throw SocketError(description: "stopped") }
            let fd = family == .v4 ? socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP) : socket(AF_INET6, SOCK_DGRAM, IPPROTO_ICMPV6)
            guard fd >= 0 else { throw SocketError(description: "ICMP socket: \(String(cString: strerror(errno)))") }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, Self.SO_TIMESTAMP_MONOTONIC, &on, socklen_t(MemoryLayout<Int32>.size))
            var rcvbuf: Int32 = 1 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 250_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            if family == .v6 {
                // Let every ICMPv6 type through (bit set = pass).
                var filter = [UInt32](repeating: 0xffff_ffff, count: 8)
                setsockopt(fd, IPPROTO_ICMPV6, ICMP6_FILTER, &filter, socklen_t(32))
            }
            s.icmpSockets[family] = fd
            let thread = Thread { [weak self] in self?.receiveLoop(fd: fd, family: family) }
            thread.name = "hoptrace.recv.\(family.rawValue)"
            thread.qualityOfService = .userInteractive
            thread.start()
            return fd
        }
    }

    private func udpSocket(flow: UUID, family: IPAddr.Family) throws -> (fd: Int32, port: UInt16) {
        try state.withLock { s in
            let k = UDPKey(flow: flow, family: family)
            if let u = s.udpSockets[k] { return u }
            let fd = socket(family == .v4 ? AF_INET : AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { throw SocketError(description: "UDP socket: \(String(cString: strerror(errno)))") }
            var ss = sockaddr_storage()
            var len: socklen_t
            if family == .v4 {
                len = socklen_t(MemoryLayout<sockaddr_in>.size)
                withUnsafeMutableBytes(of: &ss) { raw in
                    let sin = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                    sin.pointee.sin_len = UInt8(len)
                    sin.pointee.sin_family = sa_family_t(AF_INET)
                }
            } else {
                len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                withUnsafeMutableBytes(of: &ss) { raw in
                    let sin = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                    sin.pointee.sin6_len = UInt8(len)
                    sin.pointee.sin6_family = sa_family_t(AF_INET6)
                }
            }
            let bound = withUnsafePointer(to: &ss) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
            }
            guard bound == 0 else {
                close(fd)
                throw SocketError(description: "UDP bind: \(String(cString: strerror(errno)))")
            }
            var got = sockaddr_storage()
            var gotLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            _ = withUnsafeMutablePointer(to: &got) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &gotLen) }
            }
            let port: UInt16 = withUnsafeBytes(of: &got) { raw in
                family == .v4
                    ? UInt16(bigEndian: raw.load(as: sockaddr_in.self).sin_port)
                    : UInt16(bigEndian: raw.load(as: sockaddr_in6.self).sin6_port)
            }
            var rcvbuf: Int32 = 4096
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))
            s.udpSockets[k] = (fd, port)
            return (fd, port)
        }
    }

    private static func setTTL(fd: Int32, family: IPAddr.Family, ttl: Int) -> Int32 {
        var t = Int32(ttl)
        let r = family == .v4
            ? setsockopt(fd, IPPROTO_IP, IP_TTL, &t, socklen_t(MemoryLayout<Int32>.size))
            : setsockopt(fd, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &t, socklen_t(MemoryLayout<Int32>.size))
        return r == 0 ? 0 : errno
    }

    static func sendTo(fd: Int32, packet: [UInt8], address: IPAddr, port: UInt16) -> Int {
        switch address {
        case .v4:
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            sin.sin_addr = address.in4Addr
            return withUnsafePointer(to: &sin) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .v6:
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            sin6.sin6_addr = address.in6Addr
            return withUnsafePointer(to: &sin6) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    // MARK: Receive

    // Darwin values (sys/socket.h); not always imported into Swift.
    static let SO_TIMESTAMP_MONOTONIC: Int32 = 0x0800
    static let SCM_TIMESTAMP_MONOTONIC: Int32 = 0x04

    private func receiveLoop(fd: Int32, family: IPAddr.Family) {
        var buf = [UInt8](repeating: 0, count: 2048)
        var ctrl = [UInt8](repeating: 0, count: 256)
        while true {
            if state.withLock({ $0.stopped }) { return }
            var from = sockaddr_storage()
            var kernelTicks: UInt64 = 0
            let n: Int = buf.withUnsafeMutableBytes { bp in
                ctrl.withUnsafeMutableBytes { cp in
                    withUnsafeMutablePointer(to: &from) { fp in
                        var iov = iovec(iov_base: bp.baseAddress, iov_len: bp.count)
                        return withUnsafeMutablePointer(to: &iov) { iovp in
                            var msg = msghdr(msg_name: UnsafeMutableRawPointer(fp),
                                             msg_namelen: socklen_t(MemoryLayout<sockaddr_storage>.size),
                                             msg_iov: iovp, msg_iovlen: 1,
                                             msg_control: cp.baseAddress, msg_controllen: socklen_t(cp.count),
                                             msg_flags: 0)
                            let r = recvmsg(fd, &msg, 0)
                            if r > 0 { kernelTicks = Self.monotonicTimestamp(control: cp, length: Int(msg.msg_controllen)) }
                            return r
                        }
                    }
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                if errno == EBADF { return }
                continue
            }
            let recvTicks = kernelTicks != 0 ? kernelTicks : mach_absolute_time()
            guard let responder = Self.address(from: from),
                  let msg = Packets.parse(Array(buf[0..<n]), family: family) else { continue }
            deliver(msg, from: responder, at: recvTicks)
        }
    }

    private func deliver(_ msg: ICMPMessage, from responder: IPAddr, at ticks: UInt64) {
        let match: Pending? = state.withLock { s in
            guard let p = s.pending[msg.key], p.sentAt != 0 else { return nil }
            switch msg.kind {
            case .echoReply:
                guard responder == p.destination else { return nil }
            case .timeExceeded, .unreachable:
                if let q = msg.quotedDestination, q != p.destination { return nil }
            }
            return s.pending.removeValue(forKey: msg.key)
        }
        guard let p = match else {
            lateOrUnmatchedReplies.add(1, ordering: .relaxed)
            return
        }
        let rtt = ticks > p.sentAt ? Double(ticksToNanos(ticks - p.sentAt)) / 1_000_000 : 0
        p.continuation.resume(returning: .reply(from: responder, rttMs: rtt, kind: msg.kind))
    }

    private func sweepTimeouts() {
        let now = mach_absolute_time()
        let expired: [Pending] = state.withLock { s in
            var out: [Pending] = []
            for (k, p) in s.pending where p.deadline <= now {
                out.append(p)
                s.pending.removeValue(forKey: k)
            }
            return out
        }
        for p in expired { p.continuation.resume(returning: .timeout) }
    }

    private static func monotonicTimestamp(control: UnsafeMutableRawBufferPointer, length: Int) -> UInt64 {
        // struct cmsghdr { socklen_t len; int level; int type; } data aligned to 4 on Darwin.
        var off = 0
        let hdr = 12
        while off + hdr <= length {
            let len = Int(control.load(fromByteOffset: off, as: UInt32.self))
            let level = control.load(fromByteOffset: off + 4, as: Int32.self)
            let type = control.load(fromByteOffset: off + 8, as: Int32.self)
            if len < hdr { break }
            if level == SOL_SOCKET && type == SCM_TIMESTAMP_MONOTONIC && len >= hdr + 8 {
                return control.loadUnaligned(fromByteOffset: off + hdr, as: UInt64.self)
            }
            off += (len + 3) & ~3
        }
        return 0
    }

    static func address(from ss: sockaddr_storage) -> IPAddr? {
        let family = Int32(ss.ss_family)
        var ss = ss
        return withUnsafeBytes(of: &ss) { raw in
            switch family {
            case AF_INET: return IPAddr(in4: raw.load(as: sockaddr_in.self).sin_addr)
            case AF_INET6: return IPAddr(in6: raw.load(as: sockaddr_in6.self).sin6_addr)
            default: return nil
            }
        }
    }

    private func nanosToTicks(_ ns: UInt64) -> UInt64 { ns * UInt64(timebase.denom) / UInt64(timebase.numer) }
    private func ticksToNanos(_ t: UInt64) -> UInt64 { t * UInt64(timebase.numer) / UInt64(timebase.denom) }
}
#endif
