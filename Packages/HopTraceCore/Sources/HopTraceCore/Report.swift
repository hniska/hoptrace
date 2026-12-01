import Foundation

/// Plain-text hop table (mtr style). Used by "Copy as text" and by the CLI.
public enum Report {
    public static func text(title: String, stats w: WindowStats, name: (IPAddr) -> String? = { _ in nil }) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out = "\(title)\n"
        if w.roundCount > 0 {
            out += "Window \(df.string(from: w.from)) – \(df.string(from: w.to)), \(w.roundCount) rounds\n"
        }
        func f(_ v: Double?) -> String { v.map { String(format: "%7.1f", $0) } ?? "      -" }
        func pad(_ s: String, _ n: Int) -> String { String(s.prefix(n)).padding(toLength: n, withPad: " ", startingAt: 0) }
        let header = " Hop  " + pad("Address", 18) + pad("Name", 34) + " Sent  Loss%    Avg    Min    Max    p95  Jitter\n"
        for (i, s) in w.sections.enumerated() {
            if w.sections.count > 1 {
                out += i == 0 ? "\nCurrent route (since \(df.string(from: s.firstSeen)))\n"
                              : "\nEarlier route (\(df.string(from: s.firstSeen)) – \(df.string(from: s.lastSeen)))\n"
            }
            out += header
            for row in s.rows {
                let addr = row.primary?.description ?? "*"
                let nm = row.primary.flatMap(name) ?? ""
                let st = row.stats
                out += String(format: "%4d  ", row.ttl) + pad(addr, 18) + pad(nm, 34)
                    + String(format: "%5d %6.1f", st.sent, st.lossPct)
                    + " \(f(st.avg)) \(f(st.min)) \(f(st.max)) \(f(st.p95)) \(f(st.jitter))\n"
                if row.responders.count > 1 {
                    let alt = row.responders.dropFirst().map { "\($0.ip) (\(Int(($0.share * 100).rounded())) %)" }.joined(separator: ", ")
                    out += "      also: \(alt)\n"
                }
            }
            for a in s.attribution { out += "! \(a.message) Confidence: \(a.confidence.rawValue).\n" }
            for h in s.hints { out += "i \(h.message)\n" }
        }
        if let mos = w.destination.mos { out += String(format: "\nEstimated MOS %.2f\n", mos) }
        return out
    }
}
