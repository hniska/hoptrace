#if canImport(SQLite3)
import Foundation
import SQLite3

/// One run of a trace source (for example one start of a remote agent).
public struct RunRecord: Sendable, Equatable {
    public var id: String
    public var source: UUID
    public var start: Date
    /// nil while the run is active.
    public var end: Date?
    public var clockOffset: Double
    public var clockUncertainty: Double
    public var endReason: String?

    public init(id: String, source: UUID, start: Date, end: Date? = nil, clockOffset: Double,
                clockUncertainty: Double, endReason: String? = nil) {
        self.id = id
        self.source = source
        self.start = start
        self.end = end
        self.clockOffset = clockOffset
        self.clockUncertainty = clockUncertainty
        self.endReason = endReason
    }
}

/// SQLite database with the probe rounds and route changes of all targets.
///
/// Writes are buffered and written in one transaction every `flushInterval` seconds.
/// All database access runs on one serial queue, so the class is safe to use from any thread.
public final class HistoryStore: @unchecked Sendable {
    public enum StoreError: Error, CustomStringConvertible {
        case open(String)
        case sql(String)
        public var description: String {
            switch self {
            case .open(let m): return "Cannot open the database: \(m)"
            case .sql(let m): return "Database error: \(m)"
            }
        }
    }

    public let url: URL?
    private let queue = DispatchQueue(label: "hoptrace.history-store")
    private var db: OpaquePointer?
    private var pendingRounds: [(UUID, RoundRecord)] = []
    private var pendingChanges: [(UUID, RouteChange)] = []
    private var timer: DispatchSourceTimer?
    /// Last write error (nil when the last write worked).
    public private(set) var lastError: String?

    static let schemaVersion: Int32 = 2
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens (or creates) the database. A nil URL makes an in-memory database (for tests).
    public init(url: URL?, flushInterval: TimeInterval = 2) throws {
        self.url = url
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let path = url?.path ?? ":memory:"
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw StoreError.open(msg)
        }
        db = handle
        try migrate()
        if flushInterval > 0 {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
            t.setEventHandler { [weak self] in self?.flushLocked() }
            t.resume()
            timer = t
        }
    }

    deinit {
        timer?.cancel()
        sqlite3_close(db)
    }

    /// Writes the buffer and closes the database.
    public func close() {
        queue.sync {
            timer?.cancel()
            timer = nil
            flushLocked()
            sqlite3_close(db)
            db = nil
        }
    }

    private func migrate() throws {
        try exec("PRAGMA journal_mode = WAL")
        try exec("PRAGMA synchronous = NORMAL")
        let version = try queryInt("PRAGMA user_version") ?? 0
        if version < 1 {
            try exec("PRAGMA auto_vacuum = INCREMENTAL")
            try exec("""
                CREATE TABLE IF NOT EXISTS rounds (
                    target BLOB NOT NULL,
                    time REAL NOT NULL,
                    route INTEGER NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS rounds_target_time ON rounds(target, time);
                CREATE TABLE IF NOT EXISTS route_changes (
                    target BLOB NOT NULL,
                    time REAL NOT NULL,
                    old_route INTEGER NOT NULL,
                    new_route INTEGER NOT NULL,
                    multipath INTEGER NOT NULL,
                    old_hops BLOB NOT NULL,
                    new_hops BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS route_changes_target_time ON route_changes(target, time);
                PRAGMA user_version = 1;
                """)
        }
        if version < 2 {
            try exec("""
                CREATE TABLE IF NOT EXISTS runs (
                    id TEXT PRIMARY KEY,
                    source BLOB NOT NULL,
                    start REAL NOT NULL,
                    end REAL,
                    clock_offset REAL NOT NULL,
                    clock_uncertainty REAL NOT NULL,
                    end_reason TEXT
                );
                CREATE INDEX IF NOT EXISTS runs_source_start ON runs(source, start);
                PRAGMA user_version = 2;
                """)
        }
    }

    // MARK: Writing

    public func append(_ r: RoundRecord, target: UUID) {
        queue.async { self.pendingRounds.append((target, r)) }
    }

    public func append(_ c: RouteChange, target: UUID) {
        queue.async { self.pendingChanges.append((target, c)) }
    }

    /// Writes all buffered data now.
    public func flush() {
        queue.sync { flushLocked() }
    }

    private func flushLocked() {
        guard db != nil, !pendingRounds.isEmpty || !pendingChanges.isEmpty else { return }
        let rounds = pendingRounds, changes = pendingChanges
        pendingRounds.removeAll(keepingCapacity: true)
        pendingChanges.removeAll(keepingCapacity: true)
        do {
            try exec("BEGIN")
            if !rounds.isEmpty {
                let st = try prepare("INSERT INTO rounds(target, time, route, data) VALUES (?, ?, ?, ?)")
                defer { sqlite3_finalize(st) }
                for (t, r) in rounds {
                    bind(st, 1, t)
                    sqlite3_bind_double(st, 2, r.time.timeIntervalSince1970)
                    sqlite3_bind_int64(st, 3, Int64(r.routeID))
                    bind(st, 4, RoundCodec.encode(r))
                    try step(st)
                    sqlite3_reset(st)
                }
            }
            if !changes.isEmpty {
                let st = try prepare("""
                    INSERT INTO route_changes(target, time, old_route, new_route, multipath, old_hops, new_hops)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """)
                defer { sqlite3_finalize(st) }
                for (t, c) in changes {
                    bind(st, 1, t)
                    sqlite3_bind_double(st, 2, c.time.timeIntervalSince1970)
                    sqlite3_bind_int64(st, 3, Int64(c.oldRouteID))
                    sqlite3_bind_int64(st, 4, Int64(c.newRouteID))
                    sqlite3_bind_int(st, 5, c.multipath ? 1 : 0)
                    bind(st, 6, RoundCodec.encodeHops(c.oldHops))
                    bind(st, 7, RoundCodec.encodeHops(c.newHops))
                    try step(st)
                    sqlite3_reset(st)
                }
            }
            try exec("COMMIT")
            lastError = nil
        } catch {
            try? exec("ROLLBACK")
            lastError = "\(error)"
        }
    }

    // MARK: Reading

    /// Rounds of a target with from <= time < to, in time order. Buffered rounds are included.
    public func rounds(target: UUID, from: Date, to: Date) -> [RoundRecord] {
        queue.sync {
            flushLocked()
            var out: [RoundRecord] = []
            guard let st = try? prepare("SELECT time, data FROM rounds WHERE target = ? AND time >= ? AND time < ? ORDER BY time") else { return out }
            defer { sqlite3_finalize(st) }
            bind(st, 1, target)
            sqlite3_bind_double(st, 2, from.timeIntervalSince1970)
            sqlite3_bind_double(st, 3, to.timeIntervalSince1970)
            while sqlite3_step(st) == SQLITE_ROW {
                let time = Date(timeIntervalSince1970: sqlite3_column_double(st, 0))
                if let r = try? RoundCodec.decode(blob(st, 1), time: time) { out.append(r) }
            }
            return out
        }
    }

    public func routeChanges(target: UUID, from: Date, to: Date) -> [RouteChange] {
        queue.sync {
            flushLocked()
            var out: [RouteChange] = []
            guard let st = try? prepare("""
                SELECT time, old_route, new_route, multipath, old_hops, new_hops FROM route_changes
                WHERE target = ? AND time >= ? AND time < ? ORDER BY time
                """) else { return out }
            defer { sqlite3_finalize(st) }
            bind(st, 1, target)
            sqlite3_bind_double(st, 2, from.timeIntervalSince1970)
            sqlite3_bind_double(st, 3, to.timeIntervalSince1970)
            while sqlite3_step(st) == SQLITE_ROW {
                guard let old = try? RoundCodec.decodeHops(blob(st, 4)),
                      let new = try? RoundCodec.decodeHops(blob(st, 5)) else { continue }
                out.append(RouteChange(time: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)),
                                       oldRouteID: Int(sqlite3_column_int64(st, 1)), newRouteID: Int(sqlite3_column_int64(st, 2)),
                                       oldHops: old, newHops: new, multipath: sqlite3_column_int(st, 3) != 0))
            }
            return out
        }
    }

    /// Highest route ID that the target used (0 when there is no data).
    public func maxRouteID(target: UUID) -> Int {
        queue.sync {
            flushLocked()
            let a = (try? queryInt("SELECT MAX(route) FROM rounds WHERE target = ?", target)) ?? nil
            let b = (try? queryInt("SELECT MAX(new_route) FROM route_changes WHERE target = ?", target)) ?? nil
            return Int(max(a ?? 0, b ?? 0))
        }
    }

    /// Time of the oldest stored round of the target.
    public func oldest(target: UUID) -> Date? {
        queue.sync {
            flushLocked()
            guard let st = try? prepare("SELECT MIN(time) FROM rounds WHERE target = ?") else { return nil }
            defer { sqlite3_finalize(st) }
            bind(st, 1, target)
            guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
            return Date(timeIntervalSince1970: sqlite3_column_double(st, 0))
        }
    }

    public func roundCount(target: UUID? = nil) -> Int {
        queue.sync {
            flushLocked()
            if let target { return Int((try? queryInt("SELECT COUNT(*) FROM rounds WHERE target = ?", target)) ?? 0 ?? 0) }
            return Int((try? queryInt("SELECT COUNT(*) FROM rounds")) ?? 0 ?? 0)
        }
    }

    // MARK: Runs

    /// Saves a run. A run with the same id is replaced.
    public func startRun(_ r: RunRecord) {
        queue.sync {
            guard let st = try? prepare("""
                INSERT OR REPLACE INTO runs (id, source, start, end, clock_offset, clock_uncertainty, end_reason)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """) else { return }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_text(st, 1, r.id, -1, Self.transient)
            bind(st, 2, r.source)
            sqlite3_bind_double(st, 3, r.start.timeIntervalSince1970)
            if let end = r.end { sqlite3_bind_double(st, 4, end.timeIntervalSince1970) } else { sqlite3_bind_null(st, 4) }
            sqlite3_bind_double(st, 5, r.clockOffset)
            sqlite3_bind_double(st, 6, r.clockUncertainty)
            if let reason = r.endReason { sqlite3_bind_text(st, 7, reason, -1, Self.transient) } else { sqlite3_bind_null(st, 7) }
            _ = sqlite3_step(st)
        }
    }

    /// Sets the clock offset and uncertainty of a run.
    public func updateRunClock(id: String, offset: Double, uncertainty: Double) {
        queue.sync {
            guard let st = try? prepare("UPDATE runs SET clock_offset = ?, clock_uncertainty = ? WHERE id = ?") else { return }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, offset)
            sqlite3_bind_double(st, 2, uncertainty)
            sqlite3_bind_text(st, 3, id, -1, Self.transient)
            _ = sqlite3_step(st)
        }
    }

    /// Sets the end time and the reason of a run.
    public func endRun(id: String, time: Date, reason: String?) {
        queue.sync {
            guard let st = try? prepare("UPDATE runs SET end = ?, end_reason = ? WHERE id = ?") else { return }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, time.timeIntervalSince1970)
            if let reason { sqlite3_bind_text(st, 2, reason, -1, Self.transient) } else { sqlite3_bind_null(st, 2) }
            sqlite3_bind_text(st, 3, id, -1, Self.transient)
            _ = sqlite3_step(st)
        }
    }

    /// Runs of one source (nil = all sources), oldest first.
    public func runs(source: UUID?) -> [RunRecord] {
        queue.sync {
            var sql = "SELECT id, source, start, end, clock_offset, clock_uncertainty, end_reason FROM runs"
            if source != nil { sql += " WHERE source = ?" }
            sql += " ORDER BY start, id"
            guard let st = try? prepare(sql) else { return [] }
            defer { sqlite3_finalize(st) }
            if let source { bind(st, 1, source) }
            var out: [RunRecord] = []
            while sqlite3_step(st) == SQLITE_ROW {
                let b = blob(st, 1)
                guard b.count == 16, let idText = sqlite3_column_text(st, 0) else { continue }
                let end: Date? = sqlite3_column_type(st, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 3))
                let reason: String? = sqlite3_column_text(st, 6).map { String(cString: $0) }
                out.append(RunRecord(id: String(cString: idText),
                                     source: UUID(uuid: b.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }),
                                     start: Date(timeIntervalSince1970: sqlite3_column_double(st, 2)), end: end,
                                     clockOffset: sqlite3_column_double(st, 4), clockUncertainty: sqlite3_column_double(st, 5),
                                     endReason: reason))
            }
            return out
        }
    }

    // MARK: Deleting

    /// Deletes all runs of one source.
    public func delete(source: UUID) {
        queue.sync { run("DELETE FROM runs WHERE source = ?", source) }
    }

    /// Deletes all data of one target.
    public func delete(target: UUID) {
        queue.sync {
            pendingRounds.removeAll { $0.0 == target }
            pendingChanges.removeAll { $0.0 == target }
            run("DELETE FROM rounds WHERE target = ?", target)
            run("DELETE FROM route_changes WHERE target = ?", target)
            try? exec("PRAGMA incremental_vacuum")
        }
    }

    /// Deletes all data of targets that are not in `keep`.
    public func deleteTargets(except keep: Set<UUID>) {
        queue.sync {
            flushLocked()
            var stored: [UUID] = []
            if let st = try? prepare("SELECT DISTINCT target FROM rounds") {
                while sqlite3_step(st) == SQLITE_ROW {
                    let b = blob(st, 0)
                    if b.count == 16 { stored.append(UUID(uuid: b.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })) }
                }
                sqlite3_finalize(st)
            }
            for t in stored where !keep.contains(t) {
                run("DELETE FROM rounds WHERE target = ?", t)
                run("DELETE FROM route_changes WHERE target = ?", t)
            }
        }
    }

    public func deleteAll() {
        queue.sync {
            pendingRounds.removeAll()
            pendingChanges.removeAll()
            try? exec("DELETE FROM rounds; DELETE FROM route_changes; DELETE FROM runs; PRAGMA incremental_vacuum;")
        }
    }

    /// Deletes data older than `date` and gives the free pages back to the file system.
    public func prune(before date: Date) {
        queue.sync {
            flushLocked()
            let t = date.timeIntervalSince1970
            for sql in ["DELETE FROM rounds WHERE time < ?", "DELETE FROM route_changes WHERE time < ?", "DELETE FROM runs WHERE end < ?"] {
                guard let st = try? prepare(sql) else { continue }
                sqlite3_bind_double(st, 1, t)
                _ = sqlite3_step(st)
                sqlite3_finalize(st)
            }
            try? exec("PRAGMA incremental_vacuum")
        }
    }

    /// Size of the database files in bytes.
    public func fileSize() -> Int64 {
        guard let url else { return 0 }
        return [url.path, url.path + "-wal", url.path + "-shm"].reduce(0) { sum, p in
            sum + ((try? FileManager.default.attributesOfItem(atPath: p)[.size] as? Int64) ?? 0 ?? 0)
        }
    }

    // MARK: SQLite helpers (call on `queue` only)

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(err)
            throw StoreError.sql(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw StoreError.sql(String(cString: sqlite3_errmsg(db)))
        }
        return st
    }

    private func step(_ st: OpaquePointer?) throws {
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError.sql(String(cString: sqlite3_errmsg(db))) }
    }

    private func run(_ sql: String, _ target: UUID) {
        guard let st = try? prepare(sql) else { return }
        bind(st, 1, target)
        _ = sqlite3_step(st)
        sqlite3_finalize(st)
    }

    private func queryInt(_ sql: String, _ target: UUID? = nil) throws -> Int64? {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        if let target { bind(st, 1, target) }
        guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(st, 0)
    }

    private func bind(_ st: OpaquePointer?, _ i: Int32, _ uuid: UUID) {
        var u = uuid.uuid
        withUnsafeBytes(of: &u) { _ = sqlite3_bind_blob(st, i, $0.baseAddress, 16, Self.transient) }
    }

    private func bind(_ st: OpaquePointer?, _ i: Int32, _ data: Data) {
        data.withUnsafeBytes { _ = sqlite3_bind_blob(st, i, $0.baseAddress, Int32($0.count), Self.transient) }
    }

    private func blob(_ st: OpaquePointer?, _ col: Int32) -> Data {
        let n = Int(sqlite3_column_bytes(st, col))
        guard n > 0, let p = sqlite3_column_blob(st, col) else { return Data() }
        return Data(bytes: p, count: n)
    }
}
#endif
