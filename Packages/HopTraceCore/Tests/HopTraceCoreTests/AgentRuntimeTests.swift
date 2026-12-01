import Foundation
import Synchronization
import Testing
@testable import HopTraceEngine

final class FakeClock: AgentClock, @unchecked Sendable {
    private let lock = NSLock()
    private var mono = 1000.0
    private var wall = 1_700_000_000.0
    func monotonic() -> Double { lock.withLock { mono } }
    func wallTime() -> Double { lock.withLock { wall } }
    func advance(_ s: Double) { lock.withLock { mono += s; wall += s } }
}

/// Runs an `AgentRuntime` in process. Collects the frames it writes.
final class AgentHarness: @unchecked Sendable {
    let clock = FakeClock()
    let net: SimulatedNetwork
    private let lock = NSLock()
    private var _frames: [AgentWire.Frame] = []
    private var _finished = 0
    private var _prober = 0
    /// While set, `write` blocks (simulates a stalled stdout).
    private let gate = DispatchSemaphore(value: 0)
    private var blocked = false
    var runtime: AgentRuntime!

    init(lease: Double = 30, maxDuration: Double = 3600, queueLimit: Int = 4 << 20, blocked: Bool = false,
         path: [String] = ["192.168.1.1", "9.9.9.9"]) {
        net = SimulatedNetwork(path: path)
        self.blocked = blocked
        runtime = AgentRuntime(
            runID: "run-1", lease: lease, maxDuration: maxDuration, clock: clock, prober: net,
            info: AgentRuntime.Info(agentVersion: "test", os: "linux", arch: "x86_64", pid: 42, icmpPermitted: true,
                                    binarySHA256: "abc"),
            queueLimit: queueLimit,
            write: { [self] frame in
                if lock.withLock({ blocked }) { gate.wait() }
                lock.withLock { _frames.append(frame) }
                return true
            },
            shutdownProber: { [self] in lock.withLock { _prober += 1 } },
            onFinish: { [self] in lock.withLock { _finished += 1 } })
    }

    func unblock() {
        lock.withLock { blocked = false }
        for _ in 0..<1000 { gate.signal() }
    }

    var frames: [AgentWire.Frame] { lock.withLock { _frames } }
    var messages: [AgentMessage] { frames.compactMap { try? AgentMessage(frame: $0) } }
    var finished: Int { lock.withLock { _finished } }
    var proberStops: Int { lock.withLock { _prober } }

    var byes: [AgentBye] { messages.compactMap { if case .bye(let b) = $0 { b } else { nil } } }
    var rounds: [(seq: UInt64, target: UUID)] {
        messages.compactMap { if case let .round(seq, target, _) = $0 { (seq, target) } else { nil } }
    }
    var events: [AgentEvent] { messages.compactMap { if case .event(let e) = $0 { e } else { nil } } }
    var applied: [AgentConfigApplied] { messages.compactMap { if case .configApplied(let a) = $0 { a } else { nil } } }

    func send(_ m: AgentMessage) { runtime.handle(frame: m.frame) }

    func waitFor(_ what: String = "", timeout: Double = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return cond()
    }

    func settings() -> EngineSettings {
        var s = EngineSettings()
        s.pacingMs = 0
        return s
    }

    func target(_ host: String = "9.9.9.9", interval: Double = 0.5) -> TargetConfig {
        TargetConfig(host: host, interval: interval)
    }
}

@Suite struct AgentRuntimeTests {
    @Test func helloNegotiatesHighestCommonVersion() async {
        let h = AgentHarness()
        h.send(.hello(AgentHello(versions: [7, 1, 3])))
        #expect(await h.waitFor { !h.messages.isEmpty })
        guard case .helloReply(let r) = h.messages[0] else { Issue.record("no helloReply"); return }
        #expect(r.version == 1)
        #expect(r.runID == "run-1")
        #expect(r.pid == 42)
        #expect(r.binarySHA256 == "abc")
        #expect(r.icmpPermitted)
    }

    @Test func helloWithoutCommonVersionEnds() async {
        let h = AgentHarness()
        h.send(.hello(AgentHello(versions: [2, 3])))
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.error])
        #expect(h.frames.last?.type == AgentWire.FrameType.bye.rawValue)
        #expect(h.proberStops == 1)
    }

    @Test func configStartsSessionsAndRoundsHaveIncreasingSeq() async {
        let h = AgentHarness()
        let a = h.target(), b = h.target("8.8.8.8")
        h.send(.config(AgentConfig(configVersion: 3, targets: [a, b], settings: h.settings())))
        #expect(await h.waitFor { h.rounds.count >= 6 })
        #expect(h.applied.first?.configVersion == 3)
        #expect(h.applied.first?.errors.isEmpty == true)
        let seqs = h.rounds.map(\.seq)
        #expect(seqs == seqs.sorted())
        #expect(Set(seqs).count == seqs.count)
        #expect(seqs.first == 1)
        #expect(Set(h.rounds.map(\.target)) == [a.id, b.id])
        #expect(h.events.contains { $0.kind == .resolved && $0.target == a.id && $0.message == "9.9.9.9" })
    }

    @Test func removedTargetStops() async {
        let h = AgentHarness()
        let a = h.target(), b = h.target("8.8.8.8")
        h.send(.config(AgentConfig(configVersion: 1, targets: [a, b], settings: h.settings())))
        #expect(await h.waitFor { Set(h.rounds.map(\.target)).count == 2 })
        h.send(.config(AgentConfig(configVersion: 2, targets: [a], settings: h.settings())))
        #expect(await h.waitFor { h.applied.count == 2 })
        let count = h.rounds.filter { $0.target == b.id }.count
        try? await Task.sleep(for: .milliseconds(1300))
        #expect(h.rounds.filter { $0.target == b.id }.count == count)
        #expect(h.rounds.filter { $0.target == a.id }.count >= 2)
    }

    @Test func targetLimitsGiveErrors() async {
        let h = AgentHarness()
        var targets = (0..<52).map { _ in h.target(interval: 100) }
        let fast = TargetConfig(host: "9.9.9.9", interval: 0.1)
        targets[0] = fast
        h.send(.config(AgentConfig(configVersion: 1, targets: targets, settings: h.settings())))
        #expect(await h.waitFor { !h.applied.isEmpty })
        let errors = h.applied[0].errors
        #expect(errors[fast.id.uuidString] != nil)
        #expect(errors[targets[50].id.uuidString] != nil)
        #expect(errors[targets[51].id.uuidString] != nil)
        #expect(errors.count == 3)
        // Only valid targets run: the fast one sends nothing.
        #expect(await h.waitFor { h.rounds.contains { $0.target == targets[1].id } })
        #expect(!h.rounds.contains { $0.target == fast.id })
        h.send(.stop)
        #expect(await h.waitFor { h.finished == 1 })
    }

    @Test func pingRenewsLease() async {
        let h = AgentHarness(lease: 30)
        h.clock.advance(20)
        h.send(.ping(AgentPing()))
        h.clock.advance(20)
        h.runtime.checkTimers()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(h.byes.isEmpty)
        h.clock.advance(11)
        h.runtime.checkTimers()
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.lease])
    }

    @Test func leaseExpiryStopsEverythingAndByeIsLast() async {
        let h = AgentHarness(lease: 30)
        h.send(.config(AgentConfig(configVersion: 1, targets: [h.target()], settings: h.settings())))
        #expect(await h.waitFor { h.rounds.count >= 2 })
        h.clock.advance(31)
        h.runtime.checkTimers()
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.lease])
        #expect(h.frames.last?.type == AgentWire.FrameType.bye.rawValue)
        #expect(h.proberStops == 1)
        let n = h.frames.count
        try? await Task.sleep(for: .milliseconds(700))
        #expect(h.frames.count == n)
        h.runtime.checkTimers()
        h.send(.ping(AgentPing()))
        #expect(h.frames.count == n)
        #expect(h.finished == 1)
    }

    @Test func deadlineEnds() async {
        let h = AgentHarness(lease: 1000, maxDuration: 100)
        h.clock.advance(99)
        h.send(.ping(AgentPing()))
        h.runtime.checkTimers()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(h.byes.isEmpty)
        h.clock.advance(2)
        h.runtime.checkTimers()
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.deadline])
    }

    @Test func pingExtendsOrShortensDeadline() async {
        let h = AgentHarness(lease: 1000, maxDuration: 100)
        h.send(.ping(AgentPing(deadline: 500)))
        h.clock.advance(300)
        h.runtime.checkTimers()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(h.byes.isEmpty)
        h.send(.ping(AgentPing(deadline: 10)))
        h.clock.advance(11)
        h.runtime.checkTimers()
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.deadline])
    }

    @Test func stopSendsByeStopAndNothingAfter() async {
        let h = AgentHarness()
        h.send(.config(AgentConfig(configVersion: 1, targets: [h.target()], settings: h.settings())))
        #expect(await h.waitFor { h.rounds.count >= 1 })
        h.send(.stop)
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.stop])
        #expect(h.frames.last?.type == AgentWire.FrameType.bye.rawValue)
        let n = h.frames.count
        h.send(.timeProbe(AgentTimeProbe(id: 1, appTime: 1)))
        h.send(.stop)
        try? await Task.sleep(for: .milliseconds(700))
        #expect(h.frames.count == n)
        #expect(h.finished == 1)
    }

    @Test func inputEndedSendsStdinClosed() async {
        let h = AgentHarness()
        h.runtime.inputEnded()
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.byes.map(\.reason) == [.stdinClosed])
    }

    @Test func timeProbeAnswersWithAgentWallTime() async {
        let h = AgentHarness()
        h.clock.advance(5)
        h.send(.timeProbe(AgentTimeProbe(id: 9, appTime: 123)))
        #expect(await h.waitFor { !h.messages.isEmpty })
        guard case .timeReply(let r) = h.messages[0] else { Issue.record("no timeReply"); return }
        #expect(r.id == 9)
        #expect(r.appTime == 123)
        #expect(r.agentTime == 1_700_000_005)
    }

    @Test func inputBytesAreFramed() async {
        let h = AgentHarness()
        let bytes = AgentWire.encode(AgentMessage.timeProbe(AgentTimeProbe(id: 4, appTime: 1)).frame)
            + AgentWire.encode(AgentMessage.stop.frame)
        // Split in the middle of a frame.
        h.runtime.handleInput(bytes.prefix(3))
        h.runtime.handleInput(bytes.dropFirst(3))
        #expect(await h.waitFor { h.finished == 1 })
        #expect(h.messages.contains { if case .timeReply = $0 { true } else { false } })
        #expect(h.byes.map(\.reason) == [.stop])
    }

    @Test func fullQueueDropsOldestDataFramesAndSendsGap() async {
        // The writer is blocked. The queue limit is small.
        let h = AgentHarness(queueLimit: 2000, blocked: true)
        let target = UUID()
        let round = makeRound(0, hops: [("10.0.0.1", 1), ("9.9.9.9", 2)])
        h.send(.timeProbe(AgentTimeProbe(id: 1, appTime: 1)))   // taken by the blocked writer
        try? await Task.sleep(for: .milliseconds(100))
        h.send(.timeProbe(AgentTimeProbe(id: 2, appTime: 2)))   // control frame, stays in queue
        for _ in 0..<200 { h.runtime.sendDataForTest(.round(seq: 0, target: target, round)) }
        h.send(.timeProbe(AgentTimeProbe(id: 3, appTime: 3)))   // control frame, stays in queue
        h.send(.stop)
        h.unblock()
        #expect(await h.waitFor { h.finished == 1 })

        let msgs = h.messages
        let replies = msgs.compactMap { if case .timeReply(let r) = $0 { r.id } else { nil } }
        #expect(replies == [1, 2, 3])
        let gaps = msgs.compactMap { if case .gap(let g) = $0 { g } else { nil } }
        #expect(!gaps.isEmpty)
        let received = Set(h.rounds.map(\.seq))
        #expect(!received.isEmpty)
        // Every sequence number 1...200 was either received or reported in a gap, never both.
        var covered = received
        for g in gaps {
            for s in g.first...g.last {
                #expect(!received.contains(s))
                covered.insert(s)
            }
        }
        #expect(covered == Set(1...200))
        // The newest frames survive.
        #expect(received.contains(200))
        #expect(h.byes.map(\.reason) == [.stop])
        #expect(h.frames.last?.type == AgentWire.FrameType.bye.rawValue)
    }
}
