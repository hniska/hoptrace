#if os(macOS)
import Foundation

/// One line from the Windows agent (see `WindowsAgent` for the protocol).
public enum WindowsAgentLine: Equatable, Sendable {
    case info(pid: Int, psVersion: String, languageMode: String, cpu: String, osVersion: String)
    case probe(id: UInt32, status: String, from: String, rttMs: Double)
    case probeError(id: UInt32, message: String)
    case resolved(id: UInt32, addresses: [String])
    case resolveError(id: UInt32, message: String)
    case bye(reason: String, message: String)
    case log(String)
    /// A line that is not valid.
    case unknown(String)

    public init(_ raw: String) {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        let f = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let rest = f.count > 1 ? f[1] : ""
        func words(_ n: Int) -> [String] {
            rest.split(separator: " ", maxSplits: n - 1, omittingEmptySubsequences: false).map(String.init)
        }
        switch f[0] {
        case "I":
            let w = words(5)
            guard w.count == 5, let pid = Int(w[0]) else { self = .unknown(line); return }
            self = .info(pid: pid, psVersion: w[1], languageMode: w[2], cpu: w[3], osVersion: w[4])
        case "P":
            // Later versions can add fields at the end.
            let w = rest.split(separator: " ").map(String.init)
            guard w.count >= 4, let id = UInt32(w[0]), let rtt = Double(w[3]) else { self = .unknown(line); return }
            self = .probe(id: id, status: w[1], from: w[2], rttMs: rtt)
        case "PE", "RE":
            let w = words(2)
            guard let id = w.first.flatMap({ UInt32($0) }) else { self = .unknown(line); return }
            let m = w.count > 1 ? w[1] : ""
            self = f[0] == "PE" ? .probeError(id: id, message: m) : .resolveError(id: id, message: m)
        case "R":
            let w = words(2)
            guard let id = w.first.flatMap({ UInt32($0) }) else { self = .unknown(line); return }
            let list = w.count > 1 ? w[1].split(separator: ",").map(String.init) : []
            self = .resolved(id: id, addresses: list)
        case "B":
            let w = words(2)
            self = .bye(reason: w.first ?? "", message: w.count > 1 ? w[1] : "")
        case "L":
            self = .log(rest)
        default:
            self = .unknown(line)
        }
    }
}

/// The app side of a Windows agent: a `Prober` and a resolver. `TraceSession` runs on the
/// Mac, and each probe goes to the agent as one line. The agent measures the round-trip
/// time, so the time of the SSH link is not in the values.
public final class WindowsLink: Prober, @unchecked Sendable {
    /// Extra wait for a reply, for the time on the SSH link.
    public var linkMargin: Duration = .seconds(5)
    public var resolveTimeout: Duration = .seconds(15)

    enum Reply: Sendable {
        case line(WindowsAgentLine)
        case timedOut
        case closed
    }

    private let write: @Sendable (String) -> Void
    private let lock = NSLock()
    private var nextID: UInt32 = 1
    private var waiters: [UInt32: CheckedContinuation<Reply, Never>] = [:]
    private var isClosed = false

    /// `write` sends one line (without the line end) to the agent.
    public init(write: @escaping @Sendable (String) -> Void) {
        self.write = write
    }

    /// Sends a line that needs no reply (heartbeat, stop).
    public func send(_ line: String) {
        write(line)
    }

    /// Gives a reply line to the probe or resolve that waits for it.
    /// Returns false when the line is not a reply.
    @discardableResult
    public func deliver(_ line: WindowsAgentLine) -> Bool {
        let id: UInt32
        switch line {
        case .probe(let i, _, _, _), .probeError(let i, _), .resolved(let i, _), .resolveError(let i, _): id = i
        default: return false
        }
        resume(id, .line(line))
        return true
    }

    /// Ends all waits. Later requests end at once.
    public func close() {
        let all: [CheckedContinuation<Reply, Never>] = lock.withLock {
            isClosed = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for c in all { c.resume(returning: .closed) }
    }

    private func resume(_ id: UInt32, _ reply: Reply) {
        let c = lock.withLock { waiters.removeValue(forKey: id) }
        c?.resume(returning: reply)
    }

    private func request(_ make: (UInt32) -> String, wait: Duration) async -> Reply {
        await withCheckedContinuation { (c: CheckedContinuation<Reply, Never>) in
            let id: UInt32? = lock.withLock {
                guard !isClosed else { return nil }
                let id = nextID
                nextID = nextID == UInt32.max ? 1 : nextID + 1
                waiters[id] = c
                return id
            }
            guard let id else { c.resume(returning: .closed); return }
            Task { [weak self] in
                try? await Task.sleep(for: wait)
                self?.resume(id, .timedOut)
            }
            write(make(id))
        }
    }

    static let noReply = "no reply from the Windows agent"

    // MARK: Prober

    public func probe(_ r: ProbeRequest) async -> ProbeOutcome {
        guard r.flow.proto == .icmp else { return .failed("UDP is not available on Windows hosts. Use ICMP.") }
        let ms = max(1, Int(r.timeout.components.seconds * 1000 + r.timeout.components.attoseconds / 1_000_000_000_000_000))
        let size = min(max(r.payloadLength, 0), 1400)
        let reply = await request({ "P \($0) \(r.destination) \(r.ttl) \(ms) \(size)" }, wait: r.timeout + linkMargin)
        switch reply {
        case .line(.probe(_, let status, let from, let rtt)):
            return Self.outcome(status: status, from: from, rttMs: rtt)
        case .line(.probeError(_, let m)): return .failed(m)
        // The agent always replies, also for a lost probe ("TimedOut"). No reply means that
        // the SSH link stopped: nothing was measured, so it is not loss.
        case .timedOut: return .failed(Self.noReply)
        case .line: return .timeout
        case .closed: return .notProbed
        }
    }

    /// Converts an `IPStatus` name of .NET to a probe outcome.
    static func outcome(status: String, from: String, rttMs: Double) -> ProbeOutcome {
        let addr = IPAddr(from.split(separator: "%").first.map(String.init) ?? from)
        func reply(_ kind: ICMPMessage.Kind) -> ProbeOutcome {
            guard let addr else { return .timeout }
            return .reply(from: addr, rttMs: rttMs, kind: kind)
        }
        switch status {
        case "Success": return reply(.echoReply)
        case "TtlExpired", "TimeExceeded", "TtlReassemblyTimeExceeded": return reply(.timeExceeded)
        case "DestinationNetworkUnreachable": return reply(.unreachable(code: 0))
        case "DestinationHostUnreachable": return reply(.unreachable(code: 1))
        case "DestinationProtocolUnreachable": return reply(.unreachable(code: 2))
        case "DestinationPortUnreachable": return reply(.unreachable(code: 3))
        case "DestinationProhibited": return reply(.unreachable(code: 13))
        case "DestinationUnreachable", "DestinationScopeMismatch": return reply(.unreachable(code: 0))
        case "TimedOut": return .timeout
        default: return .failed("Windows ping: \(status)")
        }
    }

    // MARK: Resolver

    public struct ResolveError: Error, CustomStringConvertible {
        public var description: String
    }

    /// Resolves a host name on the Windows host.
    public func resolve(_ host: String, family: TargetConfig.AddressFamily, current: IPAddr?) async throws -> IPAddr {
        if let ip = IPAddr(host) { return ip }
        guard !host.isEmpty, host.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else {
            throw ResolveError(description: "the host name must be ASCII without spaces (use the punycode form)")
        }
        switch await request({ "R \($0) \(host)" }, wait: resolveTimeout) {
        case .line(.resolved(_, let list)):
            guard let ip = Resolver.choose(from: list.compactMap { IPAddr($0) }, family: family, current: current) else {
                throw ResolveError(description: "no \(family == .v6 ? "IPv6" : family == .v4 ? "IPv4" : "") address for \(host)")
            }
            return ip
        case .line(.resolveError(_, let m)): throw ResolveError(description: m)
        case .timedOut: throw ResolveError(description: "no reply from the Windows agent")
        case .closed, .line: throw ResolveError(description: "the run ended")
        }
    }
}
#endif
