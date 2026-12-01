import Foundation

/// CSV export (RFC 4180: CRLF line ends, quotes only where needed).
public enum CSVExport {
    // MARK: Escaping

    /// Escapes one field. Quotes it when it holds a comma, a quote or a line break.
    public static func field(_ s: String) -> String {
        guard s.utf8.contains(where: { $0 == 0x2C || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D }) else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func line(_ fields: [String]) -> String { fields.map(field).joined(separator: ",") + "\r\n" }

    /// Number with a dot as decimal mark (independent of the locale). Empty for nil.
    static func num(_ v: Double?, _ digits: Int = 3) -> String { v.map { String(format: "%.\(digits)f", $0) } ?? "" }

    /// UTC time in ISO 8601 with milliseconds, for example `2026-05-01T12:00:00.250Z`.
    public static func iso8601(_ date: Date) -> String {
        let ms = Int((date.timeIntervalSince1970 * 1000).rounded(.down))
        let days = Int((Double(ms) / 86_400_000).rounded(.down))
        let msOfDay = ms - days * 86_400_000
        // Civil date from day count (H. Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", y, m, d, msOfDay / 3_600_000,
                      msOfDay / 60_000 % 60, msOfDay / 1000 % 60, msOfDay % 1000)
    }

    // MARK: Hop table

    public static let hopTableHeader = ["route_id", "ttl", "destination", "address", "hostname", "other_addresses",
                                        "sent", "received", "lost", "loss_pct", "cur_ms", "avg_ms", "min_ms", "max_ms",
                                        "p50_ms", "p95_ms", "stddev_ms", "jitter_ms"]

    /// One row per hop and route. `name` gives the reverse DNS name of an address, when known.
    public static func hopTable(_ w: WindowStats, name: (IPAddr) -> String? = { _ in nil }) -> String {
        var out = line(hopTableHeader)
        for section in w.sections {
            for row in section.rows {
                let s = row.stats
                let cur = s.current.flatMap { $0.status == .answered ? $0.rtt.map(Double.init) : nil }
                let others = row.responders.dropFirst().map { "\($0.ip) (\(Int(($0.share * 100).rounded())) %)" }.joined(separator: " ")
                out += line([String(row.routeID), String(row.ttl), row.isDestination ? "true" : "false",
                             row.primary?.description ?? "", row.primary.flatMap(name) ?? "", others,
                             String(s.sent), String(s.received), String(s.lost), num(s.lossPct, 2),
                             num(cur), num(s.avg), num(s.min), num(s.max), num(s.p50), num(s.p95), num(s.stdDev), num(s.jitter)])
            }
        }
        return out
    }

    // MARK: Samples

    public static let samplesHeader = ["time", "round", "route_id", "ttl", "destination", "address", "rtt_ms", "status"]

    /// Raw samples: one row per hop per round, including the destination.
    /// The text goes to `sink` in chunks of about 64 KB, so memory use stays small.
    /// `ttl` is empty for a destination that did not answer (its TTL is not known).
    public static func writeSamples(_ rounds: some Sequence<RoundRecord>, chunkSize: Int = 64 * 1024,
                                    to sink: (String) throws -> Void) rethrows {
        var buf = line(samplesHeader)
        buf.reserveCapacity(chunkSize + 512)
        func add(_ r: RoundRecord, _ time: String, ttl: Int?, dest: Bool, _ h: HopResult) {
            buf += time; buf += ","
            buf += String(r.index); buf += ","
            buf += String(r.routeID); buf += ","
            if let ttl { buf += String(ttl) }
            buf += dest ? ",true," : ",false,"
            if let ip = h.responder { buf += field(ip.description) }
            buf += ","
            if h.status == .answered, let rtt = h.rtt { buf += num(Double(rtt)) }
            buf += ","
            switch h.status {
            case .answered: buf += "answered"
            case .lost: buf += "lost"
            case .notProbed: buf += "not_probed"
            case .failed: buf += "failed"
            }
            buf += "\r\n"
        }
        for r in rounds {
            let time = iso8601(r.time)
            for (i, h) in r.hops.enumerated() {
                add(r, time, ttl: i + 1, dest: r.destinationTTL == i + 1, h)
            }
            if r.destinationTTL == nil { add(r, time, ttl: nil, dest: true, r.destination) }
            if buf.utf8.count >= chunkSize {
                try sink(buf)
                buf.removeAll(keepingCapacity: true)
            }
        }
        if !buf.isEmpty { try sink(buf) }
    }

    /// The samples as one string (for small inputs and tests).
    public static func samples(_ rounds: some Sequence<RoundRecord>) -> String {
        var s = ""
        writeSamples(rounds) { s += $0 }
        return s
    }

    /// Writes the samples to a file. Streams, so 48 hours of 1 s rounds need little memory.
    public static func writeSamples(_ rounds: some Sequence<RoundRecord>, to url: URL) throws {
        try Data().write(to: url)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try writeSamples(rounds) { try fh.write(contentsOf: Data($0.utf8)) }
    }

    /// Writes the hop table to a file.
    public static func writeHopTable(_ w: WindowStats, name: (IPAddr) -> String? = { _ in nil }, to url: URL) throws {
        try Data(hopTable(w, name: name).utf8).write(to: url, options: .atomic)
    }
}
