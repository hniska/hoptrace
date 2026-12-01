import HopTraceCore
import SwiftUI

/// Overview of all targets: a sortable table and stacked destination timelines.
struct SummaryView: View {
    @Environment(AppModel.self) private var model
    @State private var summary = SummaryModel()
    @State private var selection: Set<UUID> = []
    @State private var sortOrder = [KeyPathComparator(\SummaryRow.name)]

    private var settings: AppSettings { model.settings }
    private var sorted: [SummaryRow] { summary.rows.sorted(using: sortOrder) }

    var body: some View {
        VSplitView {
            table.frame(minHeight: 140, idealHeight: 260)
            timelines.frame(minHeight: 140, idealHeight: 340)
        }
        .toolbar {
            ToolbarItem {
                Picker("Range", selection: $summary.range) {
                    ForEach(SummaryModel.ranges(retention: settings.retentionHours * 3600)) { Text($0.label).tag($0) }
                }
                .help("Time range (limited by the memory retention in Settings)")
            }
        }
        .navigationTitle("Summary")
        .navigationSubtitle("\(model.targets.count) targets")
        .task {
            // Refresh at once, then about every 2 s (the model also limits the rate).
            while !Task.isCancelled {
                summary.refresh(model.targets, settings: settings)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: summary.range) { summary.refresh(model.targets, settings: settings, force: true) }
        .onChange(of: model.targets.map(\.config)) { summary.refresh(model.targets, settings: settings, force: true) }
    }

    // MARK: Table

    private var table: some View {
        Table(sorted, selection: $selection, sortOrder: $sortOrder) {
            identityColumns
            latencyColumns
            routeColumns
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if !ids.isEmpty {
                let paused = ids.contains { id in model.targets.first { $0.id == id }?.config.paused == true }
                Button(paused ? "Resume" : "Pause") { for id in ids { setPaused(id, !paused) } }
                Button("Clear Data") { for id in ids { model.clearData(id) } }
            }
        } primaryAction: { ids in
            if let id = ids.first { model.selection = id }
        }
        .overlay {
            if summary.rows.isEmpty {
                ContentUnavailableView("No targets", systemImage: "list.bullet.rectangle")
            }
        }
    }


    // MARK: Columns

    @TableColumnBuilder<SummaryRow, KeyPathComparator<SummaryRow>>
    private var identityColumns: some TableColumnContent<SummaryRow, KeyPathComparator<SummaryRow>> {
        TableColumn("Target", value: \.name) { (r: SummaryRow) in nameCell(r) }
            .width(min: 90, ideal: 140)
        TableColumn("Host", value: \.address) { (r: SummaryRow) in hostCell(r) }
            .width(min: 90, ideal: 170)
        TableColumn("Proto", value: \.proto) { (r: SummaryRow) in Text(r.proto).foregroundStyle(.secondary) }
            .width(48)
    }

    @TableColumnBuilder<SummaryRow, KeyPathComparator<SummaryRow>>
    private var latencyColumns: some TableColumnContent<SummaryRow, KeyPathComparator<SummaryRow>> {
        TableColumn("Now", value: \.currentKey) { (r: SummaryRow) in nowCell(r) }.width(56)
        TableColumn("Avg", value: \.avgKey) { (r: SummaryRow) in latency(r.summary.avg) }.width(56)
        TableColumn("Min", value: \.minKey) { (r: SummaryRow) in latency(r.summary.min) }.width(56)
        TableColumn("Max", value: \.maxKey) { (r: SummaryRow) in latency(r.summary.max) }.width(56)
        TableColumn("Jitter", value: \.jitterKey) { (r: SummaryRow) in jitterCell(r) }.width(56)
        TableColumn("Loss %", value: \.summary.lossPct) { (r: SummaryRow) in lossCell(r) }.width(56)
        TableColumn("MOS", value: \.mosKey) { (r: SummaryRow) in mosCell(r) }.width(50)
    }

    @TableColumnBuilder<SummaryRow, KeyPathComparator<SummaryRow>>
    private var routeColumns: some TableColumnContent<SummaryRow, KeyPathComparator<SummaryRow>> {
        TableColumn("Hops", value: \.summary.hopCount) { (r: SummaryRow) in
            Text(r.summary.hopCount > 0 ? "\(r.summary.hopCount)" : "–").monospacedDigit()
        }
        .width(44)
        TableColumn("Route changes", value: \.summary.routeChanges) { (r: SummaryRow) in changesCell(r) }
            .width(min: 40, ideal: 90)
        TableColumn("Last change", value: \.lastChangeKey) { (r: SummaryRow) in
            Text(r.summary.lastRouteChange.map(changeText) ?? "–").foregroundStyle(.secondary).lineLimit(1)
        }
        .width(min: 70, ideal: 100)
        TableColumn("Trend") { (r: SummaryRow) in Sparkline(values: r.sparkline).frame(height: 16) }
            .width(min: 60, ideal: 90)
    }

    private func nameCell(_ r: SummaryRow) -> some View {
        let color: Color = r.paused ? .gray : status(r).color
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(r.name).lineLimit(1)
        }
    }

    private func hostCell(_ r: SummaryRow) -> some View {
        let same = r.address.isEmpty || r.address == r.host
        return Text(same ? r.host : "\(r.host) · \(r.address)").lineLimit(1).foregroundStyle(.secondary)
    }

    private func nowCell(_ r: SummaryRow) -> some View {
        let color: Color = r.summary.currentLost ? .red : settings.color(forLatency: r.summary.currentRTT)
        return Text(r.summary.currentLost ? "lost" : Fmt.ms(r.summary.currentRTT)).monospacedDigit().foregroundStyle(color)
    }

    private func jitterCell(_ r: SummaryRow) -> some View {
        let high = (r.summary.jitter ?? 0) >= settings.jitterWarnMs
        return Text(Fmt.ms(r.summary.jitter)).monospacedDigit().foregroundStyle(high ? Color.red : Color.primary)
    }

    private func lossCell(_ r: SummaryRow) -> some View {
        Text(Fmt.pct(r.summary.lossPct)).monospacedDigit().foregroundStyle(lossColor(r.summary.lossPct))
    }

    private func mosCell(_ r: SummaryRow) -> some View {
        let text = r.summary.mos.map { String(format: "%.2f", $0) } ?? "–"
        return Text(text).monospacedDigit().foregroundStyle(mosColor(r.summary.mos))
    }

    private func changesCell(_ r: SummaryRow) -> some View {
        Text("\(r.summary.routeChanges)").monospacedDigit()
            .foregroundStyle(r.summary.routeChanges > 0 ? Color.orange : Color.primary)
    }

    private func latency(_ v: Double?) -> some View {
        Text(Fmt.ms(v)).monospacedDigit().foregroundStyle(settings.color(forLatency: v))
    }

    private func status(_ r: SummaryRow) -> TargetStatus {
        model.targets.first { $0.id == r.id }?.status ?? .unknown
    }

    private func setPaused(_ id: UUID, _ paused: Bool) {
        if model.targets.first(where: { $0.id == id })?.config.paused != paused { model.togglePause(id) }
    }

    private func mosColor(_ mos: Double?) -> Color {
        guard let mos else { return .secondary }
        return mos >= 4 ? .green : mos >= 3.6 ? .yellow : .red
    }

    private func changeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm:ss" : "d MMM HH:mm"
        return f.string(from: d)
    }

    // MARK: Timelines

    private var timelines: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(sorted) { r in
                    LatencyChart(title: "\(r.name) · \(r.address.isEmpty ? r.host : r.address)", kind: .destination,
                                 buckets: r.buckets, from: summary.from, to: summary.to,
                                 routeChanges: r.routeChanges, focus: nil, settings: settings,
                                 onFocus: { _ in }, onPoint: { _ in }, onPin: nil)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}
