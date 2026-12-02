#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

/// The root of the repository.
private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

@Suite struct WindowsAgentTests {
    // MARK: Command line

    /// Characters that `cmd.exe` changes or that need quotes.
    static let cmdSpecial = Set("\"'&|<>^%")

    @Test func stubNeedsNoQuotesInCmd() {
        let cmd = WindowsAgent.command(tag: "script")
        #expect(cmd.hasPrefix("powershell -NoLogo -NoProfile -NonInteractive -Command "))
        #expect(!cmd.contains { Self.cmdSpecial.contains($0) })
        #expect(cmd.count < 1000)
    }

    @Test func detectCommandUsesOnlyPercentOS() {
        let cmd = WindowsAgent.detectCommand(marker: "HOPTRACE-MARKER-ABC")
        // Single quotes are normal characters in cmd.exe; PowerShell reads them as strings.
        #expect(!cmd.contains { "\"&|<>^".contains($0) })
        #expect(cmd.replacingOccurrences(of: "%OS%", with: "").contains("%") == false)
        #expect(cmd.contains("Write-Output HOPTRACE-MARKER-ABC os=Windows cmd=%OS%"))
    }

    @Test func startCommandLetsCmdExpandTheUserFolder() {
        let cmd = WindowsAgent.startCommand(runName: "r0123-1800000000", runID: "r0123", lease: 30, maxDuration: 900)
        #expect(cmd == #"cd /d "%LOCALAPPDATA%\HopTrace\runs\r0123-1800000000" && .\hoptrace-agent.exe --stdio --run-id r0123 --run-dir . --lease 30 --max-duration 900"#)
        // Two quotes only, and the command does not start with a quote (cmd /c keeps them then).
        #expect(cmd.filter { $0 == "\"" }.count == 2)
        #expect(!cmd.hasPrefix("\""))
    }

    @Test func payloadHasTheCountTheScriptAndTheData() {
        let p = String(decoding: WindowsAgent.payload(script: "a\r\nb", data: ["X", "END"]), as: UTF8.self)
        #expect(p == "2\na\nb\nX\nEND\n")
    }

    @Test func uploadLinesAreShortAndEndWithEND() throws {
        let data = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let lines = WindowsAgent.uploadLines(data)
        #expect(lines.last == "END")
        #expect(lines.dropLast().allSatisfy { $0.count <= WindowsAgent.base64LineLength })
        #expect(lines.count == 5)
        #expect(Data(base64Encoded: lines.dropLast().joined()) == data)
    }

    @Test func scriptsUseLiteralsForValues() {
        let install = WindowsAgent.installScript(marker: "M1", runName: "r1-2")
        #expect(install.contains(#"(Join-Path $env:LOCALAPPDATA 'HopTrace\runs\r1-2')"#))
        #expect(install.contains("$out.WriteLine('M1')"))
        let cleanup = WindowsAgent.cleanupScript(marker: "M2", runName: "r1-2", runID: "r1")
        #expect(cleanup.contains("Stop-Agent 'r1'"))
        #expect(cleanup.contains("Name='hoptrace-agent.exe'"))
        #expect(WindowsAgent.sweepScript(marker: "M3").contains("'^(r[0-9a-f]+)-([0-9]+)$'"))
        #expect(WindowsAgent.sweepScript(marker: "M3").contains("'agent.pid'"))
        #expect(WindowsAgent.sweepScript(marker: "M3").contains("(Find-Agent $Matches[1]).Count -eq 0"))
    }

    @Test func cpuNames() {
        #expect(WindowsAgent.cpuName("AMD64") == "x86_64")
        #expect(WindowsAgent.cpuName("ARM64") == "aarch64")
    }

    @Test func literalDoublesSingleQuotes() {
        #expect(WindowsAgent.literal("a'b") == "'a''b'")
    }

    // MARK: Raw round frame

    static let fixtureRound = AgentRawRound(
        index: 3, time: Date(timeIntervalSince1970: 1_700_000_000.25), destination: IPAddr("192.0.2.7")!,
        outcomes: [.reply(from: IPAddr("10.0.0.1")!, rttMs: 1.5, kind: .timeExceeded), .timeout, .notProbed,
                   .failed("no route"), .reply(from: IPAddr("192.0.2.7")!, rttMs: 12.25, kind: .unreachable(code: 3)),
                   .reply(from: IPAddr("2001:db8::7")!, rttMs: 20, kind: .echoReply)])
    static let fixtureTarget = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    /// The Go agent (`agent-windows`) tests the same bytes.
    @Test func rawRoundAgreesWithTheGoAgentFixture() throws {
        let hex = try String(contentsOf: repoRoot.appendingPathComponent("agent-windows/testdata/rawround.hex"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let message = AgentMessage.rawRound(seq: 7, target: Self.fixtureTarget, Self.fixtureRound)
        // The fixture is the frame body.
        #expect(message.frame.body.map { String(format: "%02x", $0) }.joined() == hex)
        let bytes = AgentWire.encode(message.frame)

        var reader = AgentWire.Reader(expectMagic: false)
        let frames = try reader.feed(bytes)
        guard case let .rawRound(seq, target, round)? = try AgentMessage(frame: frames[0]) else {
            Issue.record("not a raw round")
            return
        }
        #expect(seq == 7)
        #expect(target == Self.fixtureTarget)
        #expect(round == Self.fixtureRound)
    }

    @Test func rawRoundWithABadOutcomeIsAnError() {
        var body = AgentMessage.rawRound(seq: 1, target: Self.fixtureTarget, Self.fixtureRound).frame.body
        body[32 + 4 + 5 + 1] = 9   // tag of the first outcome
        #expect(throws: AgentMessage.DecodeError.self) {
            _ = try AgentMessage(frame: AgentWire.Frame(type: AgentWire.FrameType.rawRound.rawValue, body: body))
        }
    }
}

/// The macOS build of the Go agent with a simulated network (`scripts/build-agent-sim.sh`).
/// Path: TTL 1–3 are routers 10.99.0.<ttl> (rtt = ttl ms), TTL 4 is the destination (5 ms).
enum SimAgent {
    static let lock = NSLock()
    nonisolated(unsafe) static var built: Result<URL, Error>?

    struct BuildError: Error, CustomStringConvertible { var description: String }

    static func binary() throws -> URL {
        try lock.withLock {
            if let built { return try built.get() }
            let r = Result { try build() }
            built = r
            return try r.get()
        }
    }

    private static func build() throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("hoptrace-agent-sim-\(UUID().uuidString.prefix(8))")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-lc", "\"$0\" \"$1\"", repoRoot.appendingPathComponent("scripts/build-agent-sim.sh").path, out.path]
        p.currentDirectoryURL = repoRoot
        let err = Pipe()
        p.standardError = err
        p.standardOutput = err
        try p.run()
        let text = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: out.path) else {
            throw BuildError(description: "build-agent-sim.sh failed: \(String(decoding: text, as: UTF8.self))")
        }
        return out
    }

    /// Writes the agent as `hoptrace-agent-windows-x86_64.gz` and `.sha256` into `dir`.
    static func install(in dir: URL, sha256 override: String? = nil) throws {
        let exe = try Data(contentsOf: try binary())
        let gz = try SSHFixture.gzip(data: exe)
        try gz.write(to: dir.appendingPathComponent("hoptrace-agent-windows-x86_64.gz"))
        let sha = override ?? SHA256.hash(data: exe).map { String(format: "%02x", $0) }.joined()
        try (sha + "\n").write(to: dir.appendingPathComponent("hoptrace-agent-windows-x86_64.sha256"), atomically: true, encoding: .utf8)
    }
}

/// Full Windows runs through the fake ssh and the simulated Go agent.
@Suite(.serialized) struct WindowsRunTests {
    typealias Events = RemoteRunTests.Events

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var events: [(UUID, SessionEvent)] = []
        func add(_ t: UUID, _ e: SessionEvent) { lock.withLock { events.append((t, e)) } }
        var all: [(UUID, SessionEvent)] { lock.withLock { events } }
    }

    func makeRun(_ f: SSHFixture, host: String = "windows.test", targets: [TargetConfig], seen: Seen, e: Events,
                 binaries: URL? = nil) -> RemoteRun {
        var settings = EngineSettings()
        settings.pacingMs = 0
        settings.timeout = 1
        return RemoteRun(host: host, targets: targets, settings: settings,
                         binaries: AgentBinaries(directory: binaries ?? f.root), runner: f.runner(),
                         onEvent: { t, ev in
                             seen.add(t, ev)
                             if case .round(let r) = ev { e.round(t, r) }
                         },
                         onState: { e.state($0) }, onLog: { e.log($0) })
    }

    func waitFor(_ cond: () -> Bool, seconds: Double = 20) async {
        let end = Date().addingTimeInterval(seconds)
        while !cond(), Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func runFolders(_ f: SSHFixture) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: f.root.appendingPathComponent("winruns").path)) ?? []
    }

    @Test func detectFindsWindows() async throws {
        let f = try SSHFixture()
        let info = try await f.runner().detect(host: "windows.test")
        #expect(info.isWindows)
        #expect(info.os == "Windows")
        #expect(info.cpu == "x86_64")
        #expect(info.icmpPermitted)
        #expect(info.windows?.osName == "Microsoft Windows 11 Pro")
        #expect(info.windows?.shellIsCmd == true)
        #expect(info.windows?.problem == nil)
    }

    @Test func constrainedLanguageModeIsPermanent() async throws {
        let f = try SSHFixture()
        let e = Events()
        let run = makeRun(f, host: "windows-clm.test", targets: [TargetConfig(host: "1.1.1.1")], seen: Seen(), e: e)
        let end = await run.run()
        guard case let .failed(m, permanent) = end else { Issue.record("not failed: \(end)"); return }
        #expect(permanent)
        #expect(m.contains("FullLanguage"))
    }

    @Test func noAgentForTheCPUIsPermanent() async throws {
        let f = try SSHFixture()
        let empty = f.root.appendingPathComponent("no-agents")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let end = await makeRun(f, targets: [TargetConfig(host: "1.1.1.1")], seen: Seen(), e: Events(), binaries: empty).run()
        #expect(end == .failed("There is no agent for Windows x86_64.", permanent: true))
    }

    @Test func icmpRunInstallsStreamsRoundsStopsAndCleansUp() async throws {
        let f = try SSHFixture()
        try SimAgent.install(in: f.root)
        let e = Events(), seen = Seen()
        let t = TargetConfig(host: "example.test", interval: 0.5, family: .v4)
        let run = makeRun(f, targets: [t], seen: seen, e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 3 }
        #expect(runFolders(f).count == 1)
        run.stop()
        let end = await task.value

        #expect(end == .ended("Stopped."))
        #expect(e.states.contains(.uploading))
        #expect(e.states.contains(.live))
        #expect(seen.all.contains { if $0.0 == t.id, case .resolved(let ip) = $0.1 { ip == IPAddr("192.0.2.7") } else { false } })
        // The app makes the records from the raw rounds.
        let r = try #require(e.rounds.last?.1)
        #expect(r.destinationTTL == 4)
        #expect(r.hops.map(\.responder) == [IPAddr("10.99.0.1"), IPAddr("10.99.0.2"), IPAddr("10.99.0.3"), IPAddr("192.0.2.7")])
        #expect(r.hops[0].rtt == 1)
        #expect(r.destination.rtt == 5)
        #expect(r.destination.status == .answered)
        #expect(!r.destination.unreachable)
        #expect(abs(r.time.timeIntervalSinceNow) < 30)
        #expect(e.rounds.map(\.1.index) == Array(0..<e.rounds.count))
        #expect(e.log.contains { $0.contains("agent go-") && $0.contains("protocol 1") })
        #expect(!e.log.contains { $0.contains("warning: the agent binary has SHA-256") })
        #expect(e.log.contains { $0.contains("cleanup: process") && $0.contains("folder removed") })
        #expect(runFolders(f).isEmpty)
    }

    @Test func udpRunEndsAtThePortUnreachableOfTheDestination() async throws {
        let f = try SSHFixture()
        try SimAgent.install(in: f.root)
        let e = Events()
        let t = TargetConfig(host: "192.0.2.9", interval: 0.5, proto: .udp)
        let run = makeRun(f, targets: [t], seen: Seen(), e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 2 }
        run.stop()
        _ = await task.value
        let r = try #require(e.rounds.last?.1)
        #expect(r.destinationTTL == 4)
        #expect(r.destination.unreachable)
        #expect(r.destination.responder == IPAddr("192.0.2.9"))
    }

    @Test func aChangedTargetStartsANewRoundSeries() async throws {
        let f = try SSHFixture()
        try SimAgent.install(in: f.root)
        let e = Events()
        var t = TargetConfig(host: "192.0.2.10", interval: 0.5)
        let run = makeRun(f, targets: [t], seen: Seen(), e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 3 }
        let before = e.rounds.count
        t.interval = 0.6
        var settings = EngineSettings()
        settings.pacingMs = 0
        settings.timeout = 1
        run.reconfigure(targets: [t], settings: settings)
        await waitFor { e.rounds.count >= before + 2 }
        run.stop()
        _ = await task.value
        // The agent starts the target again at round 0; the app makes a new builder.
        let after = e.rounds.dropFirst(before).map(\.1)
        #expect(after.contains { $0.index == 0 })
        #expect(after.allSatisfy { $0.destinationTTL == 4 })
    }

    @Test func aWrongChecksumStopsTheRunAndRemovesTheFolder() async throws {
        let f = try SSHFixture()
        try SimAgent.install(in: f.root, sha256: String(repeating: "0", count: 64))
        let e = Events()
        let end = await makeRun(f, targets: [TargetConfig(host: "1.1.1.1")], seen: Seen(), e: e).run()
        guard case let .failed(m, permanent) = end else { Issue.record("not failed: \(end)"); return }
        #expect(!permanent)
        #expect(m.contains("SHA-256"))
        #expect(!e.states.contains(.live))
        #expect(runFolders(f).isEmpty)
    }

    @Test func aKilledAgentIsAConnectionFailure() async throws {
        let f = try SSHFixture()
        try SimAgent.install(in: f.root)
        let e = Events()
        let run = makeRun(f, targets: [TargetConfig(host: "1.1.1.1", interval: 0.5)], seen: Seen(), e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 1 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-9", "-f", "hoptrace-agent --stdio --run-id \(run.runID) "]
        try p.run()
        p.waitUntilExit()
        let end = await task.value
        guard case let .failed(_, permanent) = end else { Issue.record("not failed: \(end)"); return }
        #expect(!permanent)
        #expect(runFolders(f).isEmpty)
    }

    @Test func sweepRemovesExpiredAndDeadRuns() async throws {
        let f = try SSHFixture()
        let runs = f.root.appendingPathComponent("winruns")
        let future = "99999999999"
        // Expired; not expired and no agent.pid (an upload can be in progress);
        // not expired, agent.pid, agent dead (the app stopped without cleanup);
        // not expired, agent.pid, agent alive; not a run folder.
        for name in ["r0123-1000", "r0456-\(future)", "r0789-\(future)", "r0abc-\(future)", "notarun"] {
            try FileManager.default.createDirectory(at: runs.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["r0789-\(future)", "r0abc-\(future)"] {
            try "4242\n".write(to: runs.appendingPathComponent(name).appendingPathComponent("agent.pid"), atomically: true, encoding: .utf8)
        }
        let live = Process()
        live.executableURL = URL(fileURLWithPath: "/bin/bash")
        live.arguments = ["-c", "exec -a 'hoptrace-agent --stdio --run-id r0abc --run-dir .' sleep 60"]
        try live.run()
        defer { live.terminate() }
        try await Task.sleep(for: .milliseconds(200))

        let report = try await f.runner().sweepWindows(host: "windows.test")
        #expect(report.removed.sorted() == ["r0123-1000", "r0789-\(future)"])
        #expect(report.kept == 3)
        #expect(runFolders(f).sorted() == ["notarun", "r0456-\(future)", "r0abc-\(future)"])
        #expect(live.isRunning)
    }

    /// The agent writes `agent.pid` in its run folder, so that the sweep can tell a stopped
    /// run from an upload in progress.
    @Test func agentWritesPIDFileInRunFolder() async throws {
        let f = try SSHFixture()
        let exe = try Data(contentsOf: try SimAgent.binary())
        let sha = SHA256.hash(data: exe).map { String(format: "%02x", $0) }.joined()
        let r = f.runner()
        let id = "r00aa11bb22cc"
        let expiry = Int(Date().timeIntervalSince1970) + 600
        let name = try await r.installWindows(host: "windows.test", runID: id, expiry: expiry,
                                              gzipData: try SSHFixture.gzip(data: exe), sha256: sha)
        let agent = try r.startWindows(host: "windows.test", runName: name, runID: id, lease: 30, maxDuration: 60)
        defer { agent.terminate() }
        let pidFile = f.root.appendingPathComponent("winruns").appendingPathComponent(name).appendingPathComponent("agent.pid")
        var text = ""
        for _ in 0..<50 where text.isEmpty {
            text = (try? String(contentsOf: pidFile, encoding: .utf8)) ?? ""
            if text.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > 0)
    }
}
#endif
