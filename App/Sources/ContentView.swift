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
        }
        .sheet(isPresented: $model.showAddSheet) {
            TargetEditor(config: model.settings.newTarget(), isNew: true) { c in
                model.add(c)
            }
        }
        .sheet(item: $model.editing) { c in
            TargetEditor(config: c, isNew: false) { model.update($0) }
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
                ForEach(model.targets) { t in
                    TargetRowView(target: t)
                        .tag(t.id)
                        .contextMenu {
                            Button(t.config.paused ? "Resume" : "Pause") { model.togglePause(t.id) }
                            Button("Edit…") { model.editing = t.config }
                            Picker("Protocol", selection: Binding(get: { t.config.proto }, set: { model.setProtocol(t.id, $0) })) {
                                Text("ICMP").tag(ProbeProtocol.icmp)
                                Text("UDP").tag(ProbeProtocol.udp)
                            }
                            Button("Clear Data") { model.clearData(t.id) }
                            Divider()
                            Button("Remove", role: .destructive) { model.remove(t.id) }
                        }
                }
                .onMove { model.move(from: $0, to: $1) }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            if let id = model.selection { model.remove(id) }
        }
    }
}

struct TargetRowView: View {
    let target: TargetModel
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(target.config.paused ? Color.gray : target.status.color)
                .frame(width: 9, height: 9)
                .help(target.config.paused ? "Paused" : target.status.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(target.displayName).lineLimit(1)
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

    private var subtitle: String {
        let addr = target.address?.description ?? target.config.host
        let shown = addr == target.displayName ? "" : addr + " · "
        return shown + target.config.proto.rawValue.uppercased() + " · " + Fmt.interval(target.config.interval)
    }
}
