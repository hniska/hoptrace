import Foundation

/// Which rows the compare view shows (the same target on this Mac and on remote sources).
public enum CompareRule {
    /// A row shows, unless it is not the selected target, its source is stopped, and it has
    /// no data in the time range. Then you can still see a stopped source in a time range
    /// where it measured.
    /// - Parameter sourceActive: nil for this Mac.
    public static func shows(isMain: Bool, sourceActive: Bool?, buckets: [Stats.Bucket]) -> Bool {
        if isMain || sourceActive != false { return true }
        return buckets.contains { $0.hasData }
    }
}
