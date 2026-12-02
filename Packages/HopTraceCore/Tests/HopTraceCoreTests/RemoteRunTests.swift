#if os(macOS)
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

/// Full runs through the fake ssh (it runs the remote commands on this Mac) with the
/// real `hoptrace-agent`, built for this Mac, as the uploaded binary.
@Suite(.serialized) struct RemoteRunTests {
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var _rounds: [(UUID, RoundRecord)] = []
        private var _states: [RemoteRun.State] = []
        private var _log: [String] = []
        func round(_ t: UUID, _ r: RoundRecord) { lock.withLock { _rounds.append((t, r)) } }
        func state(_ s: RemoteRun.State) { lock.withLock { _states.append(s) } }
        func log(_ s: String) { lock.withLock { _log.append(s) } }
        var rounds: [(UUID, RoundRecord)] { lock.withLock { _rounds } }
        var states: [RemoteRun.State] { lock.withLock { _states } }
        var log: [String] { lock.withLock { _log } }
    }

    /// The agent next to the test bundle (`.build/<config>/hoptrace-agent`).
    static var agentBinary: URL {
        let products = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug")
        return products.appendingPathComponent("hoptrace-agent")
    }

    /// An agents directory with the agent for this Mac, named as `detect` reports it.
    static func agents(in root: URL) throws -> AgentBinaries {
        let dir = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var u = utsname()
        uname(&u)
        let cpu = withUnsafeBytes(of: u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let name = "hoptrace-agent-darwin-\(cpu == "arm64" ? "aarch64" : cpu)"
        let bin = try Data(contentsOf: agentBinary)
        let gz = Process()
        gz.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gz.arguments = ["-c", agentBinary.path]
        let out = Pipe()
        gz.standardOutput = out
        try gz.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        gz.waitUntilExit()
        try data.write(to: dir.appendingPathComponent(name + ".gz"))
        try PortableSHA256.hash(bin).write(to: dir.appendingPathComponent(name + ".sha256"), atomically: true, encoding: .utf8)
        return AgentBinaries(directory: dir)
    }

    func makeRun(_ f: SSHFixture, _ e: Events, targets: [TargetConfig], binaries: AgentBinaries) -> RemoteRun {
        var settings = EngineSettings()
        settings.pacingMs = 0
        return RemoteRun(host: "ok.test", targets: targets, settings: settings, binaries: binaries, runner: f.runner(),
                         onEvent: { t, ev in if case .round(let r) = ev { e.round(t, r) } },
                         onState: { e.state($0) }, onLog: { e.log($0) })
    }

    func waitFor(_ cond: () -> Bool, seconds: Double = 20) async {
        let end = Date().addingTimeInterval(seconds)
        while !cond(), Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func runDirs(_ f: SSHFixture) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: f.base)) ?? []).filter { $0.hasPrefix("hoptrace-") }
    }

    @Test func fullRunStreamsRoundsAndCleansUp() async throws {
        let f = try SSHFixture()
        let e = Events()
        let target = TargetConfig(host: "127.0.0.1", interval: 0.5, proto: .udp)
        let run = makeRun(f, e, targets: [target], binaries: try Self.agents(in: f.root))
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 3 }
        #expect(await run.state == .live, "\(e.log)")
        #expect(runDirs(f).count == 1)
        run.stop()
        let end = await task.value
        #expect(end == .ended("Stopped."), "\(e.log)")
        #expect(e.states.contains(.live))
        #expect(e.rounds.count >= 3)
        #expect(e.rounds.allSatisfy { $0.0 == target.id && $0.1.destination.status == .answered })
        let clock = try #require(await run.clock)
        #expect(abs(clock.offset) < 0.5)
        #expect(await run.hello?.binarySHA256 != nil)
        #expect(runDirs(f).isEmpty, "the run directory must be removed")
        #expect(e.log.contains { $0.hasPrefix("cleanup: process") })
    }

    /// A new configuration while the run is live: the agent stops the removed target and
    /// starts the new one, in the same run.
    @Test func reconfigureWhileLiveChangesTheTargets() async throws {
        let f = try SSHFixture()
        let e = Events()
        let a = TargetConfig(host: "127.0.0.1", interval: 0.5, proto: .udp)
        let b = TargetConfig(host: "127.0.0.1", interval: 0.5, proto: .udp, udpPort: 33500)
        let run = makeRun(f, e, targets: [a], binaries: try Self.agents(in: f.root))
        let task = Task { await run.run() }
        await waitFor { e.rounds.contains { $0.0 == a.id } }
        var settings = EngineSettings()
        settings.pacingMs = 0
        run.reconfigure(targets: [b], settings: settings)
        await waitFor { e.rounds.filter { $0.0 == b.id }.count >= 2 }
        // Rounds of a that were in progress can arrive a short time after the change.
        try await Task.sleep(for: .milliseconds(700))
        let aCount = e.rounds.filter { $0.0 == a.id }.count
        try await Task.sleep(for: .seconds(1))
        #expect(e.rounds.filter { $0.0 == a.id }.count == aCount, "a must stop")
        #expect(e.rounds.filter { $0.0 == b.id }.count >= 2, "\(e.log) states \(e.states) a \(aCount)")
        run.stop()
        #expect(await task.value == .ended("Stopped."))
        #expect(e.states.filter { $0 == .live }.count == 1, "one run only")
    }

    /// The agent process dies (for example the host reboots): the run fails, not permanent.
    @Test func agentDeathIsAConnectionFailure() async throws {
        let f = try SSHFixture()
        let e = Events()
        let run = makeRun(f, e, targets: [TargetConfig(host: "127.0.0.1", interval: 0.5, proto: .udp)],
                          binaries: try Self.agents(in: f.root))
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 1 }
        let dir = try #require(runDirs(f).first)
        let pid = try #require(Int32(try String(contentsOfFile: "\(f.base)/\(dir)/agent.pid", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(pid, SIGKILL)
        let end = await task.value
        guard case .failed(_, let permanent) = end else {
            Issue.record("expected failure, got \(end)")
            return
        }
        #expect(!permanent)
        #expect(runDirs(f).isEmpty)
    }

    @Test func noAgentForTheHostIsPermanent() async throws {
        let f = try SSHFixture()
        let e = Events()
        let empty = f.root.appendingPathComponent("no-agents")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let run = makeRun(f, e, targets: [TargetConfig(host: "127.0.0.1")], binaries: AgentBinaries(directory: empty))
        let end = await run.run()
        guard case .failed(let msg, let permanent) = end else {
            Issue.record("expected failure, got \(end)")
            return
        }
        #expect(permanent)
        #expect(msg.contains("no agent"))
        #expect(runDirs(f).isEmpty)
    }

    @Test func unknownHostKeyIsPermanent() async throws {
        let f = try SSHFixture()
        let run = RemoteRun(host: "unknown-key.test", targets: [], settings: EngineSettings(), binaries: AgentBinaries(directory: f.root),
                        runner: f.runner(), onEvent: { _, _ in })
        let end = await run.run()
        guard case .failed(_, let permanent) = end else {
            Issue.record("expected failure, got \(end)")
            return
        }
        #expect(permanent)
    }
}
#endif
