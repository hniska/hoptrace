import HopTraceCore
import SwiftUI

struct HopTableView: View {
    let stats: WindowStats
    @Binding var selection: String?
    @Environment(AppModel.self) private var model

    /// Shared latency scale of the graph column.
    private var scaleMax: Double {
        let m = stats.sections.flatMap(\.rows).compactMap { $0.stats.p95 ?? $0.stats.max }.max() ?? 10
        let steps: [Double] = [5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000]
        return steps.first { $0 >= m * 1.1 } ?? m * 1.1
    }

    var body: some View {
        let scale = scaleMax
        let multiRoute = stats.sections.count > 1
        Table(of: HopRow.self, selection: $selection) {
            Group {
                TableColumn("Hop") { (row: HopRow) in
                    Text("\(row.ttl)").monospacedDigit()
                        .fontWeight(row.isDestination ? .semibold : .regular)
                }
                .width(min: 28, ideal: 34, max: 44)
                TableColumn("Address") { (row: HopRow) in addressView(row) }
                    .width(min: 100, ideal: 130)
                TableColumn("Name") { (row: HopRow) in
                    Text(row.primary.flatMap { model.names.name($0) } ?? "")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(row.primary.flatMap { model.names.cached($0) } ?? "")
                }
                .width(min: 80, ideal: 200)
                TableColumn("Avg") { (row: HopRow) in num(row.stats.avg, row) }.width(min: 40, ideal: 52)
                TableColumn("Min") { (row: HopRow) in num(row.stats.min, row, colored: false) }.width(min: 40, ideal: 52)
                TableColumn("Max") { (row: HopRow) in num(row.stats.max, row, colored: false) }.width(min: 40, ideal: 52)
            }
            Group {
                TableColumn("Cur") { (row: HopRow) in current(row) }.width(min: 40, ideal: 52)
                TableColumn("p95") { (row: HopRow) in num(row.stats.p95, row) }.width(min: 40, ideal: 52)
                TableColumn("Jitter") { (row: HopRow) in num(row.stats.jitter, row, colored: false) }.width(min: 40, ideal: 52)
                TableColumn("Loss %") { (row: HopRow) in lossView(row) }.width(min: 46, ideal: 56)
                TableColumn("Sent") { (row: HopRow) in
                    HStack(spacing: 2) {
                        Text("\(row.stats.sent)").monospacedDigit()
                        if row.stats.lowSample && row.stats.sent > 0 {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                                .help("Fewer than 30 probes: the values are not reliable.")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(row.stats.notProbed > 0 ? "\(row.stats.notProbed) probes skipped by the shared-hop budget (not counted as loss)" : "")
                }
                .width(min: 40, ideal: 56)
                TableColumn("Latency 0–\(Int(scale)) ms") { (row: HopRow) in
                    TraceGraphCell(row: row, scale: scale, settings: model.settings)
                }
                .width(min: 120, ideal: 220)
            }
        } rows: {
            ForEach(stats.sections) { section in
                if multiRoute {
                    Section {
                        ForEach(section.rows) { TableRow($0) }
                    } header: {
                        Text(sectionTitle(section))
                    }
                } else {
                    ForEach(section.rows) { TableRow($0) }
                }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
    }

    private func sectionTitle(_ s: RouteSection) -> String {
        let isCurrent = s.id == stats.sections.first?.id
        let span = "\(Fmt.time.string(from: s.firstSeen)) – \(Fmt.time.string(from: s.lastSeen))"
        return (isCurrent ? "Current route" : "Earlier route") + " · \(span) · \(s.roundCount) rounds"
    }

    @ViewBuilder private func addressView(_ row: HopRow) -> some View {
        if row.responders.isEmpty {
            Text("*").foregroundStyle(.secondary)
                .help("No answer at this TTL. Many routers do not answer traceroute probes.")
        } else if row.responders.count == 1 {
            Text(row.responders[0].ip.description).monospaced().lineLimit(1)
                .textSelection(.enabled)
        } else {
            let text = row.responders.map { "\($0.ip) (\(Int(($0.share * 100).rounded())) %)" }.joined(separator: "\n")
            HStack(spacing: 3) {
                Text(row.responders[0].ip.description).monospaced().lineLimit(1)
                Text("+\(row.responders.count - 1)")
                    .font(.caption2)
                    .padding(.horizontal, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.2)))
            }
            .help("Several routers answered at this TTL (load balancing):\n" + text)
        }
    }

    private func num(_ v: Double?, _ row: HopRow, colored: Bool = true) -> some View {
        Text(Fmt.ms(v))
            .monospacedDigit()
            .foregroundStyle(colored && v != nil ? model.settings.color(forLatency: v) : (v == nil ? .secondary : .primary))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func current(_ row: HopRow) -> some View {
        let c = row.stats.current
        let text: String
        var color: Color = .primary
        switch c?.status {
        case .answered?: text = Fmt.ms(c?.rtt.map(Double.init))
        case .lost?: text = "lost"; color = .red
        case .notProbed?: text = "skip"; color = .secondary
        case .failed?: text = "err"; color = .red
        case nil: text = "–"; color = .secondary
        }
        return Text(text).monospacedDigit().foregroundStyle(color).frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func lossView(_ row: HopRow) -> some View {
        let s = row.stats
        return Text(s.sent == 0 ? "–" : Fmt.pct(s.lossPct))
            .monospacedDigit()
            .fontWeight(s.lossPct > 0 ? .semibold : .regular)
            .foregroundStyle(s.sent == 0 ? .secondary : lossColor(s.lossPct))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(s.sent > 0 ? String(format: "%d of %d lost. 95 %% interval %.1f – %.1f %%", s.lost, s.sent, s.lossLowerPct, s.lossUpperPct) : "")
    }
}

/// PingPlotter-style trace graph: loss bar on the left, min–max line and average dot
/// on a latency scale that all rows share.
struct TraceGraphCell: View {
    let row: HopRow
    let scale: Double
    let settings: AppSettings

    var body: some View {
        Canvas { ctx, size in
            let lossW = min(36, size.width * 0.18)
            let gap: CGFloat = 6
            let midY = size.height / 2
            // Loss area.
            ctx.fill(Path(CGRect(x: 0, y: midY - 5, width: lossW, height: 10)), with: .color(.secondary.opacity(0.12)))
            if row.stats.lossPct > 0 {
                let w = max(1.5, lossW * CGFloat(min(row.stats.lossPct, 100) / 100))
                ctx.fill(Path(CGRect(x: 0, y: midY - 5, width: w, height: 10)), with: .color(.red))
            }
            // Latency area.
            let x0 = lossW + gap
            let width = size.width - x0 - 2
            func x(_ v: Double) -> CGFloat { x0 + CGFloat(min(v, scale) / scale) * width }
            ctx.stroke(Path { p in p.move(to: CGPoint(x: x0, y: midY)); p.addLine(to: CGPoint(x: x0 + width, y: midY)) },
                       with: .color(.secondary.opacity(0.15)), lineWidth: 1)
            guard let mn = row.stats.min, let mx = row.stats.max, let avg = row.stats.avg else { return }
            let lo = row.stats.p50.map { _ in mn } ?? mn
            ctx.stroke(Path { p in p.move(to: CGPoint(x: x(lo), y: midY)); p.addLine(to: CGPoint(x: x(mx), y: midY)) },
                       with: .color(.secondary.opacity(0.7)), lineWidth: 2)
            if let p95 = row.stats.p95 {
                ctx.stroke(Path { p in p.move(to: CGPoint(x: x(p95), y: midY - 4)); p.addLine(to: CGPoint(x: x(p95), y: midY + 4)) },
                           with: .color(.secondary), lineWidth: 1)
            }
            let r: CGFloat = 4
            ctx.fill(Path(ellipseIn: CGRect(x: x(avg) - r, y: midY - r, width: 2 * r, height: 2 * r)),
                     with: .color(settings.color(forLatency: avg)))
            if mx > scale {
                ctx.draw(Text("›").font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x0 + width - 2, y: midY - 6))
            }
        }
        .frame(height: 16)
        .help(String(format: "min %@ · avg %@ · p95 %@ · max %@ ms · loss %@ %%",
                     Fmt.ms(row.stats.min), Fmt.ms(row.stats.avg), Fmt.ms(row.stats.p95), Fmt.ms(row.stats.max), Fmt.pct(row.stats.lossPct)))
    }
}
