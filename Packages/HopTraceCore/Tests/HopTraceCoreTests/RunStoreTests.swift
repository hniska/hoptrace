#if canImport(SQLite3)
import Foundation
import SQLite3
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct RunStoreTests {
    func run(_ id: String, source: UUID = UUID(), start: Double = 1000, end: Double? = nil) -> RunRecord {
        RunRecord(id: id, source: source, start: Date(timeIntervalSince1970: start),
                  end: end.map { Date(timeIntervalSince1970: $0) }, clockOffset: 0.5, clockUncertainty: 0.01, endReason: nil)
    }

    @Test func roundTrip() throws {
        let store = try HistoryStore(url: nil)
        let src = UUID()
        let r = run("a", source: src)
        store.startRun(r)
        #expect(store.runs(source: src) == [r])
        #expect(store.runs(source: UUID()).isEmpty)
        #expect(store.runs(source: nil) == [r])
    }

    @Test func orderedByStart() throws {
        let store = try HistoryStore(url: nil)
        store.startRun(run("late", start: 2000))
        store.startRun(run("early", start: 1000))
        #expect(store.runs(source: nil).map(\.id) == ["early", "late"])
    }

    @Test func startRunReplaces() throws {
        let store = try HistoryStore(url: nil)
        let src = UUID()
        store.startRun(run("a", source: src))
        store.startRun(run("a", source: src, start: 5))
        #expect(store.runs(source: nil).count == 1)
        #expect(store.runs(source: nil)[0].start == Date(timeIntervalSince1970: 5))
    }

    @Test func updateClockAndEnd() throws {
        let store = try HistoryStore(url: nil)
        store.startRun(run("a"))
        store.updateRunClock(id: "a", offset: 2.5, uncertainty: 0.002)
        store.endRun(id: "a", time: Date(timeIntervalSince1970: 1500), reason: "stopped")
        let r = store.runs(source: nil)[0]
        #expect(r.clockOffset == 2.5)
        #expect(r.clockUncertainty == 0.002)
        #expect(r.end == Date(timeIntervalSince1970: 1500))
        #expect(r.endReason == "stopped")
    }

    @Test func pruneDeletesEndedRunsOnly() throws {
        let store = try HistoryStore(url: nil)
        store.startRun(run("old", start: 100, end: 200))
        store.startRun(run("new", start: 100, end: 900))
        store.startRun(run("open", start: 100))
        store.prune(before: Date(timeIntervalSince1970: 500))
        #expect(Set(store.runs(source: nil).map(\.id)) == ["new", "open"])
    }

    @Test func deleteSourceAndAll() throws {
        let store = try HistoryStore(url: nil)
        let a = UUID(), b = UUID()
        store.startRun(run("a", source: a))
        store.startRun(run("b", source: b))
        store.delete(source: a)
        #expect(store.runs(source: nil).map(\.id) == ["b"])
        store.deleteAll()
        #expect(store.runs(source: nil).isEmpty)
    }

    @Test func migratesV1KeepingData() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hoptrace-v1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("h.sqlite")
        let target = UUID()
        let round = makeRound(1, hops: [("10.0.0.1", 1), ("9.9.9.9", 2)])
        let first = try HistoryStore(url: url)
        first.append(round, target: target)
        first.flush()
        first.close()
        // Make the file look like a version 1 database.
        var h: OpaquePointer?
        #expect(sqlite3_open(url.path, &h) == SQLITE_OK)
        #expect(sqlite3_exec(h, "DROP TABLE runs; PRAGMA user_version = 1;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(h)

        let store = try HistoryStore(url: url)
        defer { store.close() }
        #expect(store.rounds(target: target, from: .distantPast, to: .distantFuture).count == 1)
        store.startRun(run("a"))
        #expect(store.runs(source: nil).count == 1)
        store.close()
        #expect(sqlite3_open(url.path, &h) == SQLITE_OK)
        var st: OpaquePointer?
        sqlite3_prepare_v2(h, "PRAGMA user_version", -1, &st, nil)
        #expect(sqlite3_step(st) == SQLITE_ROW)
        #expect(sqlite3_column_int(st, 0) == 2)
        sqlite3_finalize(st)
        sqlite3_close(h)
    }
}
#endif
