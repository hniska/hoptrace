import HopTraceCore
import SwiftUI

@main
struct HopTraceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    init() {
        // Start the updater now, so the menu knows if the start failed before it is built.
        // Does nothing in a build with no update feature. A second call does nothing.
        Updates.start()
    }

    var body: some Scene {
        Window("HopTrace", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 620)
        }
        .defaultSize(width: 1360, height: 860)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                AlertsMenuButton()
                Button("New Target…") { model.showAddSheet = true }
                    .keyboardShortcut("n")
                Button("Trace from Remote Host…") { model.showRemoteSheet = true }
            }
            ExportCommands()
            CheckForUpdatesCommand()
        }

        Window("Alerts", id: "alerts") {
            AlertsView()
                .environment(model)
        }
        .defaultSize(width: 860, height: 420)

        Settings {
            SettingsView()
                .environment(model)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: model.worstStatus.symbol)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("HopTrace").font(.headline)
            Divider()
            ForEach(model.targets) { t in
                Button {
                    model.selection = t.id
                    openMain()
                } label: {
                    HStack {
                        Circle().fill(t.config.paused ? .gray : t.status.color).frame(width: 8, height: 8)
                        Text(t.displayName).lineLimit(1)
                        Spacer()
                        Text(t.lastLost ? "lost" : Fmt.ms(t.lastRTT) + " ms").monospacedDigit().foregroundStyle(.secondary)
                        Text(Fmt.pct(t.recentLossPct) + " %").monospacedDigit().foregroundStyle(lossColor(t.recentLossPct))
                            .frame(width: 44, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Divider()
            HStack {
                Button("Open HopTrace") { openMain() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func openMain() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct AlertsMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Show Alerts") { openWindow(id: "alerts") }
            .keyboardShortcut("a", modifiers: [.command, .shift])
    }
}
