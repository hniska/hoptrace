import HopTraceCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)
        } detail: {
            if model.showsSummary {
                SummaryView()
            } else if let t = model.selectedTarget {
                TargetDetailView(target: t)
                    .id(t.id)
            } else {
                ContentUnavailableView {
                    Label("No target", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("Add a host or IP address to start tracing.")
                } actions: {
                    Button("Add Target…") { model.showAddSheet = true }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.showAddSheet = true
                } label: {
                    Label("Add Target", systemImage: "plus")
                }
                .help("Add a target (⌘N)")
            }
            ToolbarItem(placement: .navigation) {
                Button {
                    model.showRemoteSheet = true
                } label: {
                    Label("Trace from Remote Host", systemImage: "server.rack")
                }
                .help("Run the targets from a remote host over SSH")
            }
        }
        .sheet(isPresented: $model.showAddSheet) {
            TargetEditor(config: model.settings.newTarget(), isNew: true,
                         remoteSources: model.sources.filter(\.active)) { c, remote in
                model.add(c, remoteSources: remote)
            }
        }
        .sheet(isPresented: $model.showRemoteSheet) {
            RemoteHostSheet()
        }
        .sheet(item: $model.logSource) { s in
            AgentLogView(source: s)
        }
        .sheet(item: $model.editing) { c in
            TargetEditor(config: c, isNew: false) { c, _ in model.update(c) }
        }
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Label("Summary", systemImage: "list.bullet.rectangle")
                .tag(AppModel.summaryID)
            Section("Targets") {
                ForEach(model.localTargets) { t in
                    TargetRowView(target: t)
                        .tag(t.id)
                        .contextMenu { TargetMenuItems(target: t) }
                }
                .onMove { model.move(from: $0, to: $1) }
            }
            ForEach(model.sources) { s in
                // Always expanded: the header has a menu button, and in a collapsible
                // section a click on it also hides or shows the section.
                Section(isExpanded: .constant(true)) {
                    ForEach(model.targets(of: s)) { t in
                        TargetRowView(target: t, showSource: false)
                            .tag(t.id)
                            .contextMenu { TargetMenuItems(target: t) }
                    }
                } header: {
                    if let driver = model.driver(for: s) {
                        SourceHeaderView(source: s, driver: driver)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            if let id = model.selection { model.remove(id) }
        }
    }
}

/// Context menu of a target in the sidebar.
struct TargetMenuItems: View {
    let target: TargetModel
    @Environment(AppModel.self) private var model

    var body: some View {
        Button(target.config.paused ? "Resume" : "Pause") { model.togglePause(target.id) }
        Button("Edit…") { model.editing = target.config }
        Picker("Protocol", selection: Binding(get: { target.config.proto }, set: { model.setProtocol(target.id, $0) })) {
            Text("ICMP").tag(ProbeProtocol.icmp)
            Text("UDP").tag(ProbeProtocol.udp)
        }
        Button("Clear Data") { model.clearData(target.id) }
        if target.config.sourceID == nil && !model.sources.isEmpty {
            let free = model.sourcesWithoutCopy(of: target.config)
            Menu("Run on Remote Host") {
                ForEach(free) { s in
                    Button(s.name) { model.runCopy(of: target.id, on: s.id) }
                }
                if free.isEmpty {
                    Text("Runs on all active hosts")
                }
            }
        }
        Divider()
        Button("Remove", role: .destructive) { model.remove(target.id) }
    }
}

struct TargetRowView: View {
    let target: TargetModel
    /// Show the source name in the name of a remote target.
    var showSource = true
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(target.config.paused ? Color.gray : target.status.color)
                .frame(width: 9, height: 9)
                .help(target.config.paused ? "Paused" : target.status.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1)
                Group {
                    if let err = target.resolveError ?? target.sendError {
                        Text(err).foregroundStyle(.red)
                    } else if target.config.paused {
                        Text("Paused")
                    } else {
                        Text(subtitle)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if model.alerts.hasActiveAlert(target.id) {
                Image(systemName: "bell.badge.fill").foregroundStyle(.red)
                    .help(model.alerts.activeTitles(target.id).joined(separator: "\n"))
            }
            Sparkline(values: target.sparkline)
                .frame(width: 48, height: 18)
            VStack(alignment: .trailing, spacing: 1) {
                Text(target.lastLost ? "lost" : Fmt.ms(target.lastRTT))
                    .monospacedDigit()
                    .foregroundStyle(target.lastLost ? .red : .primary)
                Text(Fmt.pct(target.recentLossPct) + " %")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(target.recentLossPct > 0 ? lossColor(target.recentLossPct) : .secondary)
            }
            .frame(minWidth: 44, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private var name: String { showSource ? target.displayName : target.baseName }

    private var subtitle: String {
        let addr = target.address?.description ?? target.config.host
        let shown = addr == name ? "" : addr + " · "
        return shown + target.config.proto.rawValue.uppercased() + " · " + Fmt.interval(target.config.interval)
    }
}
