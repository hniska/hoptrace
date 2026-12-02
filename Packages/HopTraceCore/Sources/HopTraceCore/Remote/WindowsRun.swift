#if os(macOS)
import Foundation

/// One run of the PowerShell agent on a Windows host. `RemoteRun` starts it after detect.
///
/// The probe engine (`TraceSession`) runs on the Mac. Each probe and each name lookup goes
/// to the agent (`WindowsLink`). Round times come from the Mac clock, so a Windows run
/// needs no clock offset.
actor WindowsRun {
    static let maxTargets = 50
    static let minInterval = 0.5

    enum Input: Sendable {
        case line(WindowsAgentLine)
        case tick
        case stop
        case streamEnded(String?)
        case reconfigure([TargetConfig], EngineSettings)
    }

    private let host: String
    private let runID: String
    private var targets: [TargetConfig]
    private var settings: EngineSettings
    private let runner: SSHRunner
    private let options: RemoteRun.Options
    private let onEvent: @Sendable (UUID, SessionEvent) -> Void
    private let onState: @Sendable (RemoteRun.State) -> Void
    private let onLog: @Sendable (String) -> Void

    private let inputs: AsyncStream<Input>
    private let inputContinuation: AsyncStream<Input>.Continuation
    private var link: WindowsLink?
    private let budget = ResponderBudget()
    private var running: [UUID: (config: TargetConfig, session: TraceSession)] = [:]

    init(host: String, runID: String, targets: [TargetConfig], settings: EngineSettings, runner: SSHRunner,
         options: RemoteRun.Options, onEvent: @escaping @Sendable (UUID, SessionEvent) -> Void,
         onState: @escaping @Sendable (RemoteRun.State) -> Void, onLog: @escaping @Sendable (String) -> Void) {
        self.host = host
        self.runID = runID
        self.targets = targets
        self.settings = settings
        self.runner = runner
        self.options = options
        self.onEvent = onEvent
        self.onState = onState
        self.onLog = onLog
        (inputs, inputContinuation) = AsyncStream.makeStream(of: Input.self)
    }

    nonisolated func stop() { inputContinuation.yield(.stop) }

    nonisolated func reconfigure(targets: [TargetConfig], settings: EngineSettings) {
        inputContinuation.yield(.reconfigure(targets, settings))
    }

    /// Runs until the end. Returns `.ended` or `.failed`.
    func run() async -> RemoteRun.State {
        onState(.starting)
        if let swept = try? await runner.sweepWindows(host: host), !swept.removed.isEmpty {
            onLog("stopped \(swept.removed.count) old agents")
        }
        let agent: AgentProcess
        do {
            let expiry = Int(Date().timeIntervalSince1970) + options.maxDuration + 300
            agent = try runner.startWindows(host: host, runID: runID, lease: options.lease,
                                            maxDuration: options.maxDuration, expiry: expiry)
        } catch let e as SSHError {
            inputContinuation.finish()
            return .failed(e.message, permanent: e.isPermanent)
        } catch {
            inputContinuation.finish()
            return .failed("\(error)", permanent: false)
        }
        let link = WindowsLink { line in
            do { try agent.write(Data((line + "\n").utf8)) } catch {}
        }
        self.link = link
        startReaders(agent, link: link)
        let end = await converse()
        await stopSessions()
        link.close()
        await shutdown(agent)
        do {
            let r = try await runner.cleanupWindows(host: host, runID: runID)
            onLog("cleanup: process \(r.process.rawValue)")
        } catch {
            onLog("cleanup failed (the agent stops by its lease): \(error)")
        }
        return end
    }

    // MARK: Conversation

    private func startReaders(_ agent: AgentProcess, link: WindowsLink) {
        let c = inputContinuation
        let log = onLog
        Task.detached {
            let splitter = LineSplitter()
            var started = false
            var noise: [String] = []
            func handle(_ raw: String) {
                let text = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                guard started else {
                    if text == WindowsAgent.magic { started = true } else if noise.count < 20 { noise.append(text) }
                    return
                }
                let line = WindowsAgentLine(text)
                // Replies go to the waiting probe at once, not through the actor.
                if !link.deliver(line) { c.yield(.line(line)) }
            }
            for await chunk in agent.stdout {
                for l in splitter.feed(chunk) { handle(l) }
            }
            if let rest = splitter.finish() { handle(rest) }
            if !started, !noise.isEmpty {
                log("output before the agent started: \(noise.joined(separator: " | ").prefix(500))")
            }
            c.yield(.streamEnded(nil))
        }
        Task.detached {
            for await line in agent.stderrLines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                log("agent: \(line)")
            }
        }
        Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if case .terminated = c.yield(.tick) { return }
            }
        }
    }

    private enum Phase { case hello, live, stopping }

    private func converse() async -> RemoteRun.State {
        var phase = Phase.hello
        let clock = ContinuousClock()
        var deadline = clock.now + .seconds(options.replyTimeout)
        var lastPing = clock.now
        var stopRequested = false

        for await input in inputs {
            switch input {
            case .stop:
                if phase == .stopping { continue }
                stopRequested = true
                phase = .stopping
                onState(.stopping)
                link?.send("S")
                deadline = clock.now + .seconds(5)

            case .tick:
                if clock.now > deadline {
                    if phase == .stopping { return .ended("The agent did not confirm the stop.") }
                    if phase == .hello { return .failed("The agent did not reply in time.", permanent: false) }
                }
                if phase == .live, clock.now - lastPing >= .seconds(options.heartbeat) {
                    lastPing = clock.now
                    link?.send("H")
                }

            case let .reconfigure(newTargets, newSettings):
                targets = newTargets
                settings = newSettings
                if phase == .live { await apply() }

            case .streamEnded(let why):
                if phase == .stopping, stopRequested { return .ended("Stopped.") }
                return .failed(why ?? "The connection to the agent closed.", permanent: false)

            case .line(let line):
                switch line {
                case let .info(pid, ps, lang, cpu, os):
                    onLog("agent: PowerShell \(ps) (\(lang)) pid \(pid) on Windows \(os) \(cpu)")
                    guard phase == .hello else { continue }
                    phase = .live
                    lastPing = clock.now
                    link?.send("H")
                    await apply()
                    onState(.live)
                case .bye(let reason, let message):
                    switch reason {
                    case "stop": return .ended("Stopped.")
                    case "lease": return .failed("The agent stopped: no heartbeat from the app.", permanent: false)
                    case "deadline": return .ended("The selected duration ended.")
                    case "stdinClosed": return .failed("The connection to the agent closed.", permanent: false)
                    default: return .failed("The agent stopped with an error: \(message)", permanent: false)
                    }
                case .log(let text): onLog("agent: \(text)")
                case .unknown(let text): onLog("agent sent a line that is not valid: \(text.prefix(200))")
                case .probe, .probeError, .resolved, .resolveError: continue   // late replies
                }
            }
        }
        return .ended("Stopped.")
    }

    /// Starts, changes and stops the sessions so that they agree with `targets`.
    private func apply() async {
        guard let link else { return }
        var wanted: [TargetConfig] = []
        var seen = Set<UUID>()
        for (index, t) in targets.enumerated() {
            var problem: String?
            if index >= Self.maxTargets { problem = "too many targets (maximum \(Self.maxTargets))" }
            else if t.interval < Self.minInterval { problem = "interval too short (minimum \(Self.minInterval) s)" }
            else if t.proto != .icmp { problem = "UDP is not available on Windows hosts. Use ICMP." }
            else if !seen.insert(t.id).inserted { problem = "duplicate target id" }
            if let problem {
                onLog("target \(t.id): \(problem)")
                onEvent(t.id, .resolveFailed(problem))
            } else if !t.paused {
                wanted.append(t)
            }
        }
        budget.configure(rate: settings.sharedHopBudget, burst: settings.sharedHopBurst)
        for (id, entry) in running where wanted.first(where: { $0.id == id }) != entry.config {
            await entry.session.stop()
            running[id] = nil
        }
        let onEvent = self.onEvent
        for t in wanted {
            if let entry = running[t.id] {
                await entry.session.update(settings: settings)
                continue
            }
            let id = t.id
            let session = TraceSession(config: t, prober: link, budget: budget, settings: settings,
                                       resolver: { try await link.resolve($0, family: $1, current: $2) },
                                       emit: { onEvent(id, $0) })
            running[id] = (t, session)
            await session.start()
        }
    }

    private func stopSessions() async {
        for entry in running.values { await entry.session.stop() }
        running.removeAll()
    }

    private func shutdown(_ agent: AgentProcess) async {
        agent.closeStdin()
        let exited = Task { await agent.waitForExit() }
        let timer = Task {
            try? await Task.sleep(for: .seconds(5))
            agent.terminate()
        }
        _ = await exited.value
        timer.cancel()
        inputContinuation.finish()
    }
}
#endif
