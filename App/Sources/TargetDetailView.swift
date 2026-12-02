import AppKit
import HopTraceCore
import SwiftUI

struct TargetDetailView: View {
    let target: TargetModel
    @Environment(AppModel.self) private var model
    @State private var detail = DetailModel()
    @State private var showRoutes = false
    /// Shows the destination graphs of all targets of the group.
    @State private var compare = false

    var body: some View {
        @Bindable var detail = detail
        VSplitView {
            VStack(spacing: 0) {
                header
                Divider()
                if let err = target.sendError { errorBar(err) }
                if let f = detail.focus { focusBar(f) }
                HopTableView(stats: detail.stats, selection: $detail.selectedRowID,
                             timelineHops: target.config.timelineHops) { model.toggleTimelineHop(target.id, $0) }
                insights
            }
            .frame(minHeight: 260, idealHeight: 460)
            .layoutPriority(1)
            TimelinePane(target: target, detail: detail, settings: model.settings,
                         compare: compare && group.count > 1 ? group : [])
                .frame(minHeight: 200, idealHeight: 340)
        }
        .toolbar { toolbar }
        .focusedSceneValue(\.exportActions, exportActions)
        .navigationTitle(target.displayName)
        .navigationSubtitle(target.address?.description ?? target.config.host)
        .onAppear { refresh(force: true) }
        .onChange(of: target.revision) { refresh(force: false) }
        .onChange(of: detail.range) { refresh(force: true) }
        .onChange(of: detail.focus) { refresh(force: true) }
        .onChange(of: detail.selectedRowID) { refresh(force: true) }
        .onChange(of: detail.frozenAt) { refresh(force: true) }
        .onChange(of: model.settings) { refresh(force: true) }
        .onChange(of: target.config.timelineHops) { refresh(force: true) }
    }

    /// Targets of the same group: the same target on this Mac and on remote sources.
    private var group: [TargetModel] { model.groupTargets(of: target) }

    private var exportActions: ExportActions { Exporter.actions(target: target, detail: detail, model: model) }

    private func refresh(force: Bool) {
        detail.refresh(target, settings: model.settings, force: force)
    }

    // MARK: Header

    private var header: some View {
        let d = detail.stats.destination
        return HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: target.status.symbol).foregroundStyle(target.config.paused ? .gray : target.status.color)
                    Text(target.config.paused ? "Paused" : target.status.label).font(.headline)
                }
                Text("\(target.config.proto.rawValue.uppercased())\(target.config.proto == .udp ? " :\(target.config.udpPort)" : "") · every \(Fmt.interval(target.config.interval)) · \(detail.stats.roundCount) rounds")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Metric(title: "Avg", value: Fmt.ms(d.stats.avg), unit: "ms", color: model.settings.color(forLatency: d.stats.avg))
            Metric(title: "p95", value: Fmt.ms(d.stats.p95), unit: "ms", color: model.settings.color(forLatency: d.stats.p95))
            Metric(title: "Jitter", value: Fmt.ms(d.stats.jitter), unit: "ms", color: .primary)
            Metric(title: "Loss", value: Fmt.pct(d.stats.lossPct), unit: "%", color: lossColor(d.stats.lossPct))
            Metric(title: "Est. MOS", value: d.mos.map { String(format: "%.2f", $0) } ?? "–", unit: "",
                   color: (d.mos ?? 0) >= 4 ? .green : (d.mos ?? 0) >= 3.6 ? .yellow : d.mos == nil ? .secondary : .red)
                .help("Estimated MOS (E-model, G.711) for the destination. Not a measured call-quality score.")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func errorBar(_ err: String) -> some View {
        // The Local Network permission of macOS applies only to probes from this Mac.
        let local = target.config.sourceID == nil && target.address?.isPrivate == true
        return HStack(alignment: .top) {
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("Sending probes failed: \(err)")
                if local {
                    Text("macOS can block access to devices on the local network. Allow HopTrace in System Settings › Privacy & Security › Local Network.")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if local {
                Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.1))
    }

    private func focusBar(_ f: ClosedRange<Date>) -> some View {
        HStack {
            Image(systemName: "scope")
            Text("Focus \(Fmt.time.string(from: f.lowerBound)) – \(Fmt.time.string(from: f.upperBound)) · \(detail.stats.roundCount) rounds")
            Spacer()
            Button("Clear Focus") { detail.focus = nil }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12))
    }

    @ViewBuilder private var insights: some View {
        let items = detail.stats.sections.first.map { s in
            s.attribution.map { ($0.kind == .loss ? "exclamationmark.triangle.fill" : "tortoise.fill", Color.orange, "\($0.message) Confidence: \($0.confidence.rawValue).") }
                + s.hints.map { ("info.circle", Color.secondary, $0.message) }
        } ?? []
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Label {
                        Text(item.2).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: item.0).foregroundStyle(item.1)
                    }
                    .font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Range", selection: Binding(get: { detail.range }, set: { detail.range = $0 })) {
                ForEach(TimeRange.allCases.filter { $0.seconds <= model.settings.historySeconds }) { r in
                    Text(r.label).tag(r)
                }
            }
            .pickerStyle(.menu)
            .help("Time range of the timeline (and of the hop table when no focus is set)")

            if group.count > 1 {
                Picker("View", selection: $compare) {
                    Text("Single").tag(false)
                    Text("Compare").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Compare this target with the same target on other sources, on one time axis")
            }

            Picker("Protocol", selection: Binding(get: { target.config.proto }, set: { model.setProtocol(target.id, $0) })) {
                Text("ICMP").tag(ProbeProtocol.icmp)
                Text("UDP").tag(ProbeProtocol.udp)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("Probe protocol of this target. Use UDP when the path or the destination filters ICMP. The data is kept when you change it.")

            Button {
                showRoutes = true
            } label: {
                Label("Route Changes", systemImage: "arrow.triangle.branch")
            }
            .badge(target.routeChanges.count)
            .help("Route changes (\(target.routeChanges.count))")
            .popover(isPresented: $showRoutes) {
                RouteChangesView(changes: target.routeChanges)
            }

            Menu {
                ExportMenuItems(actions: exportActions)
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export the hop table and the samples as CSV, export or copy an image, copy as text")

            Button {
                model.togglePause(target.id)
            } label: {
                Label(target.config.paused ? "Resume" : "Pause",
                      systemImage: target.config.paused ? "play.fill" : "pause.fill")
            }
            .help(target.config.paused ? "Resume probing" : "Pause probing")

            Button {
                model.editing = target.config
            } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
            }
            .help("Edit target")
        }
    }
}

struct Metric: View {
    let title: String
    let value: String
    let unit: String
    let color: Color

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(color)
                if !unit.isEmpty { Text(unit).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct RouteChangesView: View {
    let changes: [RouteChange]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if changes.isEmpty {
                    Text("No route changes yet.").foregroundStyle(.secondary)
                }
                ForEach(changes.reversed()) { c in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Fmt.time.string(from: c.time)) — route \(c.oldRouteID) → \(c.newRouteID)\(c.multipath ? " (multipath)" : "")")
                            .font(.headline)
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                            GridRow {
                                Text("TTL").foregroundStyle(.secondary)
                                Text("Before").foregroundStyle(.secondary)
                                Text("After").foregroundStyle(.secondary)
                            }
                            ForEach(0..<max(c.oldHops.count, c.newHops.count), id: \.self) { i in
                                let a = i < c.oldHops.count ? c.oldHops[i] : nil
                                let b = i < c.newHops.count ? c.newHops[i] : nil
                                GridRow {
                                    Text("\(i + 1)").monospacedDigit()
                                    Text(a?.description ?? "*").monospaced()
                                    Text(b?.description ?? "*").monospaced()
                                        .foregroundStyle(a != nil && b != nil && a != b ? .orange : .primary)
                                }
                            }
                        }
                        .font(.callout)
                    }
                }
            }
            .padding()
        }
        .frame(width: 420, height: 360)
    }
}
