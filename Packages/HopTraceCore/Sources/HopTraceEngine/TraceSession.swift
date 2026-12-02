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
    private var tracker: RouteTracker

    // Path length state (see probeLimit()).
    private(set) var knownDestinationTTL: Int?
    private var lastAnsweredTTL = 0
    private(set) var discovery = true
    private var lastDiscovery = Date.distantPast
    private var roundsWithoutDestination = 0

    private var loop: Task<Void, Never>?
    /// Rounds in progress (non-serial mode), by round index.
    private var roundTasks: [Int: Task<Void, Never>] = [:]
    /// True after stop(). No event is emitted then.
    private var stopped = false
    /// Counts stop() calls. A round that started before a stop() must not report.
    private var generation = 0
    private var lastSendError: String?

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
        self.tracker = RouteTracker(confirmRounds: settings.routeConfirmRounds)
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
        tracker.confirmRounds = settings.routeConfirmRounds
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
                    tracker = RouteTracker(confirmRounds: settings.routeConfirmRounds)
                    knownDestinationTTL = nil
                    discovery = true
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
        let cap = config.proto == .udp ? min(settings.maxHops, Packets.udpMaxTTL) : settings.maxHops
        if discovery { return cap }
        if let d = knownDestinationTTL { return min(cap, d) }
        return min(cap, max(lastAnsweredTTL + 3, 4))
    }

    // MARK: Round

    /// Runs one round and emits it. Public so tests can drive rounds directly.
    @discardableResult
    public func runRound(index: Int, at time: Date) async -> RoundRecord? {
        guard !stopped, let dest = address else { return nil }
        let startGeneration = generation
        let limit = probeLimit()
        if discovery { lastDiscovery = time }
        let seqBase = sequence
        sequence &+= UInt16(limit)
        let pacing = settings.pacingMs
        let timeout = Duration.milliseconds(Int(settings.timeout * 1000))
        let flow = config.flow
        let payload = config.payloadLength
        let knownDest = knownDestinationTTL
        let expected = (1...limit).map { tracker.responder(atTTL: $0) }
        let budget = self.budget
        let prober = self.prober

        var outcomes = [ProbeOutcome](repeating: .timeout, count: limit)
        await withTaskGroup(of: (Int, ProbeOutcome).self) { group in
            for ttl in 1...limit {
                let delay = limit > 1 ? pacing * Double(ttl - 1) / Double(limit - 1) : 0
                let isIntermediate = knownDest.map { ttl < $0 } ?? false
                let budgetFor: IPAddr? = isIntermediate ? expected[ttl - 1].flatMap { $0 == dest ? nil : $0 } : nil
                let req = ProbeRequest(destination: dest, ttl: ttl, round: index, sequence: seqBase &+ UInt16(ttl - 1),
                                       flow: flow, timeout: timeout, payloadLength: payload)
                group.addTask {
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(Int(delay))) }
                    if let r = budgetFor, !budget.take(r) { return (ttl, .notProbed) }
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
        var results: [HopResult] = []
        results.reserveCapacity(outcomes.count)
        var destTTL: Int?
        for (i, o) in outcomes.enumerated() {
            switch o {
            case let .reply(from, rtt, kind):
                var unreachable = false
                var isDest = false
                switch kind {
                case .echoReply: isDest = true
                case .unreachable: unreachable = true; isDest = from == dest
                case .timeExceeded: break
                }
                results.append(HopResult(status: .answered, responder: from, rtt: Float(rtt), unreachable: unreachable))
                if isDest && destTTL == nil { destTTL = i + 1 }
            case .timeout: results.append(.lost)
            case .notProbed: results.append(.notProbed)
            case .failed: results.append(HopResult(status: .failed))
            }
        }

        // Report send errors once, and report when they stop.
        let failure = outcomes.lazy.compactMap { o -> String? in if case .failed(let m) = o { return m } else { return nil } }.first
        let anyReply = outcomes.contains { if case .reply = $0 { return true } else { return false } }
        if failure != lastSendError, failure != nil || anyReply {
            lastSendError = failure
            send(.sendError(failure))
        }

        let hops = destTTL.map { Array(results.prefix($0)) } ?? results
        // No reply from the destination: it is lost, unless the probe that had to reach it
        // (the highest TTL) was never sent. Then nothing was measured.
        let lastNotSent = outcomes.last.map { if case .failed = $0 { true } else { false } } ?? false
        let destination = destTTL.map { results[$0 - 1] } ?? (lastNotSent ? HopResult(status: .failed) : .lost)

        // Path length state.
        if let answered = hops.lastIndex(where: { $0.status == .answered }) { lastAnsweredTTL = answered + 1 }
        if let d = destTTL {
            knownDestinationTTL = d
            discovery = false
            roundsWithoutDestination = 0
        } else {
            roundsWithoutDestination += 1
            if let k = knownDestinationTTL, k <= results.count, results[k - 1].status == .answered,
               results[k - 1].responder != dest, !results[k - 1].unreachable {
                // Time Exceeded at the old destination TTL: the path became longer.
                discovery = true
            } else if discovery {
                discovery = false
            }
            if roundsWithoutDestination >= settings.silentAfterRounds { knownDestinationTTL = nil }
            if knownDestinationTTL == nil, time.timeIntervalSince(lastDiscovery) >= settings.rediscoverySeconds {
                discovery = true
            }
        }

        let change = tracker.observe(RouteTracker.Route(hops: hops.map(\.responder), reachedDestination: destTTL != nil), at: time)
        let record = RoundRecord(index: index, time: time, hops: hops, destination: destination,
                                 destinationTTL: destTTL, routeID: tracker.currentID, target: dest)
        if let change { send(.routeChange(change)) }
        send(.round(record))
        return record
    }
}
