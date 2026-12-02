import Foundation
import Testing
@testable import HopTraceCore

/// Rows of the compare view (the same target on this Mac and on remote sources).
@Suite struct CompareRuleTests {
    func bucket(sent: Int) -> Stats.Bucket {
        Stats.Bucket(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 10),
                     min: nil, avg: nil, max: nil, sent: sent, lost: 0)
    }

    /// Reported bug: a stopped source with no data in the time range showed an empty graph.
    @Test func aStoppedSourceWithoutDataInTheRangeIsHidden() {
        #expect(!CompareRule.shows(isMain: false, sourceActive: false, buckets: []))
        #expect(!CompareRule.shows(isMain: false, sourceActive: false, buckets: [bucket(sent: 0), bucket(sent: 0)]))
    }

    @Test func aStoppedSourceWithDataInTheRangeIsShown() {
        #expect(CompareRule.shows(isMain: false, sourceActive: false, buckets: [bucket(sent: 0), bucket(sent: 4)]))
    }

    @Test func liveSourcesThisMacAndTheSelectedTargetAreAlwaysShown() {
        #expect(CompareRule.shows(isMain: false, sourceActive: true, buckets: []))
        #expect(CompareRule.shows(isMain: false, sourceActive: nil, buckets: []))
        #expect(CompareRule.shows(isMain: true, sourceActive: false, buckets: []))
    }
}
