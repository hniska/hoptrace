import Charts
import HopTraceCore
import SwiftUI

struct TimelinePane: View {
    let target: TargetModel
    let detail: DetailModel
    let settings: AppSettings
    /// Targets of the same group. When not empty, the pane shows their destination graphs.
    var compare: [TargetModel] = []
    @Environment(AppModel.self) private var model
    @State private var showDatePicker = false
    @State private var pickedDate = Date()
    @State private var commentDraft: CommentDraft?
    @State private var showComments = false

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            Divider()
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(compare) { t in
                        CompareRow(target: t, main: detail, isMain: t.id == target.id, settings: settings)
                    }
                    ForEach(compare.isEmpty ? detail.series : []) { s in
                        LatencyChart(title: title(s), kind: s.kind, buckets: s.buckets, from: detail.from, to: detail.to,
                                     routeChanges: detail.routeChanges, focus: detail.focus, settings: settings,
                                     onFocus: { detail.focus = $0 }, onPoint: { detail.focus(around: $0) },
                                     onPin: s.address.map { ip in { model.toggleTimelineHop(target.id, ip) } },
                                     comments: model.comments(for: target.id, from: detail.from, to: detail.to),
                                     onAddComment: { commentDraft = CommentDraft(time: $0) },
                                     onEditComment: { commentDraft = CommentDraft(editing: $0) })
                    }
                    if compare.isEmpty, !detail.series.contains(where: { $0.kind != .destination }) {
                        Text("Double-click a hop in the table to add its timeline graph here.")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .sheet(item: $commentDraft) { draft in
            CommentEditor(draft: draft) { text in
                if let id = draft.id { model.editComment(id, text: text) } else { model.addComment(target: target.id, time: draft.time, text: text) }
            } onDelete: {
                if let id = draft.id { model.deleteComment(id) }
            }
        }
    }

    private func title(_ s: TimelineSeries) -> String {
        let name = s.address.flatMap { model.names.name($0) }
        let addr = s.address?.description ?? "*"
        let who = name.map { "\($0) (\(addr))" } ?? addr
        switch s.kind {
        case .destination: return "Destination · \(who)"
        case .pinned, .selected: return (s.ttl.map { "Hop \($0) · " } ?? "") + who
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Timeline").font(.headline)
            Text("Click: focus here · drag: focus period")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if detail.loading { ProgressView().controlSize(.small) }
            if detail.fromDatabase {
                Label("Database", systemImage: "cylinder.split.1x2")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("This window is older than the data in memory. It comes from the database.")
            }
            Button { showComments = true } label: {
                Label("Comments", systemImage: "text.bubble")
            }
            .help("Show the comments of this target")
            .popover(isPresented: $showComments, arrowEdge: .bottom) { commentsPopover }
            ControlGroup {
                Button {
                    detail.goBack(limit: settings.historySeconds)
                } label: { Image(systemName: "chevron.left") }
                    .help("Go back in time")
                Button {
                    pickedDate = detail.frozenAt ?? Date()
                    showDatePicker = true
                } label: {
                    Text(rangeText).monospacedDigit().frame(minWidth: 150)
                }
                .help("Go to a date and time")
                .popover(isPresented: $showDatePicker, arrowEdge: .bottom) { datePopover }
                Button {
                    detail.goForward()
                } label: { Image(systemName: "chevron.right") }
                    .disabled(detail.isLive)
                    .help("Go forward in time")
            }
            .controlGroupStyle(.navigation)
            .fixedSize()
            Button {
                detail.show(endingAt: detail.isLive ? Date() : nil)
            } label: {
                Label(detail.isLive ? "Live" : "Go Live", systemImage: detail.isLive ? "dot.radiowaves.left.and.right" : "play.fill")
                    .foregroundStyle(detail.isLive ? .green : .primary)
            }
            .help(detail.isLive ? "The view follows new data. Click to stop scrolling (probing continues)." : "Follow live data again")
        }
    }

    private var rangeText: String {
        let f = DateFormatter()
        let sameDay = Calendar.current.isDateInToday(detail.from) && Calendar.current.isDateInToday(detail.to)
        f.dateFormat = sameDay ? "HH:mm:ss" : "d MMM HH:mm"
        return "\(f.string(from: detail.from)) – \(detail.isLive ? "now" : f.string(from: detail.to))"
    }

    private var commentsPopover: some View {
        let list = model.comments(for: target.id)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Comments").font(.headline)
            if list.isEmpty {
                Text("No comments. Right-click a graph and choose \"Add Comment Here…\".")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(list) { c in
                            Button { goTo(c) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(c.time.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(c.text).lineLimit(2).multilineTextAlignment(.leading)
                                    if let a = c.author { Text("· \(a)").font(.caption).foregroundStyle(.secondary) }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding()
        .frame(width: 380)
    }

    /// Shows the window with the comment in the middle, and focuses the comment.
    private func goTo(_ c: TimelineComment) {
        detail.show(endingAt: c.time.addingTimeInterval(detail.range.seconds / 2))
        detail.focus(around: c.time)
        showComments = false
    }

    private var datePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Show the window that ends at").font(.headline)
            DatePicker("End", selection: $pickedDate,
                       in: Date().addingTimeInterval(-settings.historySeconds)...Date(),
                       displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
                .labelsHidden()
            HStack {
                Button("Now") { detail.show(endingAt: nil); showDatePicker = false }
                Spacer()
                Button("Go") { detail.show(endingAt: pickedDate); showDatePicker = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 300)
    }
}

struct LatencyChart: View {
    let title: String
    let kind: TimelineSeries.Kind
    let buckets: [Stats.Bucket]
    let from: Date
    let to: Date
    let routeChanges: [RouteChange]
    let focus: ClosedRange<Date>?
    let settings: AppSettings
    let onFocus: (ClosedRange<Date>?) -> Void
    let onPoint: (Date) -> Void
    let onPin: (() -> Void)?
    /// Comments in the shown window, drawn as purple markers.
    var comments: [TimelineComment] = []
    /// Right-click menu "Add Comment Here…" (time under the pointer).
    var onAddComment: ((Date) -> Void)?
    var onEditComment: ((TimelineComment) -> Void)?

    @State private var dragStart: Date?
    @State private var dragEnd: Date?
    @State private var hover: Date?
    @State private var hoverComment: TimelineComment?

    /// Loss bars reach the full height at this loss.
    private let lossScalePct = 30.0

    private struct Point: Identifiable {
        var id: Date { bucket.start }
        var bucket: Stats.Bucket
        var segment: Int
        var mid: Date { bucket.start.addingTimeInterval(bucket.end.timeIntervalSince(bucket.start) / 2) }
    }

    private struct Zone: Identifiable {
        var id: Double { lo }
        var lo: Double
        var hi: Double
        var color: Color
    }

    /// Points of the average line. The line breaks only where two or more buckets
    /// have no answer (a single empty bucket is normal timing jitter of the rounds).
    private var points: [Point] {
        var seg = 0, empty = 0
        var out: [Point] = []
        for b in buckets {
            if b.avg == nil {
                empty += 1
                if empty == 2 { seg += 1 }
                continue
            }
            empty = 0
            out.append(Point(bucket: b, segment: seg))
        }
        return out
    }

    /// Y scale: the avg values set the scale, so one spike does not flatten the graph.
    private var yMax: Double {
        let avgs = buckets.compactMap(\.avg).sorted()
        guard !avgs.isEmpty else { return 10 }
        let high = avgs[min(avgs.count - 1, Int(Double(avgs.count) * 0.98))]
        let m = max(high * 1.5, avgs.last! * 1.1)
        let steps: [Double] = [1, 2, 5, 10, 20, 30, 50, 75, 100, 150, 200, 300, 500, 1000, 2000, 5000]
        return steps.first { $0 >= m } ?? m
    }

    private func zones(_ ymax: Double) -> [Zone] {
        [Zone(lo: 0, hi: min(settings.goodMs, ymax), color: .green),
         Zone(lo: min(settings.goodMs, ymax), hi: min(settings.warnMs, ymax), color: .yellow),
         Zone(lo: min(settings.warnMs, ymax), hi: ymax, color: .red)].filter { $0.hi > $0.lo }
    }

    var body: some View {
        let pts = points
        let ymax = yMax
        let visibleChanges = routeChanges.filter { $0.time >= from && $0.time <= to }
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title).font(.callout.weight(.semibold)).lineLimit(1)
                if let onPin, kind != .destination {
                    Button(action: onPin) {
                        Image(systemName: kind == .pinned ? "xmark.circle.fill" : "pin.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(kind == .pinned ? "Remove this timeline graph" : "Keep this timeline graph")
                }
                Spacer()
                if let c = hoverComment {
                    Label(c.text, systemImage: "text.bubble.fill").font(.caption).foregroundStyle(.purple).lineLimit(1)
                } else if let h = hover, let b = buckets.first(where: { $0.start <= h && h < $0.end }) {
                    Text(hoverText(b)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text(summary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Chart {
                ForEach(zones(ymax)) { z in
                    RectangleMark(xStart: .value("From", from), xEnd: .value("To", to),
                                  yStart: .value("Lo", z.lo), yEnd: .value("Hi", z.hi))
                        .foregroundStyle(z.color.opacity(z.color == .red ? 0.07 : 0.11))
                }
                if let f = selection ?? focus {
                    RectangleMark(xStart: .value("From", max(f.lowerBound, from)), xEnd: .value("To", min(f.upperBound, to)))
                        .foregroundStyle(Color.accentColor.opacity(0.18))
                }
                ForEach(pts) { p in
                    RectangleMark(xStart: .value("Start", p.bucket.start), xEnd: .value("End", p.bucket.end),
                                  yStart: .value("Min", min(p.bucket.min ?? 0, ymax)), yEnd: .value("Max", min(p.bucket.max ?? 0, ymax)))
                        .foregroundStyle(Color.primary.opacity(0.14))
                }
                ForEach(pts) { p in
                    LineMark(x: .value("Time", p.mid), y: .value("Avg", min(p.bucket.avg ?? 0, ymax)), series: .value("Segment", p.segment))
                        .foregroundStyle(Color.primary.opacity(0.85))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.linear)
                }
                ForEach(buckets.filter { $0.lost > 0 }) { b in
                    RectangleMark(xStart: .value("Start", b.start), xEnd: .value("End", b.end),
                                  yStart: .value("LossBase", 0), yEnd: .value("LossTop", ymax * min(1, b.lossPct / lossScalePct)))
                        .foregroundStyle(Color.red.opacity(0.8))
                }
                ForEach(visibleChanges) { c in
                    RuleMark(x: .value("Route change", c.time))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                }
                ForEach(comments) { c in
                    RuleMark(x: .value("Comment", c.time))
                        .foregroundStyle(Color.purple.opacity(0.85))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                        .annotation(position: .top, spacing: 0) {
                            Image(systemName: "text.bubble.fill").font(.system(size: 10)).foregroundStyle(.purple)
                        }
                }
                if let h = hover {
                    RuleMark(x: .value("Hover", h)).foregroundStyle(Color.primary.opacity(0.35))
                }
            }
            .chartXScale(domain: from...to)
            .chartYScale(domain: 0...ymax)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.12))
                    AxisValueLabel {
                        if let d = v.as(Double.self) {
                            Text("\(Int(d))").font(.caption2.monospacedDigit()).frame(width: 30, alignment: .trailing)
                        }
                    }
                }
                AxisMarks(position: .trailing, values: [0, ymax / 2, ymax]) { v in
                    AxisValueLabel {
                        if let d = v.as(Double.self) {
                            Text("\(Int((d / ymax * lossScalePct).rounded())) %").font(.caption2.monospacedDigit()).foregroundStyle(.red)
                                .frame(width: 30, alignment: .leading)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 8)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.12))
                    AxisTick()
                    AxisValueLabel(format: to.timeIntervalSince(from) > 86400 ? .dateTime.day().month().hour().minute() : .dateTime.hour().minute())
                }
            }
            .chartPlotStyle { $0.border(Color.primary.opacity(0.15), width: 1) }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { v in
                                    guard let plot = proxy.plotFrame.map({ geo[$0] }) else { return }
                                    dragStart = proxy.value(atX: v.startLocation.x - plot.minX, as: Date.self)
                                    dragEnd = proxy.value(atX: v.location.x - plot.minX, as: Date.self)
                                }
                                .onEnded { _ in
                                    if let s = selection, s.upperBound.timeIntervalSince(s.lowerBound) > 0.5 { onFocus(s) }
                                    dragStart = nil
                                    dragEnd = nil
                                }
                                .exclusively(before: SpatialTapGesture().onEnded { v in
                                    guard let plot = proxy.plotFrame.map({ geo[$0] }) else { return }
                                    if let c = comment(atX: v.location.x - plot.minX, proxy) { onEditComment?(c); return }
                                    guard let d = proxy.value(atX: v.location.x - plot.minX, as: Date.self) else { return }
                                    onPoint(d)
                                })
                        )
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                guard let plot = proxy.plotFrame.map({ geo[$0] }) else { return }
                                hover = proxy.value(atX: loc.x - plot.minX, as: Date.self)
                                hoverComment = comment(atX: loc.x - plot.minX, proxy)
                            case .ended:
                                hover = nil
                                hoverComment = nil
                            }
                        }
                        .help(hoverComment?.text ?? "")
                        .contextMenu {
                            if let onAddComment, let h = hover {
                                Button("Add Comment Here…") { onAddComment(h) }
                            }
                        }
                }
            }
            .frame(height: kind == .destination ? 130 : 100)
        }
    }

    /// The comment marker within 6 points of `x` (plot coordinates), if any.
    private func comment(atX x: CGFloat, _ proxy: ChartProxy) -> TimelineComment? {
        comments.compactMap { c in proxy.position(forX: c.time).map { (c, abs($0 - x)) } }
            .filter { $0.1 <= 6 }.min { $0.1 < $1.1 }?.0
    }

    private var selection: ClosedRange<Date>? {
        guard let a = dragStart, let b = dragEnd else { return nil }
        let lo = max(min(a, b), from), hi = min(max(a, b), to)
        return lo <= hi ? lo...hi : nil
    }

    private var summary: String {
        let sent = buckets.reduce(0) { $0 + $1.sent }
        guard sent > 0 else { return "no data" }
        let lost = buckets.reduce(0) { $0 + $1.lost }
        let answered = buckets.filter { $0.avg != nil }
        let avg = answered.reduce(0.0) { $0 + $1.avg! * Double($1.sent - $1.lost) } / Double(max(1, sent - lost))
        return "avg \(Fmt.ms(answered.isEmpty ? nil : avg)) ms · loss \(Fmt.pct(Double(lost) / Double(sent) * 100)) % · ms (left), loss (right)"
    }

    private func hoverText(_ b: Stats.Bucket) -> String {
        let t = Fmt.time.string(from: b.start)
        guard b.sent > 0 else { return "\(t)  no data" }
        return "\(t)  avg \(Fmt.ms(b.avg))  min \(Fmt.ms(b.min))  max \(Fmt.ms(b.max)) ms  loss \(Fmt.pct(b.lossPct)) %  (\(b.sent))"
    }
}

/// Data of the comment sheet: a new comment (id nil) or an existing one.
struct CommentDraft: Identifiable {
    var id: UUID?
    var time: Date
    var text = ""

    init(time: Date) { self.time = time }
    init(editing c: TimelineComment) { id = c.id; time = c.time; text = c.text }
}

/// Sheet to add, edit or delete one comment.
struct CommentEditor: View {
    let draft: CommentDraft
    let onSave: (String) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.id == nil ? "Add Comment" : "Edit Comment").font(.headline)
            Text(draft.time.formatted(date: .abbreviated, time: .standard))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            TextField("Comment", text: $text, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                if draft.id != nil {
                    Button("Delete", role: .destructive) { onDelete(); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(width: 360)
        .onAppear { text = draft.text }
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        onSave(t)
        dismiss()
    }
}

/// Destination graph of one target in the compare view. The time range is the range of
/// the main detail model, so all graphs share one time axis.
struct CompareRow: View {
    let target: TargetModel
    let main: DetailModel
    let isMain: Bool
    let settings: AppSettings
    @Environment(AppModel.self) private var model
    /// Own data of a target that is not the main target.
    @State private var own = DetailModel()

    private var detail: DetailModel { isMain ? main : own }

    var body: some View {
        let series = detail.series.first { $0.kind == .destination }
        let who = target.sourceName ?? "This Mac"
        let addr = series?.address?.description ?? target.address?.description ?? target.config.host
        let active = target.config.sourceID.map { id in model.sources.first { $0.id == id }?.active ?? false }
        Group {
            if CompareRule.shows(isMain: isMain, sourceActive: active, buckets: series?.buckets ?? []) {
                LatencyChart(title: "\(who) · \(addr)", kind: .destination, buckets: series?.buckets ?? [],
                             from: main.from, to: main.to, routeChanges: detail.routeChanges, focus: main.focus,
                             settings: settings, onFocus: { main.focus = $0 }, onPoint: { main.focus(around: $0) }, onPin: nil)
            } else {
                // Hidden, but it stays in the view so that it loads its data when the range changes.
                Color.clear.frame(height: 0)
            }
        }
        .onAppear { sync(force: true) }
        .onChange(of: target.revision) { sync(force: false) }
        .onChange(of: main.range) { sync(force: true) }
        .onChange(of: main.frozenAt) { sync(force: true) }
        .onChange(of: main.focus) { sync(force: true) }
        .onChange(of: main.to) { sync(force: false) }
        .onChange(of: settings) { sync(force: true) }
    }

    private func sync(force: Bool) {
        guard !isMain else { return }
        own.range = main.range
        own.frozenAt = main.frozenAt
        own.focus = main.focus
        own.refresh(target, settings: settings, force: force)
    }
}
