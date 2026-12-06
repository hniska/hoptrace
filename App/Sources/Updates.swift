import AppKit
import AppUpdates
import HopTraceCore
import OSLog
import SwiftUI

/// The one updater of the app (Sparkle, through the mac-app-updates package).
///
/// It is nil when the build has no update settings (scripts/build-app.sh writes them into
/// Info.plist). Then there is no menu item, no Settings section and no Sparkle object, so
/// no request goes to an update host. A plain Xcode build has no settings.
@MainActor
enum Updates {
    /// Made once and kept for the life of the app: Sparkle holds its delegates weakly.
    static let shared: AppUpdater? = AppUpdater.make(
        // A quit destroys no work: the app writes its buffered rounds at willTerminate.
        hostIsBusy: { false },
        // HopTrace has no reminder of its own. Sparkle then shows its own window.
        remind: { _ in false },
        clearReminder: {})

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "HopTrace", category: "updates")
    private static var started = false

    /// True when `updater.start()` threw. Then "Check for Updates…" and "Check Now" are off.
    /// It is a plain value, not a publishing object: it is set once, at launch, before the
    /// menu is built (see `HopTraceApp.init`).
    private(set) static var startFailed = false

    /// Call once at launch. Does nothing in a build with no update feature.
    static func start() {
        guard !started, let updater = shared else { return }
        started = true
        do {
            try updater.start()
        } catch {
            startFailed = true
            log.error("The updater did not start: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Starts the updater when the app has finished its launch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Updates.start()
    }
}

/// "Check for Updates…" in the app menu. It does not observe the updater settings:
/// a menu must not observe an object that publishes.
struct CheckForUpdatesCommand: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if let updater = Updates.shared {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(updater.availability.configuration == nil || Updates.startFailed)
            }
        }
    }
}

/// The "Updates" section of the Settings window. Only this view observes the updater settings.
struct UpdateSettingsSection: View {
    let updater: AppUpdater
    @ObservedObject var settings: AppUpdater.Settings

    init(updater: AppUpdater) {
        self.updater = updater
        self.settings = updater.settings
    }

    var body: some View {
        Section("Updates") {
            LabeledContent("This version") {
                Text(UpdateText.version(
                    short: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String))
                    .textSelection(.enabled)
            }
            switch updater.availability {
            case .ready:
                Toggle("Check for updates automatically", isOn: $settings.automaticallyChecks)
                LabeledContent("Updates") {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!settings.canCheck || Updates.startFailed)
                }
                if Updates.startFailed {
                    Text(UpdateText.startFailed).foregroundStyle(.secondary)
                }
                if let version = settings.pendingVersion, !version.isEmpty {
                    Text("Version \(version) is available.").lineLimit(1)
                }
            case .unavailable(let reason):
                Text(UpdateText.unavailable(translocated: reason == .translocated))
                    .foregroundStyle(.secondary)
            case .notConfigured:
                EmptyView()
            }
        }
    }
}
