#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// Compact binary encoding of rounds and route changes for the history database.
///
/// Round layout (version 1):
/// `version u8 | index u32 | routeID u32 | destTTL u8 (0 = none) | target addr |
///  destination hop | hop count u8 | hops…`
/// Address: `tag u8 (0 none, 4, 6) | 4 or 16 bytes`.
/// Hop: `flags u8 (bits 0–1 status, bit 2 unreachable, bit 3 has RTT) | addr | rtt f32 (if bit 3)`.
public enum RoundCodec {
    static let version: UInt8 = 1

    public enum DecodeError: Error { case truncated, badVersion, badValue }

    public static func encode(_ r: RoundRecord) -> Data {
        var w = Writer()
        w.u8(version)
        w.u32(UInt32(truncatingIfNeeded: r.index))
        w.u32(UInt32(truncatingIfNeeded: r.routeID))
        w.u8(UInt8(clamping: r.destinationTTL ?? 0))
        w.addr(r.target)
        w.hop(r.destination)
        let hops = r.hops.prefix(255)
        w.u8(UInt8(hops.count))
        for h in hops { w.hop(h) }
        return w.data
    }

    public static func decode(_ data: Data, time: Date) throws -> RoundRecord {
        var rd = Reader(data: data)
        guard try rd.u8() == version else { throw DecodeError.badVersion }
        let index = Int(try rd.u32())
        let route = Int(try rd.u32())
        let ttl = try rd.u8()
        guard let target = try rd.addr() else { throw DecodeError.badValue }
        let dest = try rd.hop()
        let n = Int(try rd.u8())
        var hops: [HopResult] = []
        hops.reserveCapacity(n)
        for _ in 0..<n { hops.append(try rd.hop()) }
        return RoundRecord(index: index, time: time, hops: hops, destination: dest,
                           destinationTTL: ttl == 0 ? nil : Int(ttl), routeID: route, target: target)
    }

    /// Hop list of a route (nil = no answer at that TTL).
    public static func encodeHops(_ hops: [IPAddr?]) -> Data {
        var w = Writer()
        w.u8(UInt8(clamping: hops.count))
        for h in hops.prefix(255) { w.addr(h) }
        return w.data
    }

    public static func decodeHops(_ data: Data) throws -> [IPAddr?] {
        var rd = Reader(data: data)
        let n = Int(try rd.u8())
        return try (0..<n).map { _ in try rd.addr() }
    }

    // MARK: Writer / reader

    struct Writer {
        var data = Data()
        mutating func u8(_ v: UInt8) { data.append(v) }
        mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        mutating func f32(_ v: Float) { u32(v.bitPattern) }
        mutating func addr(_ a: IPAddr?) {
            guard let a else { u8(0); return }
            u8(a.family == .v4 ? 4 : 6)
            data.append(contentsOf: a.bytes)
        }
        mutating func hop(_ h: HopResult) {
            var flags = h.status.rawValue & 0x3
            if h.unreachable { flags |= 0x4 }
            if h.rtt != nil { flags |= 0x8 }
            u8(flags)
            addr(h.responder)
            if let rtt = h.rtt { f32(rtt) }
        }
    }

    struct Reader {
        let data: Data
        var pos: Int

        init(data: Data) {
            self.data = data
            self.pos = data.startIndex
        }

        mutating func take(_ n: Int) throws -> Data.SubSequence {
            guard pos + n <= data.endIndex else { throw DecodeError.truncated }
            defer { pos += n }
            return data[pos..<pos + n]
        }
        mutating func u8() throws -> UInt8 { try take(1).first! }
        mutating func u32() throws -> UInt32 {
            let b = try take(4)
            var v: UInt32 = 0
            for (i, x) in b.enumerated() { v |= UInt32(x) << (8 * UInt32(i)) }
            return v
        }
        mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
        mutating func addr() throws -> IPAddr? {
            switch try u8() {
            case 0: return nil
            case 4: return IPAddr(bytes: try take(4))
            case 6: return IPAddr(bytes: try take(16))
            default: throw DecodeError.badValue
            }
        }
        mutating func hop() throws -> HopResult {
            let flags = try u8()
            guard let status = HopStatus(rawValue: flags & 0x3) else { throw DecodeError.badValue }
            let responder = try addr()
            let rtt = flags & 0x8 != 0 ? try f32() : nil
            return HopResult(status: status, responder: responder, rtt: rtt, unreachable: flags & 0x4 != 0)
        }
    }
}
