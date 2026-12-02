#if os(macOS)
import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct WindowsAgentTests {
    // MARK: Command line

    /// Characters that `cmd.exe` changes or that need quotes.
    static let cmdSpecial = Set("\"'&|<>^%")

    @Test func stubNeedsNoQuotesInCmd() {
        let cmd = WindowsAgent.command(tag: WindowsAgent.agentTag(runID: "r0123456789ab", expiry: 1_800_000_000))
        #expect(cmd.hasPrefix("powershell -NoLogo -NoProfile -NonInteractive -Command "))
        #expect(!cmd.contains { Self.cmdSpecial.contains($0) })
        #expect(cmd.contains("hoptrace-r0123456789ab-1800000000"))
        #expect(cmd.count < 1000)
    }

    @Test func detectCommandUsesOnlyPercentOS() {
        let cmd = WindowsAgent.detectCommand(marker: "HOPTRACE-MARKER-ABC")
        // Single quotes are normal characters in cmd.exe; PowerShell reads them as strings.
        #expect(!cmd.contains { "\"&|<>^".contains($0) })
        #expect(cmd.replacingOccurrences(of: "%OS%", with: "").contains("%") == false)
        #expect(cmd.contains("Write-Output HOPTRACE-MARKER-ABC os=Windows cmd=%OS%"))
    }

    @Test func payloadStartsWithTheLineCount() {
        let p = String(decoding: WindowsAgent.payload(script: "a\r\nb\nc"), as: UTF8.self)
        #expect(p == "3\na\nb\nc\n")
        let agent = WindowsAgent.agentScript(runID: "r1", lease: 30, maxDuration: 900)
        let lines = String(decoding: WindowsAgent.payload(script: agent), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(Int(lines[0]) == lines.count - 2)   // count line and the last line end
        #expect(agent.contains("$Lease = 30") && agent.contains("$MaxDuration = 900") && agent.contains("HOPTRACE-AGENT"))
        #expect(agent.unicodeScalars.allSatisfy { $0.isASCII })
    }

    @Test func cpuNames() {
        #expect(WindowsAgent.cpuName("AMD64") == "x86_64")
        #expect(WindowsAgent.cpuName("ARM64") == "aarch64")
    }

    @Test func literalDoublesSingleQuotes() {
        #expect(WindowsAgent.literal("a'b") == "'a''b'")
    }

    // MARK: Lines

    @Test func parsesAgentLines() {
        #expect(WindowsAgentLine("I 108 5.1.26100.9818 FullLanguage AMD64 10.0.26200.0")
                == .info(pid: 108, psVersion: "5.1.26100.9818", languageMode: "FullLanguage", cpu: "AMD64", osVersion: "10.0.26200.0"))
        #expect(WindowsAgentLine("P 12 TtlExpired 10.131.236.114 26.482\r")
                == .probe(id: 12, status: "TtlExpired", from: "10.131.236.114", rttMs: 26.482))
        #expect(WindowsAgentLine("P 12 Success 1.1.1.1 20.5 extra=1")
                == .probe(id: 12, status: "Success", from: "1.1.1.1", rttMs: 20.5))
        #expect(WindowsAgentLine("PE 99 Exception calling \"Parse\"") == .probeError(id: 99, message: "Exception calling \"Parse\""))
        #expect(WindowsAgentLine("R 1 1.0.0.1,1.1.1.1") == .resolved(id: 1, addresses: ["1.0.0.1", "1.1.1.1"]))
        #expect(WindowsAgentLine("R 1") == .resolved(id: 1, addresses: []))
        #expect(WindowsAgentLine("RE 2 No such host is known") == .resolveError(id: 2, message: "No such host is known"))
        #expect(WindowsAgentLine("B stop") == .bye(reason: "stop", message: ""))
        #expect(WindowsAgentLine("B error Out of memory") == .bye(reason: "error", message: "Out of memory"))
        #expect(WindowsAgentLine("L unknown message: X") == .log("unknown message: X"))
        #expect(WindowsAgentLine("P x Success 1.1.1.1 2") == .unknown("P x Success 1.1.1.1 2"))
        #expect(WindowsAgentLine("Z") == .unknown("Z"))
    }

    @Test func statusMapping() {
        let a = IPAddr("10.0.0.1")!
        #expect(WindowsLink.outcome(status: "Success", from: "10.0.0.1", rttMs: 3) == .reply(from: a, rttMs: 3, kind: .echoReply))
        #expect(WindowsLink.outcome(status: "TtlExpired", from: "10.0.0.1", rttMs: 3) == .reply(from: a, rttMs: 3, kind: .timeExceeded))
        #expect(WindowsLink.outcome(status: "TimeExceeded", from: "fe80::1%12", rttMs: 3)
                == .reply(from: IPAddr("fe80::1")!, rttMs: 3, kind: .timeExceeded))
        #expect(WindowsLink.outcome(status: "DestinationHostUnreachable", from: "10.0.0.1", rttMs: 3)
                == .reply(from: a, rttMs: 3, kind: .unreachable(code: 1)))
        #expect(WindowsLink.outcome(status: "TimedOut", from: "0.0.0.0", rttMs: 3000) == .timeout)
        #expect(WindowsLink.outcome(status: "PacketTooBig", from: "10.0.0.1", rttMs: 3) == .failed("Windows ping: PacketTooBig"))
    }

    // MARK: Link

    final class Wire: @unchecked Sendable {
        let lock = NSLock()
        var lines: [String] = []
        func add(_ l: String) { lock.withLock { lines.append(l) } }
        var all: [String] { lock.withLock { lines } }
    }

    func request(ttl: Int = 3, proto: ProbeProtocol = .icmp, timeout: Duration = .milliseconds(1500)) -> ProbeRequest {
        let flow = ProbeFlow(id: UUID(), proto: proto, icmpIdentifier: 1, flowSum: 0, udpPort: 33434)
        return ProbeRequest(destination: IPAddr("1.1.1.1")!, ttl: ttl, round: 0, sequence: 1, flow: flow,
                            timeout: timeout, payloadLength: 32)
    }

    func waitFor(_ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func probeSendsALineAndGetsTheReply() async {
        let wire = Wire()
        let link = WindowsLink { wire.add($0) }
        async let outcome = link.probe(request(ttl: 4))
        await waitFor { !wire.all.isEmpty }
        #expect(wire.all == ["P 1 1.1.1.1 4 1500 32"])
        #expect(link.deliver(.probe(id: 1, status: "TtlExpired", from: "10.0.0.4", rttMs: 7.5)))
        #expect(await outcome == .reply(from: IPAddr("10.0.0.4")!, rttMs: 7.5, kind: .timeExceeded))
        #expect(!link.deliver(.log("x")))
    }

    @Test func noReplyIsNotMeasuredAndCloseEndsTheWait() async {
        let wire = Wire()
        let link = WindowsLink { wire.add($0) }
        link.linkMargin = .milliseconds(50)
        #expect(await link.probe(request(timeout: .milliseconds(10))) == .failed("no reply from the Windows agent"))
        async let pending = link.probe(request())
        await waitFor { wire.all.count == 2 }
        link.close()
        #expect(await pending == .notProbed)
        #expect(await link.probe(request()) == .notProbed)
    }

    /// The SSH link stops (for example the Mac sleeps or the network breaks): no replies
    /// come. That is not loss on the path. The round must have no lost hops, so the
    /// statistics and the alerts do not show a false loss.
    @Test func noReplyFromTheAgentIsNotLoss() async throws {
        let link = WindowsLink { _ in }
        link.linkMargin = .milliseconds(50)
        var settings = EngineSettings()
        settings.timeout = 0.05
        settings.pacingMs = 0
        let session = TraceSession(config: TargetConfig(host: "1.1.1.1"), prober: link, budget: ResponderBudget(rate: 0),
                                   settings: settings, address: IPAddr("1.1.1.1")) { _ in }
        let r = try #require(await session.runRound(index: 0, at: Date()))
        #expect(!r.hops.contains { $0.status == .lost })
        #expect(r.destination.status != .lost)
        #expect(r.destination.status == .failed)
    }

    @Test func udpIsNotSent() async {
        let wire = Wire()
        let link = WindowsLink { wire.add($0) }
        guard case .failed(let m) = await link.probe(request(proto: .udp)) else { Issue.record("not failed"); return }
        #expect(m.contains("UDP"))
        #expect(wire.all.isEmpty)
    }

    @Test func resolveOnTheAgent() async throws {
        let wire = Wire()
        let link = WindowsLink { wire.add($0) }
        // An IP address needs no lookup.
        #expect(try await link.resolve("9.9.9.9", family: .auto, current: nil) == IPAddr("9.9.9.9"))
        async let ip = link.resolve("one.one.one.one", family: .v4, current: nil)
        await waitFor { !wire.all.isEmpty }
        #expect(wire.all == ["R 1 one.one.one.one"])
        link.deliver(.resolved(id: 1, addresses: ["2606:4700::1111", "1.1.1.1"]))
        #expect(try await ip == IPAddr("1.1.1.1"))

        let bad = Task { try await link.resolve("no.example", family: .auto, current: nil) }
        await waitFor { wire.all.count == 2 }
        link.deliver(.resolveError(id: 2, message: "No such host is known"))
        await #expect(throws: WindowsLink.ResolveError.self) { try await bad.value }
        await #expect(throws: WindowsLink.ResolveError.self) { try await link.resolve("bad host", family: .auto, current: nil) }
    }
}

/// Full Windows runs through the fake ssh and the fake PowerShell agent.
@Suite(.serialized) struct WindowsRunTests {
    typealias Events = RemoteRunTests.Events

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var events: [(UUID, SessionEvent)] = []
        func add(_ t: UUID, _ e: SessionEvent) { lock.withLock { events.append((t, e)) } }
        var all: [(UUID, SessionEvent)] { lock.withLock { events } }
    }

    func makeRun(_ f: SSHFixture, host: String = "windows.test", targets: [TargetConfig], seen: Seen, e: Events) -> RemoteRun {
        var settings = EngineSettings()
        settings.pacingMs = 0
        settings.timeout = 1
        return RemoteRun(host: host, targets: targets, settings: settings,
                         binaries: AgentBinaries(directory: f.root), runner: f.runner(),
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

    @Test func runResolvesOnTheHostStreamsRoundsAndStops() async throws {
        let f = try SSHFixture()
        let e = Events(), seen = Seen()
        let t = TargetConfig(host: "example.test", interval: 0.5, family: .v4)
        let run = makeRun(f, targets: [t], seen: seen, e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 2 }
        run.stop()
        let end = await task.value

        #expect(end == .ended("Stopped."))
        #expect(!e.states.contains(.uploading))
        #expect(e.states.contains(.live))
        #expect(seen.all.contains { if $0.0 == t.id, case .resolved(let ip) = $0.1 { ip == IPAddr("192.0.2.7") } else { false } })
        let r = try #require(e.rounds.first?.1)
        #expect(r.destinationTTL == 3)
        #expect(r.hops.map(\.responder) == [IPAddr("10.0.0.1"), IPAddr("10.0.0.2"), IPAddr("192.0.2.7")])
        #expect(r.destination.rtt == 5.25)
        #expect(r.hops[0].rtt == 1.5)
        // Rounds use the clock of this Mac.
        #expect(abs(r.time.timeIntervalSinceNow) < 30)
        let lines = (try? String(contentsOf: f.root.appendingPathComponent("windows-lines"), encoding: .utf8)) ?? ""
        #expect(lines.contains("H\n"))
        #expect(lines.contains("S\n"))
        #expect(e.log.contains { $0.contains("PowerShell 5.1") })
        #expect(e.log.contains { $0.contains("cleanup") })
    }

    @Test func udpTargetGetsAMessage() async throws {
        let f = try SSHFixture()
        let e = Events(), seen = Seen()
        let udp = TargetConfig(host: "1.1.1.1", interval: 0.5, proto: .udp)
        let icmp = TargetConfig(host: "8.8.8.8", interval: 0.5)
        let run = makeRun(f, targets: [udp, icmp], seen: seen, e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.contains { $0.0 == icmp.id } }
        run.stop()
        _ = await task.value
        let messages = seen.all.compactMap { t, ev -> String? in
            if t == udp.id, case .resolveFailed(let m) = ev { return m } else { return nil }
        }
        #expect(messages.contains { $0.contains("UDP is not available") })
        #expect(!e.rounds.contains { $0.0 == udp.id })
    }

    @Test func agentEndOfStreamIsAConnectionFailure() async throws {
        let f = try SSHFixture()
        let e = Events()
        let run = makeRun(f, targets: [TargetConfig(host: "1.1.1.1", interval: 0.5)], seen: Seen(), e: e)
        let task = Task { await run.run() }
        await waitFor { e.rounds.count >= 1 }
        // The fake agent stops when its stdin closes: kill its python process.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", f.root.appendingPathComponent("fake-windows.py").path]
        try p.run()
        p.waitUntilExit()
        let end = await task.value
        guard case let .failed(_, permanent) = end else { Issue.record("not failed: \(end)"); return }
        #expect(!permanent)
    }
}
#endif
