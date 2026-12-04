#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif

/// Finds the address of a host name. The default is the DNS of this device; a remote
/// run resolves on the remote host.
public typealias HostResolver = @Sendable (_ host: String, _ family: TargetConfig.AddressFamily,
                                           _ current: IPAddr?) async throws -> IPAddr

/// Traces one target continuously: one round (one probe per TTL) every interval.
public actor TraceSession {
    public nonisolated let config: TargetConfig
    private let prober: Prober
    private let budget: ResponderBudget
    private var settings: EngineSettings
    private let emit: @Sendable (SessionEvent) -> Void
    private let resolver: HostResolver

    public private(set) var address: IPAddr?
    private var roundIndex = 0
    private var sequence = UInt16.random(in: 0...UInt16.max)
    /// Path length state, expected path and the change from outcomes to records.
    private var builder: RoundBuilder

    private var loop: Task<Void, Never>?
    /// Rounds in progress (non-serial mode), by round index.
    private var roundTasks: [Int: Task<Void, Never>] = [:]
    /// True after stop(). No event is emitted then.
    private var stopped = false
    /// Counts stop() calls. A round that started before a stop() must not report.
    private var generation = 0

    public init(config: TargetConfig, prober: Prober, budget: ResponderBudget, settings: EngineSettings,
                address: IPAddr? = nil,
                resolver: @escaping HostResolver = { try await Resolver.resolve($0, family: $1, current: $2) },
                emit: @escaping @Sendable (SessionEvent) -> Void) {
        self.config = config
        self.resolver = resolver
        self.prober = prober
        self.budget = budget
        self.settings = settings
        self.address = address
        self.emit = emit
        self.builder = RoundBuilder(confirmRounds: settings.routeConfirmRounds)
    }

    public func start() {
        guard loop == nil else { return }
        stopped = false
        loop = Task { await self.run() }
    }

    /// Stops the session. After this call returns, the session emits no more events.
    public func stop() {
        stopped = true
        generation += 1
        loop?.cancel()
        loop = nil
        for task in roundTasks.values { task.cancel() }
        roundTasks.removeAll()
    }

    private func send(_ event: SessionEvent) {
        if !stopped { emit(event) }
    }

    private func roundEnded(_ index: Int, generation g: Int) {
        if g == generation { roundTasks[index] = nil }
    }

    public func update(settings: EngineSettings) {
        self.settings = settings
        builder.setConfirmRounds(settings.routeConfirmRounds)
    }

    // MARK: Loop

    private func run() async {
        let clock = ContinuousClock()
        var lastResolve = clock.now
        while !Task.isCancelled, address == nil {
            await resolve()
            if address == nil { try? await Task.sleep(for: .seconds(5)) }
            lastResolve = clock.now
        }
        let serialRounds = prober.sendsOneAtATime(config.proto)
        var next = clock.now
        while !Task.isCancelled {
            let idx = roundIndex
            roundIndex += 1
            if serialRounds {
                _ = await runRound(index: idx, at: Date())
            } else {
                let g = generation
                roundTasks[idx] = Task {
                    _ = await self.runRound(index: idx, at: Date())
                    await self.roundEnded(idx, generation: g)
                }
            }
            next = next.advanced(by: .milliseconds(Int(max(0.2, config.interval) * 1000)))
            if next < clock.now { next = clock.now }
            try? await Task.sleep(until: next, clock: clock)
            if clock.now - lastResolve > .seconds(300), IPAddr(config.host) == nil {
                lastResolve = clock.now
                await resolve()
            }
        }
    }

    private func resolve() async {
        do {
            let ip = try await resolver(config.host, config.family, address)
            if ip != address {
                if address != nil {
                    // New address: the path is unknown again.
                    builder.addressChanged(confirmRounds: settings.routeConfirmRounds)
                }
                address = ip
                send(.resolved(ip))
            }
        } catch {
            if address == nil { send(.resolveFailed("\(error)")) }
        }
    }

    /// TTLs to probe in the next round.
    func probeLimit() -> Int {
        builder.probeLimit(proto: config.proto, settings: settings)
    }

    // MARK: Round

    /// Runs one round and emits it. Public so tests can drive rounds directly.
    @discardableResult
    public func runRound(index: Int, at time: Date) async -> RoundRecord? {
        guard !stopped, let dest = address else { return nil }
        let startGeneration = generation
        let limit = probeLimit()
        builder.roundStarted(at: time)
        let seqBase = sequence
        sequence &+= UInt16(limit)
        let pacing = settings.pacingMs
        let timeout = Duration.milliseconds(Int(settings.timeout * 1000))
        let flow = config.flow
        let proto = config.proto
        let payload = config.payloadLength
        let knownDest = builder.knownDestinationTTL
        let expected = (1...limit).map { builder.expectedResponder(atTTL: $0) }
        let budget = self.budget
        let prober = self.prober

        var outcomes = [ProbeOutcome](repeating: .timeout, count: limit)
        await withTaskGroup(of: (Int, ProbeOutcome).self) { group in
            for ttl in 1...limit {
                let delay = limit > 1 ? pacing * Double(ttl - 1) / Double(limit - 1) : 0
                let isIntermediate = knownDest.map { ttl < $0 } ?? false
                let budgetFor: IPAddr? = isIntermediate ? expected[ttl - 1].flatMap { $0 == dest ? nil : $0 } : nil
                // A UDP probe to the destination causes an ICMP Port Unreachable, which uses
                // the ICMP rate limit of the destination. An ICMP Echo Reply does not.
                let chargeDestination = proto == .udp && knownDest == ttl
                let req = ProbeRequest(destination: dest, ttl: ttl, round: index, sequence: seqBase &+ UInt16(ttl - 1),
                                       flow: flow, timeout: timeout, payloadLength: payload)
                group.addTask {
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(Int(delay))) }
                    if let r = budgetFor, !budget.take(r) { return (ttl, .notProbed) }
                    if chargeDestination { budget.charge(dest) }
                    return (ttl, await prober.probe(req))
                }
            }
            for await (ttl, outcome) in group { outcomes[ttl - 1] = outcome }
        }
        // A stop() during the round: do not report and do not change the state.
        if stopped || startGeneration != generation { return nil }
        return finish(index: index, time: time, destination: dest, outcomes: outcomes)
    }

    private func finish(index: Int, time: Date, destination dest: IPAddr, outcomes: [ProbeOutcome]) -> RoundRecord {
        let (record, events) = builder.finish(index: index, time: time, destination: dest, outcomes: outcomes, settings: settings)
        for e in events { send(e) }
        return record
    }
}
