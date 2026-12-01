import Charts
import HopTraceCore
import SwiftUI

struct TimelinePane: View {
    let detail: DetailModel
    let routeChanges: [RouteChange]
    let settings: AppSettings

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Timeline").font(.headline)
                Text("Drag to set a focus period · double-click to clear")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if detail.frozenAt != nil {
                    Label("Frozen", systemImage: "pause.circle").font(.caption).foregroundStyle(.orange)
                }
            }
            LatencyChart(title: "Destination", buckets: detail.destination, from: detail.from, to: detail.to,
                         routeChanges: routeChanges, focus: detail.focus, settings: settings) { detail.focus = $0 }
            if let title = detail.hopTitle {
                LatencyChart(title: title, buckets: detail.hop, from: detail.from, to: detail.to,
                             routeChanges: routeChanges, focus: detail.focus, settings: settings) { detail.focus = $0 }
            } else {
                Text("Select a hop in the table to show its timeline here.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

struct LatencyChart: View {
    let title: String
    let buckets: [Stats.Bucket]
    let from: Date
    let to: Date
    let routeChanges: [RouteChange]
    let focus: ClosedRange<Date>?
    let settings: AppSettings
    let onFocus: (ClosedRange<Date>?) -> Void

    @State private var dragStart: Date?
    @State private var dragEnd: Date?
    @State private var hover: Date?

    private struct Point: Identifiable {
        var id: Date { bucket.start }
        var bucket: Stats.Bucket
        var segment: Int
        var mid: Date { bucket.start.addingTimeInterval(bucket.end.timeIntervalSince(bucket.start) / 2) }
    }

    private var points: [Point] {
        var seg = 0
        var out: [Point] = []
        for b in buckets {
            if b.avg == nil { seg += 1; continue }
            out.append(Point(bucket: b, segment: seg))
        }
        return out
    }

    private var yMax: Double {
        let m = buckets.compactMap(\.max).max() ?? 10
        return max(1, m * 1.1)
    }

    var body: some View {
        let pts = points
        let ymax = yMax
        let visibleChanges = routeChanges.filter { $0.time >= from && $0.time <= to }
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                if let h = hover, let b = buckets.first(where: { $0.start <= h && h < $0.end }) {
                    Text(hoverText(b)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Chart {
                if let f = selection ?? focus {
                    RectangleMark(xStart: .value("From", f.lowerBound), xEnd: .value("To", f.upperBound))
                        .foregroundStyle(Color.accentColor.opacity(0.15))
                }
                ForEach(pts) { p in
                    RectangleMark(xStart: .value("Start", p.bucket.start), xEnd: .value("End", p.bucket.end),
                                  yStart: .value("Min", p.bucket.min ?? 0), yEnd: .value("Max", p.bucket.max ?? 0))
                        .foregroundStyle(Color.secondary.opacity(0.25))
                }
                ForEach(pts) { p in
                    LineMark(x: .value("Time", p.mid), y: .value("Avg", p.bucket.avg ?? 0), series: .value("Segment", p.segment))
                        .foregroundStyle(settings.color(forLatency: p.bucket.avg).opacity(0.9))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                        .interpolationMethod(.linear)
                }
                ForEach(buckets.filter { $0.lost > 0 }) { b in
                    RectangleMark(xStart: .value("Start", b.start), xEnd: .value("End", b.end),
                                  yStart: .value("LossBase", ymax * (1 - 0.25 * b.lossPct / 100)), yEnd: .value("LossTop", ymax))
                        .foregroundStyle(.red.opacity(0.85))
                }
                ForEach(visibleChanges) { c in
                    RuleMark(x: .value("Route change", c.time))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                if let h = hover {
                    RuleMark(x: .value("Hover", h)).foregroundStyle(.secondary.opacity(0.5))
                }
            }
            .chartXScale(domain: from...to)
            .chartYScale(domain: 0...ymax)
            .chartYAxis {
                AxisMarks(position: .leading) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text("\(Fmt.ms(d)) ms").font(.caption2) } }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 8)) { v in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute().second())
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { v in
                                    guard let plot = proxy.plotFrame.map({ geo[$0] }) else { return }
                                    let a = proxy.value(atX: v.startLocation.x - plot.minX, as: Date.self)
                                    let b = proxy.value(atX: v.location.x - plot.minX, as: Date.self)
                                    dragStart = a
                                    dragEnd = b
                                }
                                .onEnded { _ in
                                    if let s = selection, s.upperBound.timeIntervalSince(s.lowerBound) > 0.5 { onFocus(s) }
                                    dragStart = nil
                                    dragEnd = nil
                                }
                        )
                        .onTapGesture(count: 2) { onFocus(nil) }
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                guard let plot = proxy.plotFrame.map({ geo[$0] }) else { return }
                                hover = proxy.value(atX: loc.x - plot.minX, as: Date.self)
                            case .ended:
                                hover = nil
                            }
                        }
                }
            }
            .frame(minHeight: 90)
        }
    }

    private var selection: ClosedRange<Date>? {
        guard let a = dragStart, let b = dragEnd else { return nil }
        let lo = max(min(a, b), from), hi = min(max(a, b), to)
        return lo <= hi ? lo...hi : nil
    }

    private func hoverText(_ b: Stats.Bucket) -> String {
        let t = Fmt.time.string(from: b.start)
        guard b.sent > 0 else { return "\(t)  no data" }
        return "\(t)  avg \(Fmt.ms(b.avg))  min \(Fmt.ms(b.min))  max \(Fmt.ms(b.max)) ms  loss \(Fmt.pct(b.lossPct)) %  (\(b.sent))"
    }
}
