import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct CommentStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("hoptrace-comments-\(UUID().uuidString)/comments.json")
    }

    @Test func roundTrip() {
        let url = tempURL()
        let t = UUID()
        let time = Date(timeIntervalSince1970: 1_700_000_000.5)
        let c = CommentStore(url: url).add(target: t, time: time, text: "Router restarted")
        let back = CommentStore(url: url).all
        #expect(back.count == 1)
        #expect(back[0].id == c.id)
        #expect(back[0].text == "Router restarted")
        #expect(back[0].target == t)
        #expect(abs(back[0].time.timeIntervalSince(time)) < 0.01)
    }

    @Test func authorIsOptional() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = #"[{"id":"\#(UUID().uuidString)","target":"\#(UUID().uuidString)","time":1700000000,"text":"old","created":1700000000}]"#
        try Data(old.utf8).write(to: url)
        let s = CommentStore(url: url)
        #expect(s.all.count == 1)
        #expect(s.all[0].author == nil)
        s.add(target: UUID(), time: Date(), text: "n", author: "Ann")
        #expect(CommentStore(url: url).all.last?.author == "Ann")
    }

    @Test func editAndDelete() {
        let url = tempURL()
        let s = CommentStore(url: url)
        let t = UUID()
        let a = s.add(target: t, time: Date(), text: "a")
        let b = s.add(target: t, time: Date(), text: "b")
        s.edit(a.id, text: "a2")
        s.delete(b.id)
        let back = CommentStore(url: url).all
        #expect(back.map(\.text) == ["a2"])
    }

    @Test func rangeQuery() {
        let s = CommentStore(url: tempURL())
        let t = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in [30.0, 10, 20, 40] { s.add(target: t, time: base.addingTimeInterval(i), text: "\(Int(i))") }
        s.add(target: UUID(), time: base.addingTimeInterval(20), text: "other")
        let r = s.comments(target: t, from: base.addingTimeInterval(15), to: base.addingTimeInterval(30))
        #expect(r.map(\.text) == ["20", "30"])
        #expect(s.comments(target: t).map(\.text) == ["10", "20", "30", "40"])
    }

    @Test func deleteByTarget() {
        let url = tempURL()
        let s = CommentStore(url: url)
        let a = UUID(), b = UUID()
        s.add(target: a, time: Date(), text: "a")
        s.add(target: b, time: Date(), text: "b")
        s.delete(target: a)
        let back = CommentStore(url: url).all
        #expect(back.map(\.text) == ["b"])
    }

    @Test func corruptFileGivesEmptyStore() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: url)
        let s = CommentStore(url: url)
        #expect(s.all.isEmpty)
        s.add(target: UUID(), time: Date(), text: "x")
        #expect(CommentStore(url: url).all.count == 1)
    }
}
