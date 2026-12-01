#if os(macOS)
import Foundation
import HopTraceCore

/// `hoptrace-cli remote <ssh-host> <target> [seconds=30] [icmp|udp] [interval=1.0]`
/// Starts a temporary agent on the SSH host, traces the target from there, and prints
/// the hop table. Ctrl-C stops the run. Agent binaries: `$HOPTRACE_AGENT_DIR`, else
/// `build/agents` (see `mise run agents`).
func runRemote(_ args: [String]) async -> Never {
    guard args.count >= 2 else {
        print("usage: hoptrace-cli remote <ssh-host> <target> [seconds=30] [icmp|udp] [interval=1.0]")
        exit(2)
    }
    let sshHost = args[0], target = args[1]
    let seconds = args.count > 2 ? Double(args[2]) ?? 30 : 30
    let proto = args.count > 3 ? ProbeProtocol(rawValue: args[3]) ?? .udp : .udp
    let interval = args.count > 4 ? Double(args[4]) ?? 1.0 : 1.0
    let agentDir = ProcessInfo.processInfo.environment["HOPTRACE_AGENT_DIR"] ?? "build/agents"

    let start = Date()
    let say: @Sendable (String) -> Void = { s in
        print(String(format: "[%6.1f] ", Date().timeIntervalSince(start)) + s)
        fflush(stdout)
    }
    final class Rounds: @unchecked Sendable {
        let lock = NSLock()
        var list: [RoundRecord] = []
    }
    let rounds = Rounds()
    let config = TargetConfig(host: target, interval: interval, proto: proto)
    let run = RemoteRun(host: sshHost, targets: [config], settings: EngineSettings(),
                        binaries: AgentBinaries(directory: URL(fileURLWithPath: agentDir)),
                        onEvent: { _, e in
                            switch e {
                            case .round(let r): rounds.lock.withLock { rounds.list.append(r) }
                            case .resolved(let ip): say("\(target) → \(ip)")
                            case .resolveFailed(let m): say("resolve failed: \(m)")
                            case .sendError(let m): say(m.map { "send error: \($0)" } ?? "sending works again")
                            case .routeChange(let c): say("route change → \(c.newRouteID)")
                            }
                        },
                        onState: { say("state: \($0)") },
                        onLog: { say($0) })
    say("run id \(run.runID)")

    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler { say("stop requested"); run.stop() }
    sigint.resume()
    let timer = Task {
        try? await Task.sleep(for: .seconds(seconds))
        run.stop()
    }

    let end = await run.run()
    timer.cancel()
    let list = rounds.lock.withLock { rounds.list }
    if !list.isEmpty {
        print(Report.text(title: "\(target) from \(sshHost) (\(proto.rawValue))", stats: Stats.compute(list), name: Resolver.reverseName))
    }
    if let c = await run.clock { say(String(format: "clock offset %.3f s ± %.3f s", c.offset, c.uncertainty)) }
    if case .failed = end { exit(1) }
    exit(0)
}
#endif
