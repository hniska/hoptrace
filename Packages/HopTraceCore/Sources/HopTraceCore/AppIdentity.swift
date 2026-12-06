import Foundation

/// The name of the data folder in Application Support (database and comments).
///
/// A test copy of the app has another bundle ID (scripts/build-app.sh, HOPTRACE_BUNDLE_ID).
/// Its preferences are already separate, because macOS keeps them by bundle ID. The data
/// folder is not, so a test copy gets its own folder. It can then never change the database
/// of the real app.
public enum AppDataFolder {
    public static let releaseBundleID = "se.niska.hoptrace"
    public static let releaseName = "HopTrace"

    public static func name(bundleID: String?) -> String {
        guard let id = bundleID, !id.isEmpty, id != releaseBundleID else { return releaseName }
        // A bundle ID cannot have "/", but do not let a bad value make a path.
        return releaseName + "-" + id.replacingOccurrences(of: "/", with: "_")
    }
}

/// Short texts of the "Updates" section in Settings.
public enum UpdateText {
    public static func version(short: String?, build: String?) -> String {
        let s = short.flatMap { $0.isEmpty ? nil : $0 }
        let b = build.flatMap { $0.isEmpty ? nil : $0 }
        switch (s, b) {
        case let (s?, b?): return "Version \(s) (build \(b))"
        case let (s?, nil): return "Version \(s)"
        case let (nil, b?): return "Build \(b)"
        case (nil, nil): return "Version unknown"
        }
    }

    public static func unavailable(translocated: Bool) -> String {
        translocated
            ? "Move HopTrace to the Applications folder and open it again to get updates."
            : "The update settings of this build are not valid. Updates are off."
    }

    /// Shown when the updater did not start. The update controls are off.
    public static let startFailed =
        "The updater did not start. Quit HopTrace and open it again to try again."
}
