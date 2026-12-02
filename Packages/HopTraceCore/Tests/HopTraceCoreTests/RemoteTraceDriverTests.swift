#if os(macOS)
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

/// Run that ends only when the test (or a stop) ends it.
final class FakeRun: RemoteRunning, @unchecked Sendable {
    let runID: String
    let callbacks: RemoteRunCallbacks
    let initialTargets: [UUID]
    let maxDuration: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RemoteRun.State, Never>?
    private var result: RemoteRun.State?
    private var _reconfigs: [[UUID]] = []
    private var _stops = 0

    init(n: Int, targets: [TargetConfig], maxDuration: Int, callbacks: RemoteRunCallbacks) {
        runID = "r\(n)"
        initialTargets = targets.map(\.id)
        self.maxDuration = maxDuration
        self.callbacks = callbacks
    }

    var reconfigs: [[UUID]] { lock.withLock { _reconfigs } }
    var stops: Int { lock.withLock { _stops } }

    func run() async -> RemoteRun.State {
        await withCheckedContinuation { c in
            let done: RemoteRun.State? = lock.withLock {
                if let result { return result }
                continuation = c
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }

    /// Ends the run with this state (once).
    func end(_ s: RemoteRun.State) {
        let c: CheckedContinuation<RemoteRun.State, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = s
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: s)
    }

    func stop() {
        lock.withLock { _stops += 1 }
        end(.ended("Stopped."))
    }

    func reconfigure(targets: [TargetConfig], settings: EngineSettings) {
        lock.withLock { _reconfigs.append(targets.map(\.id)) }
    }
}

@MainActor
final class DriverFixture {
    var runs: [FakeRun] = []
    var delays: [Double] = []
    /// When true, the retry delay returns at once. Else it waits until cancelled.
    var fastRetry = true
    let store: HistoryStore
    let source = UUID()
    var driver: RemoteTraceDriver!

    init() throws {
        store = try HistoryStore(url: nil, flushInterval: 0)
        let box = DelayBox()
        driver = RemoteTraceDriver(sourceID: source, store: store, makeRun: { [unowned self] targets, _, maxDuration, cb in
            let r = FakeRun(n: self.runs.count + 1, targets: targets, maxDuration: maxDuration, callbacks: cb)
            self.runs.append(r)
            return r
        }, sleep: { d in
            let fast = await box.record(d)
            if !fast { try? await Task.sleep(for: .seconds(3600)) }
        })
        box.fixture = self
    }

    func target(_ host: String = "1.1.1.1") -> TargetConfig { TargetConfig(host: host, sourceID: source) }

    func start(_ t: TargetConfig, _ collector: Collector? = nil) {
        driver.start(t, settings: EngineSettings()) { e in collector?.add(e) }
    }
}

@MainActor
final class DelayBox: Sendable {
    nonisolated(unsafe) weak var fixture: DriverFixture?
    func record(_ d: Double) -> Bool {
        fixture?.delays.append(d)
        return fixture?.fastRetry ?? true
    }
}

@MainActor
@Suite struct RemoteTraceDriverTests {
    @Test func targetsOfOneTurnShareOneRunAndLaterChangesReconfigure() async throws {
        let f = try DriverFixture()
        let a = f.target("1.1.1.1"), b = f.target("8.8.8.8"), c = f.target("9.9.9.9")
        f.start(a)
        f.start(b)
        await until { f.runs.count == 1 }
        await drain()
        #expect(f.runs.count == 1)
        #expect(f.runs[0].initialTargets == [a.id, b.id])
        #expect(f.driver.phase == .connecting)

        f.start(c)
        await until { f.runs[0].reconfigs.count == 1 }
        #expect(f.runs[0].reconfigs == [[a.id, b.id, c.id]])
        f.driver.stop(b.id)
        await until { f.runs[0].reconfigs.count == 2 }
        #expect(f.runs[0].reconfigs.last == [a.id, c.id])
        #expect(f.runs[0].stops == 0)
    }

    @Test func restartOfTheOnlyTargetDoesNotStopTheRun() async throws {
        let f = try DriverFixture()
        let a = f.target()
        f.start(a)
        await until { f.runs.count == 1 }
        f.driver.stop(a.id)
        f.start(a)
        await until { f.runs[0].reconfigs.count == 1 }
        await drain()
        #expect(f.runs.count == 1)
        #expect(f.runs[0].stops == 0)
    }

    @Test func stopOfTheLastTargetStopsTheRun() async throws {
        let f = try DriverFixture()
        let a = f.target()
        f.start(a)
        await until { f.runs.count == 1 }
        f.driver.stop(a.id)
        await until { f.driver.phase == .idle && f.runs[0].stops == 1 }
        #expect(f.runs[0].stops == 1)
        #expect(f.driver.phase == .idle)
        #expect(f.delays.isEmpty)
    }

    @Test func eventsGoToTheTargetUntilItStops() async throws {
        let f = try DriverFixture()
        let a = f.target("1.1.1.1"), b = f.target("8.8.8.8")
        let ca = Collector(), cb = Collector()
        f.start(a, ca)
        f.start(b, cb)
        await until { f.runs.count == 1 }
        let run = f.runs[0]
        run.callbacks.onEvent(a.id, .sendError("x"))
        run.callbacks.onEvent(b.id, .sendError("y"))
        f.driver.stop(a.id)
        run.callbacks.onEvent(a.id, .sendError("z"))
        #expect(ca.sendErrors == ["x"])
        #expect(cb.sendErrors == ["y"])
    }

    @Test func failuresRetryWith5_10_20ThenEach60Seconds() async throws {
        let f = try DriverFixture()
        f.start(f.target())
        for n in 1...5 {
            await until { f.runs.count == n }
            f.runs[n - 1].end(.failed("The connection to the agent closed.", permanent: false))
        }
        await until { f.runs.count == 6 }
        #expect(f.delays == [5, 10, 20, 60, 60])
        #expect(f.driver.log.contains { $0.text.contains("next run in 60 s") })
    }

    @Test func eachRunTellsTheHostThatTheSessionsStartAgain() async throws {
        let f = try DriverFixture()
        var restarted: [[UUID]] = []
        f.driver.onSessionsRestarted = { restarted.append($0) }
        let a = f.target()
        f.start(a)
        await until { f.runs.count == 1 }
        f.runs[0].end(.failed("lost", permanent: false))
        await until { f.runs.count == 2 }
        #expect(restarted == [[a.id], [a.id]])
    }

    @Test func aStableRunResetsTheDelay() async throws {
        let f = try DriverFixture()
        f.driver.stableAfter = 0
        f.start(f.target())
        await until { f.runs.count == 1 }
        f.runs[0].end(.failed("lost", permanent: false))
        await until { f.runs.count == 2 }
        f.runs[1].callbacks.onState(.live)
        await until { f.driver.phase == .live }
        f.runs[1].end(.failed("lost", permanent: false))
        await until { f.runs.count == 3 }
        #expect(f.delays == [5, 5])
    }

    @Test func permanentFailureStopsRetriesUntilTheNextStart() async throws {
        let f = try DriverFixture()
        let a = f.target()
        f.start(a)
        await until { f.runs.count == 1 }
        f.runs[0].end(.failed("Host key is unknown.", permanent: true))
        await until { f.driver.phase == .failed("Host key is unknown.") }
        await drain()
        #expect(f.runs.count == 1)
        #expect(f.delays.isEmpty)

        f.driver.stop(a.id)
        f.start(a)
        await until { f.runs.count == 2 }
        #expect(f.runs.count == 2)
    }

    @Test func retryStartsAWaitingRunAtOnce() async throws {
        let f = try DriverFixture()
        f.fastRetry = false
        f.start(f.target())
        await until { f.runs.count == 1 }
        f.runs[0].end(.failed("lost", permanent: false))
        await until { if case .waiting = f.driver.phase { true } else { false } }
        guard case .waiting(let at, let reason) = f.driver.phase else { Issue.record("not waiting"); return }
        #expect(reason == "lost")
        #expect(at.timeIntervalSinceNow > 3)
        f.driver.retry()
        #expect(f.runs.count == 2)
        #expect(f.driver.phase == .connecting)
    }

    @Test func liveRunsAreWrittenToTheRunsTable() async throws {
        let f = try DriverFixture()
        f.start(f.target())
        await until { f.runs.count == 1 }
        let run = f.runs[0]
        run.callbacks.onClock(RemoteRun.ClockOffset(offset: 1.5, uncertainty: 0.01))
        run.callbacks.onState(.live)
        await until { f.driver.phase == .live }
        #expect(f.store.runs(source: f.source).count == 1)
        run.callbacks.onClock(RemoteRun.ClockOffset(offset: 1.6, uncertainty: 0.02))
        await until { f.driver.clock?.offset == 1.6 }
        run.end(.failed("lost", permanent: false))
        await until { f.runs.count == 2 }

        let rows = f.store.runs(source: f.source)
        #expect(rows.count == 1)
        let r = try #require(rows.first)
        #expect(r.id == "r1")
        #expect(r.clockOffset == 1.6)
        #expect(r.clockUncertainty == 0.02)
        #expect(r.endReason == "lost")
        #expect(r.end != nil)
    }

    /// A shorter end time while a run is live: the driver stops the run at that time.
    @Test func aNewEndTimeStopsTheRunningRun() async throws {
        let f = try DriverFixture()
        f.start(f.target())
        await until { f.runs.count == 1 }
        f.runs[0].callbacks.onState(.live)
        await until { f.driver.phase == .live }
        f.driver.until = Date().addingTimeInterval(0.3)
        await until { f.runs[0].stops == 1 }
        #expect(f.runs[0].stops == 1)
        await until { if case .ended = f.driver.phase { true } else { false } }
        #expect(f.driver.phase == .ended("The selected duration ended."))
        #expect(f.delays.isEmpty)
        #expect(f.store.runs(source: f.source).first?.endReason == "The selected duration ended.")
    }

    /// ssh error text ends with a line break. The log keeps one line, without empty lines.
    @Test func logLinesHaveNoTrailingLineBreaks() async throws {
        let f = try DriverFixture()
        f.start(f.target())
        await until { f.runs.count == 1 }
        f.runs[0].callbacks.onLog("agent: client_loop: send disconnect: Broken pipe\r\n")
        f.runs[0].callbacks.onLog("  \n")
        await until { f.driver.log.contains { $0.text.contains("Broken pipe") } }
        await drain()
        #expect(f.driver.log.last?.text == "agent: client_loop: send disconnect: Broken pipe")
        #expect(!f.driver.log.contains { $0.text.isEmpty })
    }

    @Test func theEndOfTheDurationEndsWithoutRetry() async throws {
        let f = try DriverFixture()
        f.driver.until = Date().addingTimeInterval(0.5)
        f.start(f.target())
        await until { f.runs.count == 1 }
        #expect(f.runs[0].maxDuration == 1)
        try await Task.sleep(for: .milliseconds(600))
        f.runs[0].end(.ended("The selected duration ended."))
        await until { if case .ended = f.driver.phase { true } else { false } }
        #expect(f.driver.phase == .ended("The selected duration ended."))
        #expect(f.delays.isEmpty)
    }
}
#endif
