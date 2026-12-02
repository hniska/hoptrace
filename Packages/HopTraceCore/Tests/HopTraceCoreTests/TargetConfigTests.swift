import Foundation
import Testing
@testable import HopTraceEngine

@Suite struct TargetConfigTests {
    @Test func oldJSONHasNoSourceOrGroup() throws {
        let json = #"{"id":"11111111-1111-1111-1111-111111111111","host":"1.1.1.1"}"#
        let c = try JSONDecoder().decode(TargetConfig.self, from: Data(json.utf8))
        #expect(c.sourceID == nil)
        #expect(c.groupID == nil)
        #expect(c.group == c.id)
    }

    @Test func sourceAndGroupRoundTrip() throws {
        let source = UUID(), group = UUID()
        let c = TargetConfig(host: "1.1.1.1", sourceID: source, groupID: group)
        let back = try JSONDecoder().decode(TargetConfig.self, from: JSONEncoder().encode(c))
        #expect(back.sourceID == source)
        #expect(back.groupID == group)
        #expect(back.group == group)
        #expect(back == c)
    }
}
