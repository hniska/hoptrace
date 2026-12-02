#if os(macOS)
import Foundation

/// The agent binaries that the app can upload: `hoptrace-agent-<os>-<cpu>.gz` with the
/// SHA-256 of the unpacked binary in `hoptrace-agent-<os>-<cpu>.sha256`.
public struct AgentBinaries: Sendable {
    public var directory: URL

    public init(directory: URL) { self.directory = directory }

    public struct Binary: Sendable {
        public var name: String
        public var gzip: Data
        public var sha256: String
    }

    /// `os` and `cpu` as `uname -s` and `uname -m` print them.
    public func binary(os: String, cpu: String) -> Binary? {
        let cpu = cpu == "arm64" ? "aarch64" : cpu
        let name = "hoptrace-agent-\(os.lowercased())-\(cpu)"
        guard let gz = try? Data(contentsOf: directory.appendingPathComponent(name + ".gz")),
              let sum = try? String(contentsOf: directory.appendingPathComponent(name + ".sha256"), encoding: .utf8)
        else { return nil }
        return Binary(name: name, gzip: gz, sha256: String(sum.prefix { !$0.isWhitespace }))
    }
}

/// One run of a temporary agent on a remote host: detect, upload, start, stream the
/// rounds, heartbeat, stop, and clean up. The run ends when you stop it, when the
/// agent stops (lease, deadline), or when the connection breaks. It does not start
/// again by itself (the caller does that).
public actor RemoteRun {
    public enum State: Equatable, Sendable {
        case connecting
        case uploading
        case starting
        case live
        case stopping
        /// The run ended. The text tells why.
        case ended(String)
        /// The run did not start or broke. `permanent`: trying again does not help
        /// (host key, login, no agent binary).
        case failed(String, permanent: Bool)
    }

    public struct Options: Sendable {
        public var lease = 30
        /// Seconds. The agent stops at this time even when the app does not stop it.
        public var maxDuration = 24 * 3600
        public var heartbeat: Double = 10
        public var timeSyncEvery: Double = 600
        public var replyTimeout: Double = 20
        public init() {}
    }

    /// Clock offset of the agent (agent clock − app clock) and its uncertainty, seconds.
    public struct ClockOffset: Sendable, Equatable {
        public var offset: Double
        public var uncertainty: Double
    }

    public nonisolated let host: String
    public nonisolated let runID: String
    private var targets: [TargetConfig]
    private var settings: EngineSettings
    private let binaries: AgentBinaries
    private let runner: SSHRunner
    private let options: Options
    private let onEvent: @Sendable (UUID, SessionEvent) -> Void
    private let onState: @Sendable (State) -> Void
    private let onLog: @Sendable (String) -> Void
    private let onClock: @Sendable (ClockOffset) -> Void

    public private(set) var state: State = .connecting
    public private(set) var info: RemoteInfo?
    public private(set) var hello: AgentHelloReply?
    public private(set) var clock: ClockOffset?
    public private(set) var configErrors: [String: String] = [:]

    private enum Input: Sendable {
        case message(AgentMessage)
        case tick
        case stop
        case streamEnded(String?)
        case reconfigure([TargetConfig], EngineSettings)
    }

    private let inputs: AsyncStream<Input>
    private let inputContinuation: AsyncStream<Input>.Continuation
    private var agent: AgentProcess?
    /// Raw rounds (Windows agent): the round logic of each target.
    private var builders: [UUID: (builder: RoundBuilder, destination: IPAddr, lastIndex: Int)] = [:]

    public init(host: String, targets: [TargetConfig], settings: EngineSettings, binaries: AgentBinaries,
                runner: SSHRunner = SSHRunner(), options: Options = Options(),
                onEvent: @escaping @Sendable (UUID, SessionEvent) -> Void,
                onState: @escaping @Sendable (State) -> Void = { _ in },
                onLog: @escaping @Sendable (String) -> Void = { _ in },
                onClock: @escaping @Sendable (ClockOffset) -> Void = { _ in }) {
        self.host = host
        self.runID = "r" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        self.targets = targets
        self.settings = settings
        self.binaries = binaries
        self.runner = runner
        self.options = options
        self.onEvent = onEvent
        self.onState = onState
        self.onLog = onLog
        self.onClock = onClock
        (inputs, inputContinuation) = AsyncStream.makeStream(of: Input.self)
    }

    /// Asks the run to stop. `run()` then sends `stop`, waits for `bye` and cleans up.
    public nonisolated func stop() {
        inputContinuation.yield(.stop)
    }

    /// Changes the targets or settings of the run. A live agent gets the new configuration
    /// at once; before that, the agent gets it as its first configuration.
    public nonisolated func reconfigure(targets: [TargetConfig], settings: EngineSettings) {
        inputContinuation.yield(.reconfigure(targets, settings))
    }

    /// Runs until the end. Returns the last state (`.ended` or `.failed`).
    @discardableResult
    public func run() async -> State {
        var dir: String?
        do {
            set(.connecting)
            let info = try await runner.detect(host: host)
            self.info = info
            onLog("host: \(info.os) \(info.osVersion) \(info.cpu), ICMP \(info.icmpPermitted ? "permitted" : "not permitted")")
            if let w = info.windows {
                if let problem = w.problem { return finish(.failed(problem, permanent: true)) }
                return finish(await runWindows(info))
            }
            guard let base = info.baseDir else {
                return finish(.failed("The host has no directory that is writable and allows execution (/tmp, ~/.cache/hoptrace).",
                                      permanent: true))
            }
            guard let binary = binaries.binary(os: info.os, cpu: info.cpu) else {
                return finish(.failed("There is no agent for \(info.os) \(info.cpu).", permanent: true))
            }
            if let swept = try? await runner.sweep(host: host), !swept.removed.isEmpty {
                onLog("removed \(swept.removed.count) old agent directories")
            }

            set(.uploading)
            let d = try await runner.prepare(host: host, baseDir: base)
            dir = d
            try await runner.upload(host: host, dir: d, gzipData: binary.gzip)
            try await runner.finalize(host: host, dir: d, size: binary.gzip.count, sha256: binary.sha256, runID: runID,
                                      owner: "hoptrace", ttlSeconds: options.maxDuration + 300)

            set(.starting)
            let agent = try runner.start(host: host, dir: d, runID: runID, lease: options.lease, maxDuration: options.maxDuration)
            self.agent = agent
            startReaders(agent)
            let end = await converse(agent: agent, expectedSHA: binary.sha256)
            await shutdown(agent: agent)
            await cleanUp(dir: d)
            return finish(end)
        } catch let e as SSHError {
            if let dir { await cleanUp(dir: dir) }
            return finish(.failed(e.message, permanent: e.isPermanent))
        } catch {
            if let dir { await cleanUp(dir: dir) }
            return finish(.failed("\(error)", permanent: false))
        }
    }

    // MARK: Windows

    /// The compiled agent for Windows (`agent-windows`). It speaks the same protocol, but it
    /// sends raw rounds (`rawRound`); `converse` makes the records.
    private func runWindows(_ info: RemoteInfo) async -> State {
        guard let binary = binaries.binary(os: "windows", cpu: info.cpu) else {
            return .failed("There is no agent for Windows \(info.cpu).", permanent: true)
        }
        if let swept = try? await runner.sweepWindows(host: host), !swept.removed.isEmpty {
            onLog("removed \(swept.removed.count) old agent folders")
        }
        var runName: String?
        do {
            set(.uploading)
            let expiry = Int(Date().timeIntervalSince1970) + options.maxDuration + 300
            let name = try await runner.installWindows(host: host, runID: runID, expiry: expiry,
                                                       gzipData: binary.gzip, sha256: binary.sha256)
            runName = name
            set(.starting)
            let agent = try runner.startWindows(host: host, runName: name, runID: runID, lease: options.lease,
                                                maxDuration: options.maxDuration)
            self.agent = agent
            startReaders(agent)
            let end = await converse(agent: agent, expectedSHA: binary.sha256)
            await shutdown(agent: agent)
            await cleanUpWindows(runName: name)
            return end
        } catch let e as SSHError {
            if let runName { await cleanUpWindows(runName: runName) }
            return .failed(e.message, permanent: e.isPermanent)
        } catch {
            if let runName { await cleanUpWindows(runName: runName) }
            return .failed("\(error)", permanent: false)
        }
    }

    private func cleanUpWindows(runName: String) async {
        do {
            let r = try await runner.cleanupWindows(host: host, runName: runName, runID: runID)
            onLog("cleanup: process \(r.process.rawValue), folder \(r.directoryRemoved ? "removed" : "NOT removed")")
        } catch {
            onLog("cleanup failed (the next run removes old folders): \(error)")
        }
    }

    /// Makes the records of raw rounds (Windows agent): one builder for each target.
    /// A new builder when the round index goes back (the agent started the target again).
    private func handleRaw(_ raw: AgentRawRound, target: UUID) {
        var entry = builders[target]
        if entry == nil || raw.index <= entry!.lastIndex {
            entry = (RoundBuilder(confirmRounds: settings.routeConfirmRounds), raw.destination, -1)
        } else if entry!.destination != raw.destination {
            entry!.builder.addressChanged(confirmRounds: settings.routeConfirmRounds)
        }
        guard var e = entry else { return }
        e.builder.setConfirmRounds(settings.routeConfirmRounds)
        let (_, events) = e.builder.finish(index: raw.index, time: appTime(raw.time), destination: raw.destination,
                                           outcomes: raw.outcomes, settings: settings)
        e.destination = raw.destination
        e.lastIndex = raw.index
        builders[target] = e
        for event in events { onEvent(target, event) }
    }

    // MARK: Conversation

    private func startReaders(_ agent: AgentProcess) {
        let c = inputContinuation
        let log = onLog
        Task.detached {
            var reader = AgentWire.Reader(expectMagic: true)
            var noise = Data()
            do {
                for await chunk in agent.stdout {
                    if !reader.foundMagic { noise.append(chunk) }
                    for f in try reader.feed(chunk) {
                        if let m = try AgentMessage(frame: f) { c.yield(.message(m)) }
                    }
                }
                c.yield(.streamEnded(nil))
            } catch {
                c.yield(.streamEnded("bad data from the agent: \(error)"))
            }
            if !reader.foundMagic, !noise.isEmpty {
                log("output before the agent started: \(String(decoding: noise.prefix(500), as: UTF8.self))")
            }
        }
        Task.detached {
            for await line in agent.stderrLines { log("agent: \(line)") }
        }
        Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if case .terminated = c.yield(.tick) { return }
            }
        }
    }

    private enum Phase { case hello, sync, config, live, stopping }

    /// The protocol state machine. Returns the end state.
    private func converse(agent: AgentProcess, expectedSHA: String) async -> State {
        var phase = Phase.hello
        let clock = ContinuousClock()
        var phaseDeadline = clock.now + .seconds(options.replyTimeout)
        var lastPing = clock.now
        var lastSync = clock.now
        var samples: [(offset: Double, rtt: Double)] = []
        var probeSentAt: [UInt32: Double] = [:]
        var nextProbeID: UInt32 = 1
        var stopRequested = false
        var configVersion = 1

        func send(_ m: AgentMessage) {
            do { try agent.write(Data(AgentWire.encode(m.frame))) } catch { onLog("write to agent: \(error)") }
        }
        func sendProbe() {
            let now = Date().timeIntervalSince1970
            probeSentAt[nextProbeID] = now
            send(.timeProbe(AgentTimeProbe(id: nextProbeID, appTime: now)))
            nextProbeID &+= 1
        }
        func beginStop() {
            phase = .stopping
            set(.stopping)
            send(.stop)
            phaseDeadline = clock.now + .seconds(5)
        }

        send(.hello(AgentHello()))
        for await input in inputs {
            switch input {
            case .stop:
                if phase == .stopping { continue }
                stopRequested = true
                beginStop()

            case .tick:
                if clock.now > phaseDeadline {
                    if phase == .stopping { return .ended("The agent did not confirm the stop.") }
                    if phase != .live { return .failed("The agent did not reply in time.", permanent: false) }
                }
                if phase == .live {
                    if clock.now - lastPing >= .seconds(options.heartbeat) {
                        lastPing = clock.now
                        send(.ping(AgentPing()))
                    }
                    if clock.now - lastSync >= .seconds(options.timeSyncEvery) {
                        lastSync = clock.now
                        samples.removeAll()
                        sendProbe()
                    }
                }

            case let .reconfigure(newTargets, newSettings):
                targets = newTargets
                settings = newSettings
                // Before the config phase, the first configuration has the new values.
                if phase == .config || phase == .live {
                    configVersion += 1
                    send(.config(AgentConfig(configVersion: configVersion, targets: targets, settings: settings)))
                }

            case .streamEnded(let why):
                if phase == .stopping, stopRequested { return .ended("Stopped.") }
                return .failed(why ?? "The connection to the agent closed.", permanent: false)

            case .message(let m):
                switch m {
                case .helloReply(let h):
                    hello = h
                    onLog("agent \(h.agentVersion) protocol \(h.version) pid \(h.pid) on \(h.os) \(h.arch)")
                    if let sha = h.binarySHA256, sha != expectedSHA {
                        onLog("warning: the agent binary has SHA-256 \(sha), expected \(expectedSHA)")
                    }
                    phase = .sync
                    phaseDeadline = clock.now + .seconds(options.replyTimeout)
                    sendProbe()

                case .timeReply(let r):
                    guard let sent = probeSentAt.removeValue(forKey: r.id) else { continue }
                    let now = Date().timeIntervalSince1970
                    samples.append((r.agentTime - (sent + now) / 2, now - sent))
                    if samples.count < 5 {
                        sendProbe()
                        continue
                    }
                    let best = samples.sorted { $0.offset < $1.offset }[samples.count / 2]
                    self.clock = ClockOffset(offset: best.offset, uncertainty: best.rtt / 2)
                    onClock(ClockOffset(offset: best.offset, uncertainty: best.rtt / 2))
                    if abs(best.offset) > 2 { onLog("warning: the clock of the host is wrong by \(String(format: "%.1f", best.offset)) s") }
                    if best.rtt / 2 > 0.5 { onLog("warning: clock uncertainty is \(String(format: "%.2f", best.rtt / 2)) s") }
                    if phase == .sync {
                        phase = .config
                        phaseDeadline = clock.now + .seconds(options.replyTimeout)
                        send(.config(AgentConfig(configVersion: configVersion, targets: targets, settings: settings)))
                    }

                case .configApplied(let a):
                    configErrors = a.errors
                    for (id, msg) in a.errors {
                        onLog("target \(id): \(msg)")
                        if let uuid = UUID(uuidString: id) { onEvent(uuid, .resolveFailed(msg)) }
                    }
                    if phase == .config {
                        phase = .live
                        lastPing = clock.now
                        lastSync = clock.now
                        set(.live)
                    }

                case let .round(_, target, record):
                    var r = record
                    r.time = appTime(r.time)
                    onEvent(target, .round(r))

                case let .routeChange(_, target, change):
                    var c = change
                    c.time = appTime(c.time)
                    onEvent(target, .routeChange(c))

                case let .rawRound(_, target, raw):
                    handleRaw(raw, target: target)

                case .event(let e):
                    guard let t = e.target else {
                        onLog("agent: \(e.kind.rawValue) \(e.message ?? "")")
                        continue
                    }
                    switch e.kind {
                    case .resolved:
                        if let ip = e.message.flatMap(IPAddr.init) { onEvent(t, .resolved(ip)) }
                    case .resolveFailed: onEvent(t, .resolveFailed(e.message ?? ""))
                    case .sendError: onEvent(t, .sendError(e.message))
                    case .warning: onLog("target \(t): \(e.message ?? "")")
                    }

                case .gap(let g):
                    onLog("the agent dropped data (sequence \(g.first)–\(g.last)): the app read too slowly")

                case .bye(let b):
                    switch b.reason {
                    case .stop: return .ended("Stopped.")
                    case .lease: return .failed("The agent stopped: no heartbeat from the app.", permanent: false)
                    case .deadline: return .ended("The selected duration ended.")
                    case .stdinClosed: return .failed("The connection to the agent closed.", permanent: false)
                    case .error: return .failed("The agent stopped with an error: \(b.message ?? "")", permanent: false)
                    }

                case .hello, .config, .ping, .stop, .timeProbe:
                    continue
                }
            }
        }
        return .ended("Stopped.")
    }

    /// Converts an agent time to app time with the measured offset.
    private func appTime(_ t: Date) -> Date {
        guard let c = clock else { return t }
        return t.addingTimeInterval(-c.offset)
    }

    private func shutdown(agent: AgentProcess) async {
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

    private func cleanUp(dir: String) async {
        do {
            let r = try await runner.cleanup(host: host, dir: dir, runID: runID)
            onLog("cleanup: process \(r.process.rawValue), directory \(r.directoryRemoved ? "removed" : "NOT removed")")
        } catch {
            onLog("cleanup failed (the next run removes old directories): \(error)")
        }
    }

    private func set(_ s: State) {
        state = s
        onState(s)
    }

    private func finish(_ s: State) -> State {
        inputContinuation.finish()
        set(s)
        return s
    }
}
#endif
