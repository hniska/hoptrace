#if os(Linux)
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Dispatch
import FoundationEssentials
import Synchronization

/// Real prober on Linux, without root.
///
/// Each flow (target) has its own socket with `IP_RECVERR` / `IPV6_RECVERR`. ICMP
/// errors (Time Exceeded, Unreachable) come back in the error queue of the socket that
/// sent the probe, with the quoted payload, but without the IP and transport headers.
///
/// - ICMP: unprivileged ping socket (needs `net.ipv4.ping_group_range`). The kernel
///   sets the identifier (the local "port" of the socket), so one stable socket per
///   flow keeps the identifier and the checksum constant. Probes go out in parallel
///   and are matched by the sequence number.
/// - UDP: the error queue does not give the UDP length, and some routers quote no
///   payload, so a reply cannot always be matched to its TTL. Thus each flow socket has
///   only one probe in flight (`sendsOneAtATime`). The payload starts with a marker
///   (TTL and round) that drops late replies when the router quotes it.
public final class ProbeDispatcher: Prober, @unchecked Sendable {
    private enum C {
        static let msgErrQueue: Int32 = 0x2000
        static let msgDontWait: Int32 = 0x40
        static let solSocket: Int32 = 1
        static let soError: Int32 = 4
        static let soRcvBuf: Int32 = 8
        static let solIP: Int32 = 0
        static let solIPv6: Int32 = 41
        static let ipTTL: Int32 = 2
        static let ipRecvErr: Int32 = 11
        static let ipv6UnicastHops: Int32 = 16
        static let ipv6RecvErr: Int32 = 25
        static let pollIn: Int16 = 0x1
    }

    /// Shortest and longest wait for one UDP probe. The wait is 4 × the largest recent
    /// round-trip time of the flow, within these limits and the request timeout.
    static let udpMinWait: UInt64 = 500_000_000

    private struct SocketKey: Hashable {
        var flow: UUID
        var family: IPAddr.Family
        var proto: ProbeProtocol
    }

    private enum Turn { case go, skip, closed }

    private struct Waiter {
        var round: Int
        var ttl: Int
        var continuation: CheckedContinuation<Turn, Never>
    }

    private struct FlowSocket {
        var fd: Int32
        /// ICMP identifier or UDP source port.
        var port: UInt16
        // UDP only.
        var busy = false
        var waiters: [Waiter] = []
        var recentMaxRTT: UInt64 = 0
        /// Destination TTL found in a round. Higher TTLs of that round are not sent.
        var reached: [Int: Int] = [:]
    }

    private struct Pending {
        var destination: IPAddr
        var sentAt: UInt64          // monotonic ns; 0 until the probe is sent
        var deadline: UInt64
        var udp: (ttl: Int, round: Int)?
        var continuation: CheckedContinuation<ProbeOutcome, Never>
    }

    private struct State {
        var pending: [ProbeKey: Pending] = [:]
        var sockets: [SocketKey: FlowSocket] = [:]
        /// Sockets to close. Only the receive loop closes sockets, between two polls:
        /// a new socket often gets the number of a socket that was just closed, and the
        /// poll list of the loop must not contain the old socket then.
        var closing: [Int32] = []
        var stopped = false
    }

    public struct SocketError: Error, CustomStringConvertible {
        public var description: String
    }

    private let state = Mutex(State())
    private let sendLock = Mutex(())

    /// Diagnostics.
    public let lateOrUnmatchedReplies = Atomic<Int>(0)

    public init() {
        DispatchQueue(label: "hoptrace.recv", qos: .userInteractive).async { [weak self] in
            var buffers = Buffers()
            while let me = self, me.receiveStep(&buffers) {}
        }
    }

    deinit {
        // No receive step runs now (it holds a strong reference), so close here.
        state.withLock { s in
            for fd in s.closing + s.sockets.values.map(\.fd) { close(fd) }
            s.closing.removeAll()
            s.sockets.removeAll()
            s.stopped = true
        }
    }

    public func stop() {
        let (pending, waiters): ([Pending], [Waiter]) = state.withLock { s in
            s.stopped = true
            let p = Array(s.pending.values)
            let w = s.sockets.values.flatMap(\.waiters)
            s.closing += s.sockets.values.map(\.fd)
            s.pending.removeAll()
            s.sockets.removeAll()
            return (p, w)
        }
        for p in pending { p.continuation.resume(returning: .timeout) }
        for w in waiters { w.continuation.resume(returning: .closed) }
    }

    public func release(flow: UUID) {
        let waiters: [Waiter] = state.withLock { s in
            var out: [Waiter] = []
            for key in s.sockets.keys where key.flow == flow {
                if let f = s.sockets.removeValue(forKey: key) {
                    s.closing.append(f.fd)
                    out += f.waiters
                }
            }
            return out
        }
        for w in waiters { w.continuation.resume(returning: .closed) }
    }

    public func sendsOneAtATime(_ proto: ProbeProtocol) -> Bool { proto == .udp }

    // MARK: Probe

    public func probe(_ r: ProbeRequest) async -> ProbeOutcome {
        let key = SocketKey(flow: r.flow.id, family: r.destination.family, proto: r.flow.proto)
        let sock: FlowSocket
        do { sock = try flowSocket(key) } catch { return .failed("\(error)") }
        let timeout = UInt64(r.timeout.components.seconds) * 1_000_000_000
            + UInt64(r.timeout.components.attoseconds / 1_000_000_000)

        switch r.flow.proto {
        case .icmp:
            let packet = Packets.echoRequest(family: key.family, identifier: sock.port, sequence: r.sequence,
                                             payloadLength: r.payloadLength, flowSum: r.flow.flowSum)
            return await send(packet, request: r, fd: sock.fd, port: 0, key: .icmp(id: sock.port, seq: r.sequence),
                              wait: timeout, udp: nil)
        case .udp:
            switch await takeTurn(key, round: r.round, ttl: r.ttl) {
            case .closed: return .failed("stopped")
            case .skip: return .notProbed
            case .go: break
            }
            let wait = state.withLock { s in
                min(timeout, max(Self.udpMinWait, 4 * (s.sockets[key]?.recentMaxRTT ?? 0)))
            }
            var payload = Packets.udpPayload(length: Packets.udpPayloadLength(ttl: min(r.ttl, Packets.udpMaxTTL), round: r.round))
            payload.replaceSubrange(0..<3, with: LinuxErrorQueue.udpMarker(ttl: r.ttl, round: r.round))
            let outcome = await send(payload, request: r, fd: sock.fd, port: r.flow.udpPort,
                                     key: .udp(srcPort: sock.port, length: 0), wait: wait, udp: (r.ttl, r.round))
            endTurn(key, request: r, outcome: outcome)
            return outcome
        }
    }

    private func send(_ packet: [UInt8], request r: ProbeRequest, fd: Int32, port: UInt16, key: ProbeKey,
                      wait: UInt64, udp: (ttl: Int, round: Int)?) async -> ProbeOutcome {
        await withCheckedContinuation { (cont: CheckedContinuation<ProbeOutcome, Never>) in
            let (inserted, displaced): (Bool, Pending?) = state.withLock { s in
                if s.stopped { return (false, nil) }
                let old = s.pending.removeValue(forKey: key)
                s.pending[key] = Pending(destination: r.destination, sentAt: 0, deadline: .max, udp: udp, continuation: cont)
                return (true, old)
            }
            guard inserted else {
                cont.resume(returning: .failed("stopped"))
                return
            }
            displaced?.continuation.resume(returning: .timeout)

            let err: Int32 = sendLock.withLock { _ in
                var e = Self.setTTL(fd: fd, family: r.destination.family, ttl: r.ttl)
                guard e == 0 else { return e }
                for _ in 0..<3 {
                    let now = Platform.monotonicNanos()
                    state.withLock { s in
                        s.pending[key]?.sentAt = now
                        s.pending[key]?.deadline = now + wait
                    }
                    let n = Platform.withSockaddr(r.destination, port: port) { sa, len in
                        sendto(fd, packet, packet.count, 0, sa, len)
                    }
                    if n >= 0 { return 0 }
                    e = errno
                    // With IP_RECVERR, the ICMP error of an earlier probe comes back as the
                    // errno of the next send. Then this probe was not sent: send it again.
                    guard Self.queuedICMPErrors.contains(e) else { break }
                }
                return e
            }
            if err != 0 {
                let p = state.withLock { s in s.pending.removeValue(forKey: key) }
                p?.continuation.resume(returning: .failed(String(cString: strerror(err))))
            }
        }
    }

    private static let queuedICMPErrors: Set<Int32> = [EHOSTUNREACH, ENETUNREACH, ECONNREFUSED, EPROTO, EMSGSIZE]

    // MARK: UDP turns (one probe in flight for each flow socket)

    private func takeTurn(_ key: SocketKey, round: Int, ttl: Int) async -> Turn {
        await withCheckedContinuation { (cont: CheckedContinuation<Turn, Never>) in
            let now: Turn? = state.withLock { s in
                guard s.sockets[key] != nil else { return .closed }
                if s.sockets[key]!.busy {
                    s.sockets[key]!.waiters.append(Waiter(round: round, ttl: ttl, continuation: cont))
                    return nil
                }
                if let d = s.sockets[key]!.reached[round], ttl > d { return .skip }
                s.sockets[key]!.busy = true
                return .go
            }
            if let now { cont.resume(returning: now) }
        }
    }

    private func endTurn(_ key: SocketKey, request r: ProbeRequest, outcome: ProbeOutcome) {
        var resume: [(Waiter, Turn)] = []
        state.withLock { s in
            guard var f = s.sockets[key] else { return }
            if case let .reply(from, rtt, kind) = outcome {
                let ns = UInt64(rtt * 1_000_000)
                f.recentMaxRTT = max(ns, f.recentMaxRTT - f.recentMaxRTT / 16)
                if case .unreachable = kind, from == r.destination {
                    f.reached[r.round] = min(f.reached[r.round] ?? .max, r.ttl)
                    f.reached = f.reached.filter { $0.key > r.round - 4 }
                }
            }
            // Next probe: lowest round, then lowest TTL. Probes above the destination
            // TTL of their round are not sent.
            f.busy = false
            f.waiters.sort { ($0.round, $0.ttl) < ($1.round, $1.ttl) }
            while !f.waiters.isEmpty {
                let w = f.waiters.removeFirst()
                if let d = f.reached[w.round], w.ttl > d {
                    resume.append((w, .skip))
                } else {
                    f.busy = true
                    resume.append((w, .go))
                    break
                }
            }
            s.sockets[key] = f
        }
        for (w, t) in resume { w.continuation.resume(returning: t) }
    }

    // MARK: Sockets

    private func flowSocket(_ key: SocketKey) throws -> FlowSocket {
        try state.withLock { s in
            if let f = s.sockets[key] { return f }
            if s.stopped { throw SocketError(description: "stopped") }
            let v4 = key.family == .v4
            let proto: Int32 = key.proto == .udp ? 17 : (v4 ? 1 : 58)
            let fd = socket(v4 ? AF_INET : AF_INET6, Platform.sockDgram, proto)
            guard fd >= 0 else {
                let e = errno
                if key.proto == .icmp, e == EACCES || e == EPERM {
                    throw SocketError(description: "ICMP is not permitted for this user (net.ipv4.ping_group_range). Use UDP.")
                }
                throw SocketError(description: "\(key.proto.rawValue) socket: \(String(cString: strerror(e)))")
            }
            var on: Int32 = 1
            setsockopt(fd, v4 ? C.solIP : C.solIPv6, v4 ? C.ipRecvErr : C.ipv6RecvErr, &on, socklen_t(4))
            if key.proto == .icmp {
                var size: Int32 = 1 << 18
                setsockopt(fd, C.solSocket, C.soRcvBuf, &size, socklen_t(4))
            }
            let any: IPAddr = v4 ? .v4(0) : .v6(0, 0)
            let bound = Platform.withSockaddr(any, port: 0) { sa, len in bind(fd, sa, len) }
            guard bound == 0 else {
                let e = errno
                close(fd)
                throw SocketError(description: "bind: \(String(cString: strerror(e)))")
            }
            var ss = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            _ = withUnsafeMutablePointer(to: &ss) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            // sin_port and sin6_port are both at offset 2.
            let port = withUnsafeBytes(of: &ss) { UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
            let f = FlowSocket(fd: fd, port: port)
            s.sockets[key] = f
            return f
        }
    }

    private static func setTTL(fd: Int32, family: IPAddr.Family, ttl: Int) -> Int32 {
        var t = Int32(ttl)
        let r = family == .v4
            ? setsockopt(fd, C.solIP, C.ipTTL, &t, socklen_t(4))
            : setsockopt(fd, C.solIPv6, C.ipv6UnicastHops, &t, socklen_t(4))
        return r == 0 ? 0 : errno
    }

    // MARK: Receive

    private struct Buffers {
        var data = [UInt8](repeating: 0, count: 2048)
        var control = [UInt8](repeating: 0, count: 512)
    }

    private struct Received {
        var data: [UInt8]
        var name: IPAddr?
        var control: [UInt8]
        var time: UInt64
    }

    /// One poll of all sockets, then the timeout sweep. False when stopped.
    private func receiveStep(_ buffers: inout Buffers) -> Bool {
        let (socks, toClose): ([(fd: Int32, key: SocketKey, port: UInt16)]?, [Int32]) = state.withLock { s in
            defer { s.closing.removeAll() }
            return (s.stopped ? nil : s.sockets.map { ($0.value.fd, $0.key, $0.value.port) }, s.closing)
        }
        for fd in toClose { close(fd) }
        guard let socks else { return false }
        var fds = socks.map { pollfd(fd: $0.fd, events: C.pollIn, revents: 0) }
        _ = poll(&fds, nfds_t(fds.count), 20)
        for (i, p) in fds.enumerated() where p.revents != 0 {
            let s = socks[i]
            for m in Self.drain(s.fd, errorQueue: true, &buffers) { handleError(m, key: s.key, port: s.port) }
            if s.key.proto == .icmp {
                for m in Self.drain(s.fd, errorQueue: false, &buffers) { handleReply(m, family: s.key.family) }
            }
            // Clear a pending socket error, or poll reports POLLERR again at once.
            var err: Int32 = 0
            var len = socklen_t(4)
            getsockopt(s.fd, C.solSocket, C.soError, &err, &len)
        }
        sweepTimeouts()
        return true
    }

    private static func drain(_ fd: Int32, errorQueue: Bool, _ b: inout Buffers) -> [Received] {
        var out: [Received] = []
        for _ in 0..<256 {
            var from = sockaddr_storage()
            var controlLength = 0
            var nameLength = 0
            let n: Int = b.data.withUnsafeMutableBytes { dp in
                b.control.withUnsafeMutableBytes { cp in
                    withUnsafeMutablePointer(to: &from) { fp in
                        var iov = iovec(iov_base: dp.baseAddress, iov_len: dp.count)
                        return withUnsafeMutablePointer(to: &iov) { iovp in
                            var msg = msghdr()
                            msg.msg_name = UnsafeMutableRawPointer(fp)
                            msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                            msg.msg_iov = iovp
                            msg.msg_iovlen = 1
                            msg.msg_control = cp.baseAddress
                            msg.msg_controllen = .init(cp.count)
                            let r = recvmsg(fd, &msg, (errorQueue ? C.msgErrQueue : 0) | C.msgDontWait)
                            controlLength = Int(msg.msg_controllen)
                            nameLength = Int(msg.msg_namelen)
                            return r
                        }
                    }
                }
            }
            if n < 0 {
                // EAGAIN: empty. Other errors on the normal queue are a queued ICMP error
                // (now cleared): read again.
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EBADF || errorQueue { break }
                continue
            }
            let time = Platform.monotonicNanos()
            out.append(Received(data: Array(b.data[0..<n]), name: nameLength > 0 ? Platform.address(from: from) : nil,
                                control: Array(b.control[0..<min(controlLength, b.control.count)]), time: time))
        }
        return out
    }

    private func handleError(_ m: Received, key: SocketKey, port: UInt16) {
        guard let e = LinuxErrorQueue.extendedError(control: m.control, wordSize: MemoryLayout<Int>.size),
              let kind = e.kind, let offender = e.offender else { return }
        switch key.proto {
        case .icmp:
            guard let q = LinuxErrorQueue.quotedEcho(m.data) else {
                lateOrUnmatchedReplies.add(1, ordering: .relaxed)
                return
            }
            deliver(.icmp(id: q.id, seq: q.seq), from: offender, kind: kind, at: m.time, quotedDestination: m.name, udpQuote: nil)
        case .udp:
            deliver(.udp(srcPort: port, length: 0), from: offender, kind: kind, at: m.time, quotedDestination: m.name, udpQuote: m.data)
        }
    }

    private func handleReply(_ m: Received, family: IPAddr.Family) {
        guard let from = m.name, let msg = Packets.parse(m.data, family: family), msg.kind == .echoReply else { return }
        deliver(msg.key, from: from, kind: .echoReply, at: m.time, quotedDestination: nil, udpQuote: nil)
    }

    private func deliver(_ key: ProbeKey, from responder: IPAddr, kind: ICMPMessage.Kind, at time: UInt64,
                         quotedDestination: IPAddr?, udpQuote: [UInt8]?) {
        let match: Pending? = state.withLock { s in
            guard let p = s.pending[key], p.sentAt != 0 else { return nil }
            if kind == .echoReply, responder != p.destination { return nil }
            if let q = quotedDestination, q != p.destination { return nil }
            if let quote = udpQuote, let u = p.udp, !LinuxErrorQueue.udpMarkerMatches(quote, ttl: u.ttl, round: u.round) {
                return nil
            }
            return s.pending.removeValue(forKey: key)
        }
        guard let p = match else {
            lateOrUnmatchedReplies.add(1, ordering: .relaxed)
            return
        }
        let rtt = time > p.sentAt ? Double(time - p.sentAt) / 1_000_000 : 0
        p.continuation.resume(returning: .reply(from: responder, rttMs: rtt, kind: kind))
    }

    private func sweepTimeouts() {
        let now = Platform.monotonicNanos()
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
}
#endif
