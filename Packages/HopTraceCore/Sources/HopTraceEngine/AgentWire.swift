#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// The stdio protocol between the Mac app and a remote `hoptrace-agent`.
///
/// The agent's stdout starts with the 8-byte magic value `HOPTRC01`. The app ignores all
/// bytes before it, because shell startup files can print text. The app's stream to the
/// agent (stdin) has no magic value. After that, all data is in frames:
/// `type u8 | length u32 little-endian | body`. A frame of an unknown type is skipped.
///
/// `round`, `routeChange` and `rawRound` bodies are binary; all other bodies are JSON.
///
/// `rawRound` comes from the Windows agent (`agent-windows`), which runs the rounds but does
/// not make the records: the app makes them with `RoundBuilder`. Body:
/// `header | index u32 | destination addr | count u8 | count × outcome`, with
/// addr = `length u8 (4 or 16) | bytes` and outcome = `tag u8` then: 0 timeout, 1 not probed,
/// 2 failed `length u16 | UTF-8`, 3 echo reply `addr | rtt f64 (ms)`, 4 time exceeded
/// `addr | rtt f64`, 5 unreachable `code u8 | addr | rtt f64`. Outcome i is for TTL i + 1.
public enum AgentWire {
    public static let magic: [UInt8] = Array("HOPTRC01".utf8)
    public static let maxFrameLength = 1 << 20
    public static let protocolVersion = 1

    public enum FrameType: UInt8, Sendable {
        case hello = 1, helloReply, config, configApplied, round, routeChange, event, gap
        case timeProbe, timeReply, ping, stop, bye, rawRound
    }

    public struct Frame: Equatable, Sendable {
        public var type: UInt8
        public var body: [UInt8]

        public init(type: UInt8, body: [UInt8]) {
            self.type = type
            self.body = body
        }
    }

    public static func encode(_ frame: Frame) -> [UInt8] {
        precondition(frame.body.count <= maxFrameLength)
        let n = UInt32(frame.body.count)
        return [frame.type, UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24)] + frame.body
    }

    public enum ReadError: Error, Equatable {
        case oversized(Int)
    }

    /// Incremental frame reader for a byte stream.
    public struct Reader: Sendable {
        private var buffer: [UInt8] = []
        private var start = 0
        private var synced: Bool

        /// `expectMagic`: skip all bytes until the magic value (the agent's stdout).
        public init(expectMagic: Bool) {
            synced = !expectMagic
        }

        /// True after the magic value was found (always true without `expectMagic`).
        public var foundMagic: Bool { synced }

        /// Adds bytes and returns the complete frames.
        public mutating func feed(_ bytes: some Sequence<UInt8>) throws -> [Frame] {
            buffer.append(contentsOf: bytes)
            if !synced {
                guard let r = AgentWire.find(magic, in: buffer, from: start) else {
                    // Keep only a tail that can still start the magic value.
                    start = max(start, buffer.count - (magic.count - 1))
                    compact()
                    return []
                }
                start = r + magic.count
                synced = true
            }
            var out: [Frame] = []
            while buffer.count - start >= 5 {
                let n = Int(buffer[start + 1]) | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3]) << 16 | Int(buffer[start + 4]) << 24
                guard n <= maxFrameLength else { throw ReadError.oversized(n) }
                guard buffer.count - start >= 5 + n else { break }
                out.append(Frame(type: buffer[start], body: Array(buffer[(start + 5)..<(start + 5 + n)])))
                start += 5 + n
            }
            compact()
            return out
        }

        private mutating func compact() {
            if start > 4096 || start == buffer.count {
                buffer.removeFirst(start)
                start = 0
            }
        }
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard hay.count >= needle.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }
}

// MARK: Messages

public struct AgentHello: Codable, Equatable, Sendable {
    /// Protocol versions that the app supports.
    public var versions: [Int]
    public init(versions: [Int] = [AgentWire.protocolVersion]) { self.versions = versions }
}

public struct AgentHelloReply: Codable, Equatable, Sendable {
    public var version: Int
    public var agentVersion: String
    public var runID: String
    public var os: String
    public var arch: String
    public var pid: Int32
    /// Unprivileged ICMP sockets are permitted (Linux: `ping_group_range`).
    public var icmpPermitted: Bool
    /// SHA-256 of the agent binary, calculated before the self-delete. Finds a damaged
    /// or wrong binary; it is not a security control.
    public var binarySHA256: String?

    public init(version: Int, agentVersion: String, runID: String, os: String, arch: String, pid: Int32,
                icmpPermitted: Bool, binarySHA256: String?) {
        self.version = version
        self.agentVersion = agentVersion
        self.runID = runID
        self.os = os
        self.arch = arch
        self.pid = pid
        self.icmpPermitted = icmpPermitted
        self.binarySHA256 = binarySHA256
    }
}

public struct AgentConfig: Codable, Equatable, Sendable {
    public var configVersion: Int
    public var targets: [TargetConfig]
    public var settings: EngineSettings

    public init(configVersion: Int, targets: [TargetConfig], settings: EngineSettings) {
        self.configVersion = configVersion
        self.targets = targets
        self.settings = settings
    }
}

public struct AgentConfigApplied: Codable, Equatable, Sendable {
    public var configVersion: Int
    /// Target id (UUID string) → error. Targets that are not here run.
    public var errors: [String: String]

    public init(configVersion: Int, errors: [String: String] = [:]) {
        self.configVersion = configVersion
        self.errors = errors
    }
}

public struct AgentEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case resolved, resolveFailed, sendError, warning
    }

    public var kind: Kind
    public var target: UUID?
    /// Address for `resolved`; message for the other kinds. Nil for `sendError` = sending works again.
    public var message: String?

    public init(kind: Kind, target: UUID?, message: String?) {
        self.kind = kind
        self.target = target
        self.message = message
    }
}

/// The agent dropped the frames with these sequence numbers (send queue full).
public struct AgentGap: Codable, Equatable, Sendable {
    public var first: UInt64
    public var last: UInt64

    public init(first: UInt64, last: UInt64) {
        self.first = first
        self.last = last
    }
}

public struct AgentTimeProbe: Codable, Equatable, Sendable {
    public var id: UInt32
    /// Unix seconds, app clock.
    public var appTime: Double

    public init(id: UInt32, appTime: Double) {
        self.id = id
        self.appTime = appTime
    }
}

public struct AgentTimeReply: Codable, Equatable, Sendable {
    public var id: UInt32
    public var appTime: Double
    /// Unix seconds, agent clock, when the agent read the probe.
    public var agentTime: Double

    public init(id: UInt32, appTime: Double, agentTime: Double) {
        self.id = id
        self.appTime = appTime
        self.agentTime = agentTime
    }
}

/// Heartbeat. Renews the lease. `deadline`: new remaining run time in seconds from now.
public struct AgentPing: Codable, Equatable, Sendable {
    public var deadline: Double?
    public init(deadline: Double? = nil) { self.deadline = deadline }
}

public struct AgentBye: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        /// The app sent `stop`.
        case stop
        /// No heartbeat for the lease time.
        case lease
        /// `--max-duration` ended.
        case deadline
        /// stdin closed.
        case stdinClosed
        case error
    }

    public var reason: Reason
    public var message: String?

    public init(reason: Reason, message: String? = nil) {
        self.reason = reason
        self.message = message
    }
}

/// The outcomes of one round, before the app makes the record (Windows agent).
public struct AgentRawRound: Equatable, Sendable {
    public var index: Int
    /// Agent clock.
    public var time: Date
    public var destination: IPAddr
    /// Index = TTL - 1.
    public var outcomes: [ProbeOutcome]

    public init(index: Int, time: Date, destination: IPAddr, outcomes: [ProbeOutcome]) {
        self.index = index
        self.time = time
        self.destination = destination
        self.outcomes = outcomes
    }
}

public enum AgentMessage: Sendable {
    case hello(AgentHello)
    case helloReply(AgentHelloReply)
    case config(AgentConfig)
    case configApplied(AgentConfigApplied)
    /// Sequence number, target id, round (its `time` is agent clock).
    case round(seq: UInt64, target: UUID, RoundRecord)
    case routeChange(seq: UInt64, target: UUID, RouteChange)
    case rawRound(seq: UInt64, target: UUID, AgentRawRound)
    case event(AgentEvent)
    case gap(AgentGap)
    case timeProbe(AgentTimeProbe)
    case timeReply(AgentTimeReply)
    case ping(AgentPing)
    case stop
    case bye(AgentBye)

    public enum DecodeError: Error, Equatable {
        case truncated
        case badBody(String)
    }

    public var frame: AgentWire.Frame {
        func json(_ t: AgentWire.FrameType, _ v: some Encodable) -> AgentWire.Frame {
            // Encoding of these plain structs cannot fail.
            AgentWire.Frame(type: t.rawValue, body: Array(try! JSONEncoder().encode(v)))
        }
        switch self {
        case .hello(let m): return json(.hello, m)
        case .helloReply(let m): return json(.helloReply, m)
        case .config(let m): return json(.config, m)
        case .configApplied(let m): return json(.configApplied, m)
        case .event(let m): return json(.event, m)
        case .gap(let m): return json(.gap, m)
        case .timeProbe(let m): return json(.timeProbe, m)
        case .timeReply(let m): return json(.timeReply, m)
        case .ping(let m): return json(.ping, m)
        case .stop: return AgentWire.Frame(type: AgentWire.FrameType.stop.rawValue, body: Array("{}".utf8))
        case .bye(let m): return json(.bye, m)
        case let .round(seq, target, r):
            var w = BinaryWriter()
            w.header(seq: seq, target: target, time: r.time)
            w.bytes(Array(RoundCodec.encode(r)))
            return AgentWire.Frame(type: AgentWire.FrameType.round.rawValue, body: w.out)
        case let .routeChange(seq, target, c):
            var w = BinaryWriter()
            w.header(seq: seq, target: target, time: c.time)
            w.u32(UInt32(truncatingIfNeeded: c.oldRouteID))
            w.u32(UInt32(truncatingIfNeeded: c.newRouteID))
            w.bytes([c.multipath ? 1 : 0])
            w.blob(Array(RoundCodec.encodeHops(c.oldHops)))
            w.blob(Array(RoundCodec.encodeHops(c.newHops)))
            return AgentWire.Frame(type: AgentWire.FrameType.routeChange.rawValue, body: w.out)
        case let .rawRound(seq, target, r):
            var w = BinaryWriter()
            w.header(seq: seq, target: target, time: r.time)
            w.u32(UInt32(truncatingIfNeeded: r.index))
            w.addr(r.destination)
            w.bytes([UInt8(min(r.outcomes.count, 255))])
            for o in r.outcomes.prefix(255) {
                switch o {
                case .timeout: w.bytes([0])
                case .notProbed: w.bytes([1])
                case .failed(let m):
                    let text = Array(m.utf8.prefix(1000))
                    w.bytes([2, UInt8(text.count & 0xff), UInt8(text.count >> 8)])
                    w.bytes(text)
                case let .reply(from, rtt, kind):
                    switch kind {
                    case .echoReply: w.bytes([3])
                    case .timeExceeded: w.bytes([4])
                    case .unreachable(let code): w.bytes([5, code])
                    }
                    w.addr(from)
                    w.u64(rtt.bitPattern)
                }
            }
            return AgentWire.Frame(type: AgentWire.FrameType.rawRound.rawValue, body: w.out)
        }
    }

    /// Decodes a frame. Nil for an unknown frame type (skip it).
    public init?(frame: AgentWire.Frame) throws {
        guard let type = AgentWire.FrameType(rawValue: frame.type) else { return nil }
        func json<T: Decodable>(_: T.Type) throws -> T {
            do { return try JSONDecoder().decode(T.self, from: Data(frame.body)) } catch {
                throw DecodeError.badBody("\(type): \(error)")
            }
        }
        switch type {
        case .hello: self = .hello(try json(AgentHello.self))
        case .helloReply: self = .helloReply(try json(AgentHelloReply.self))
        case .config: self = .config(try json(AgentConfig.self))
        case .configApplied: self = .configApplied(try json(AgentConfigApplied.self))
        case .event: self = .event(try json(AgentEvent.self))
        case .gap: self = .gap(try json(AgentGap.self))
        case .timeProbe: self = .timeProbe(try json(AgentTimeProbe.self))
        case .timeReply: self = .timeReply(try json(AgentTimeReply.self))
        case .ping: self = .ping(try json(AgentPing.self))
        case .stop: self = .stop
        case .bye: self = .bye(try json(AgentBye.self))
        case .round:
            var r = BinaryReader(frame.body)
            let (seq, target, time) = try r.header()
            let record: RoundRecord
            do { record = try RoundCodec.decode(Data(r.rest()), time: time) } catch {
                throw DecodeError.badBody("round: \(error)")
            }
            self = .round(seq: seq, target: target, record)
        case .routeChange:
            var r = BinaryReader(frame.body)
            let (seq, target, time) = try r.header()
            let old = Int(try r.u32()), new = Int(try r.u32())
            let multipath = try r.u8() != 0
            do {
                let oldHops = try RoundCodec.decodeHops(Data(try r.blob()))
                let newHops = try RoundCodec.decodeHops(Data(try r.blob()))
                self = .routeChange(seq: seq, target: target,
                                    RouteChange(time: time, oldRouteID: old, newRouteID: new, oldHops: oldHops,
                                                newHops: newHops, multipath: multipath))
            } catch let e as DecodeError {
                throw e
            } catch {
                throw DecodeError.badBody("routeChange: \(error)")
            }
        case .rawRound:
            var r = BinaryReader(frame.body)
            let (seq, target, time) = try r.header()
            let index = Int(try r.u32())
            let dest = try r.addr()
            let count = Int(try r.u8())
            var outcomes: [ProbeOutcome] = []
            outcomes.reserveCapacity(count)
            for _ in 0..<count {
                let tag = try r.u8()
                switch tag {
                case 0: outcomes.append(.timeout)
                case 1: outcomes.append(.notProbed)
                case 2:
                    let n = Int(try r.u8()) | Int(try r.u8()) << 8
                    outcomes.append(.failed(String(decoding: try r.take(n), as: UTF8.self)))
                case 3, 4, 5:
                    let kind: ICMPMessage.Kind = tag == 3 ? .echoReply : tag == 4 ? .timeExceeded : .unreachable(code: try r.u8())
                    let from = try r.addr()
                    let rtt = Double(bitPattern: try r.u64())
                    guard rtt.isFinite, rtt >= 0 else { throw DecodeError.badBody("rawRound: bad rtt") }
                    outcomes.append(.reply(from: from, rttMs: rtt, kind: kind))
                default: throw DecodeError.badBody("rawRound: unknown outcome \(tag)")
                }
            }
            self = .rawRound(seq: seq, target: target, AgentRawRound(index: index, time: time, destination: dest, outcomes: outcomes))
        }
    }
}

// MARK: Binary helpers (little-endian)

/// Binary frame header: `seq u64 | target UUID (16 bytes) | time f64 (Unix seconds)`.
private struct BinaryWriter {
    var out: [UInt8] = []

    mutating func header(seq: UInt64, target: UUID, time: Date) {
        u64(seq)
        withUnsafeBytes(of: target.uuid) { out.append(contentsOf: $0) }
        u64(time.timeIntervalSince1970.bitPattern)
    }

    mutating func u32(_ v: UInt32) { for i in 0..<4 { out.append(UInt8(v >> (8 * UInt32(i)) & 0xff)) } }
    mutating func u64(_ v: UInt64) { for i in 0..<8 { out.append(UInt8(v >> (8 * UInt64(i)) & 0xff)) } }
    mutating func bytes(_ b: [UInt8]) { out += b }
    mutating func blob(_ b: [UInt8]) {
        u32(UInt32(b.count))
        out += b
    }
    mutating func addr(_ a: IPAddr) {
        let b = a.bytes
        out.append(UInt8(b.count))
        out += b
    }
}

private struct BinaryReader {
    let data: [UInt8]
    var pos = 0

    init(_ data: [UInt8]) { self.data = data }

    mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, data.count - pos >= n else { throw AgentMessage.DecodeError.truncated }
        defer { pos += n }
        return data[pos..<(pos + n)]
    }

    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u32() throws -> UInt32 { try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func blob() throws -> [UInt8] { Array(try take(Int(try u32()))) }
    mutating func rest() -> [UInt8] { Array(data[pos...]) }
    mutating func addr() throws -> IPAddr {
        let n = Int(try u8())
        guard n == 4 || n == 16 else { throw AgentMessage.DecodeError.badBody("bad address length \(n)") }
        return IPAddr(bytes: try take(n))
    }

    mutating func header() throws -> (UInt64, UUID, Date) {
        let seq = try u64()
        let b = Array(try take(16))
        let id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        let time = Date(timeIntervalSince1970: Double(bitPattern: try u64()))
        return (seq, id, time)
    }
}
