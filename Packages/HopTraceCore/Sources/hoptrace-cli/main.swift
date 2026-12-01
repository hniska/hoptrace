import Foundation
import HopTraceCore

// Usage: hoptrace-cli <host> [rounds] [icmp|udp] [interval]
//        hoptrace-cli remote <ssh-host> <target> [seconds] [icmp|udp] [interval]  (see Remote.swift)
// Prints an mtr-style hop table after the rounds. Useful to check the engine without the app.
let args = CommandLine.arguments
#if os(macOS)
if args.count >= 2, args[1] == "remote" { await runRemote(Array(args.dropFirst(2))) }
#endif
guard args.count >= 2 else {
    print("usage: hoptrace-cli <host> [rounds=10] [icmp|udp] [interval=1.0]")
    exit(2)
}
let host = args[1]
let rounds = args.count > 2 ? Int(args[2]) ?? 10 : 10
let proto = args.count > 3 ? ProbeProtocol(rawValue: args[3]) ?? .icmp : .icmp
let interval = args.count > 4 ? Double(args[4]) ?? 1.0 : 1.0

final class Box: @unchecked Sendable {
    let lock = NSLock()
    var history = RoundHistory()
    func add(_ r: RoundRecord) { lock.withLock { history.append(r) } }
}
let box = Box()
let dispatcher = ProbeDispatcher()
let config = TargetConfig(host: host, interval: interval, proto: proto)
let session = TraceSession(config: config, prober: dispatcher, budget: ResponderBudget(rate: 0), settings: EngineSettings()) { e in
    switch e {
    case .resolved(let ip): print("\(host) → \(ip) (\(proto.rawValue))")
    case .resolveFailed(let m): print("resolve failed: \(m)")
    case .round(let r): box.add(r)
    case .sendError(let m): print(m.map { "send error: \($0)" } ?? "sending works again")
    case .routeChange(let c): print("route change → \(c.newRouteID)")
    }
}
await session.start()
while box.lock.withLock({ box.history.rounds.count }) < rounds {
    try? await Task.sleep(for: .milliseconds(200))
}
await session.stop()
let w = Stats.compute(box.lock.withLock { box.history.rounds })
print(Report.text(title: "\(host) (\(proto.rawValue))", stats: w, name: Resolver.reverseName))
dispatcher.stop()
