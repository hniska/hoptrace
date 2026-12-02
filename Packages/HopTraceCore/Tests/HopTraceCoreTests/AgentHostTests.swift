#if canImport(SQLite3)
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

/// Driver that keeps the emit function of each session, so a test can send events.
@MainActor
final class FakeDriver: TraceDriver {
    var emits: [UUID: [@Sendable (SessionEvent) -> Void]] = [:]
    var started: [UUID] = []
    var stopped: [UUID] = []
    var released: [UUID] = []
    var settings: [EngineSettings] = []

    func start(_ config: TargetConfig, settings: EngineSettings, emit: @escaping @Sendable (SessionEvent) -> Void) {
        started.append(config.id)
        emits[config.id, default: []].append(emit)
        self.settings.append(settings)
    }
    func stop(_ id: UUID) { stopped.append(id) }
    func release(_ id: UUID) { released.append(id) }
    func update(settings: EngineSettings) { self.settings.append(settings) }
    var onSessionsRestarted: (@MainActor ([UUID]) -> Void)?

    /// Emit function of the n-th session of a target (0 = first).
    func emit(_ id: UUID, session n: Int) -> @Sendable (SessionEvent) -> Void { emits[id]![n] }
}

@MainActor
func until(_ timeout: Double = 2, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
}

/// Events go to the main actor in a task. Wait for the tasks that are queued now.
@MainActor
func drain() async {
    for _ in 0..<20 { await Task.yield() }
}

@MainActor
@Suite struct AgentHostTests {
    let pathA: [(String?, Double?)] = [("10.0.0.1", 1), ("9.9.9.9", 2)]
    let pathB: [(String?, Double?)] = [("10.0.0.2", 1), ("9.9.9.9", 2)]
    let now = Date().addingTimeInterval(-600)

    func round(_ i: Int, route: Int, _ hops: [(String?, Double?)]) -> RoundRecord {
        makeRound(i, route: route, hops: hops, start: now)
    }

    @Test func roundsAreRecordedStoredAndPassedToTheHook() async throws {
        let store = try HistoryStore(url: nil, flushInterval: 0)
        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        let config = TargetConfig(host: "9.9.9.9")
        let rec = host.add(config, retention: 3600, store: store)
        var hooked: [AgentHost.Record] = []
        host.onRecord = { r, record in
            #expect(r.id == config.id)
            hooked.append(record)
        }
        var changes = 0
        rec.onChange = { _ in changes += 1 }

        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        let emit = driver.emit(config.id, session: 0)
        emit(.resolved(ip("9.9.9.9")))
        emit(.round(round(0, route: 1, pathA)))
        emit(.sendError("No route to host"))
        await until { rec.state.sendError != nil }

        #expect(rec.history.rounds.count == 1)
        #expect(rec.state.revision == 1)
        #expect(rec.state.lastRTT == 2)
        #expect(rec.state.sparkline == [2])
        #expect(rec.state.address == ip("9.9.9.9"))
        #expect(changes == 3)
        #expect(hooked.count == 1)
        store.flush()
        #expect(store.roundCount(target: config.id) == 1)
    }

    /// A remote driver starts a new run by itself after a disconnect. The sessions of the
    /// new run count route IDs from 1 again, and the old send error does not apply.
    @Test func aDriverRestartResetsTheRouteMapAndTheSendError() async throws {
        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        let config = TargetConfig(host: "9.9.9.9")
        let rec = host.add(config, retention: 3600, store: nil)
        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        let emit = driver.emit(config.id, session: 0)
        emit(.round(round(0, route: 1, pathA)))
        emit(.sendError("no reply from the Windows agent"))
        await until { rec.state.sendError != nil }

        // New run: the same emit function, route IDs from 1, another path.
        driver.onSessionsRestarted?([config.id])
        #expect(rec.state.sendError == nil)
        emit(.round(round(1, route: 1, pathB)))
        await until { rec.history.rounds.count == 2 }
        #expect(rec.history.rounds.map(\.routeID) == [1, 2])
    }

    @Test func eventsOfAnEarlierSessionAreIgnored() async throws {
        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        let config = TargetConfig(host: "9.9.9.9")
        let rec = host.add(config, retention: 3600, store: nil)
        var hooked = 0
        host.onRecord = { _, _ in hooked += 1 }

        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        let first = driver.emit(config.id, session: 0)
        host.stop(config.id)
        #expect(driver.stopped.contains(config.id))
        first(.round(round(0, route: 1, pathA)))
        await drain()
        #expect(rec.history.rounds.isEmpty)

        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        let second = driver.emit(config.id, session: 1)
        first(.round(round(1, route: 1, pathA)))
        second(.round(round(2, route: 1, pathA)))
        await until { rec.history.rounds.count == 1 }
        await drain()
        #expect(rec.history.rounds.map(\.index) == [2])
        #expect(hooked == 1)
    }

    @Test func restoreContinuesTheRouteIDsOfTheDatabase() async throws {
        let store = try HistoryStore(url: nil, flushInterval: 0)
        let config = TargetConfig(host: "9.9.9.9")
        store.append(round(0, route: 2, pathB), target: config.id)
        store.append(round(1, route: 3, pathA), target: config.id)
        store.flush()

        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        let rec = host.add(config, retention: 3600, store: store)
        await rec.restore()
        #expect(rec.history.rounds.count == 2)
        #expect(rec.state.revision == 1)
        #expect(rec.state.lastRTT == 2)

        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        let emit = driver.emit(config.id, session: 0)
        // Same path as the last stored round: the session joins route 3.
        emit(.round(round(2, route: 1, pathA)))
        // Route change to a new path: a new route ID after the highest stored ID.
        emit(.routeChange(RouteChange(time: now, oldRouteID: 1, newRouteID: 2, oldHops: [], newHops: [], multipath: false)))
        emit(.round(round(3, route: 2, pathB)))
        await until { rec.history.rounds.count == 4 }

        #expect(rec.history.rounds.map(\.routeID) == [2, 3, 3, 4])
        let change = try #require(rec.state.routeChanges.last)
        #expect(change.oldRouteID == 3)
        #expect(change.newRouteID == 4)
    }

    @Test func aRestartedSessionJoinsTheRouteOnlyWhenThePathIsTheSame() async throws {
        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        let config = TargetConfig(host: "9.9.9.9")
        let rec = host.add(config, retention: 3600, store: nil)
        let settings = EngineSettings()

        host.start(config.id, settings: settings, thresholds: StatusThresholds())
        driver.emit(config.id, session: 0)(.round(round(0, route: 1, pathA)))
        await until { rec.history.rounds.count == 1 }

        host.start(config.id, settings: settings, thresholds: StatusThresholds())
        driver.emit(config.id, session: 1)(.round(round(1, route: 1, pathA)))
        await until { rec.history.rounds.count == 2 }

        host.start(config.id, settings: settings, thresholds: StatusThresholds())
        driver.emit(config.id, session: 2)(.round(round(2, route: 1, pathB)))
        await until { rec.history.rounds.count == 3 }

        #expect(rec.history.rounds.map(\.routeID) == [1, 1, 2])
    }

    @Test func stopOfAPausedTargetClearsTheStatusAndRemoveReleases() async throws {
        let driver = FakeDriver()
        let host = AgentHost(driver: driver)
        var config = TargetConfig(host: "9.9.9.9")
        let rec = host.add(config, retention: 3600, store: nil)
        var thresholds = StatusThresholds()
        thresholds.lossPct = 1
        host.start(config.id, settings: EngineSettings(), thresholds: thresholds)
        let emit = driver.emit(config.id, session: 0)
        for i in 0..<5 { emit(.round(makeRound(i, hops: pathA, destinationAnswered: false, start: now))) }
        await until { rec.history.rounds.count == 5 }
        #expect(rec.state.status != .unknown)
        #expect(rec.state.recentLossPct == 100)

        config.paused = true
        rec.config = config
        host.stop(config.id)
        #expect(rec.state.status == .unknown)

        host.remove(config.id)
        #expect(driver.released == [config.id])
        #expect(host.recorders[config.id] == nil)
    }

    @Test func localDriverRunsSessionsOnTheProber() async throws {
        let net = SimulatedNetwork(path: ["10.0.0.1", "9.9.9.9"])
        let host = AgentHost(driver: LocalTraceDriver(prober: net, budget: ResponderBudget()))
        let config = TargetConfig(host: "9.9.9.9", interval: 0.2)
        let rec = host.add(config, retention: 3600, store: nil)
        var hooked = 0
        host.onRecord = { _, _ in hooked += 1 }
        host.start(config.id, settings: EngineSettings(), thresholds: StatusThresholds())
        await until { rec.history.rounds.count >= 2 }
        host.stop(config.id)
        let count = rec.history.rounds.count
        #expect(count >= 2)
        #expect(hooked >= 2)
        #expect(rec.history.rounds.allSatisfy { $0.routeID == 1 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(rec.history.rounds.count == count)
    }
}
#endif
