# HopTrace architecture and development

This document tells how the probe engine works and how to build and test HopTrace.
For the functions of the app, see the [user guide](user-guide.md).

- [How it works](#how-it-works)
- [Project structure](#project-structure)
- [Build and test](#build-and-test)
- [Command-line tool](#command-line-tool)

## How it works

### No root access

macOS lets a normal app open an ICMP socket of the type `SOCK_DGRAM`. With this socket the
app can set the TTL of each probe and receive the [ICMP](https://en.wikipedia.org/wiki/Internet_Control_Message_Protocol) "Time Exceeded" and "Destination
Unreachable" answers. Thus HopTrace does not need root access or a helper tool.

- **ICMP probes** are echo requests. All probes of one target use the same identifier and
  the same checksum ([Paris-traceroute](https://paris-traceroute.net/) method), so load balancers keep them on one path.
- **UDP probes** go to a closed port (default 33434). Each target has one UDP socket with a
  fixed source port. The UDP length identifies the TTL and the round. (The UDP checksum is
  not used, because NAT routers can change it in the quoted packet.) The destination
  answers with "port unreachable". Use UDP when a host or path blocks ICMP.

### Probe rounds

- Each round sends one probe for each TTL. The probes of one round are spread over 60 ms,
  because routers drop bursts of probes.
- The first round probes TTL 1 to 30. Then each round probes only up to the destination.
  If the path gets longer, or if the destination stops answering, HopTrace searches again.
- A probe without an answer within the timeout (default 3 s) is lost.

### Shared-hop budget

Many routers send only about one ICMP error per second. All targets share the first hops,
so these hops can show false loss. HopTrace gives each router a budget, a [token bucket](https://en.wikipedia.org/wiki/Token_bucket) (default 1 probe/s,
burst 6). When the budget is used up, the probe is not sent. The hop shows fewer "Sent"
probes, but no loss. The destination probe is always sent. You can change or turn off the
budget in Settings.

A UDP probe to the destination also causes an ICMP error (Port Unreachable). Thus a UDP
destination probe also uses a token of the destination, also when the budget is used up.
Example: a UDP target for the gateway, every 1 s, uses all of the budget of the gateway.
The other targets do not probe the gateway as their hop 1 ("not probed"), and the
gateway target shows no false loss. An ICMP Echo Reply is not an ICMP error, so ICMP
destination probes do not use the budget.

### Data storage

- The app writes each round to `~/Library/Application Support/HopTrace/history.sqlite`
  (one transaction every 2 seconds). It deletes data older than the storage time
  (Settings › Data, default 30 days) every hour.
- The newest data (default 12 hours) is also in memory, for fast graphs. At start, the app
  loads this data from the database. Then the route numbers continue.
- A round is one row: target, time, route, and a compact binary record of all hops
  (`RoundCodec`). About 100–200 bytes for each round.
- To turn off the database, clear "Save measurements in a database" in Settings.

### Statistics

- Loss % uses only probes that were sent. Missing rounds (for example when the Mac sleeps)
  are "no data", not loss.
- Jitter is the mean absolute difference between RTTs of consecutive rounds.
- The loss hint uses the 95 % [Wilson interval](https://en.wikipedia.org/wiki/Binomial_proportion_confidence_interval#Wilson_score_interval), so hops with few samples do not give
  false alarms. Values from fewer than 30 probes have a warning icon.

## Project structure

| Path | Content |
|---|---|
| `Packages/HopTraceCore` | Engine: sockets, packets, trace sessions, route tracking, statistics, SQLite store. Unit tests. |
| `Packages/HopTraceCore/Sources/HopTraceEngine` | Probe engine that the app and the remote agent share |
| `Packages/HopTraceCore/Sources/hoptrace-agent` | Agent for Linux remote hosts |
| `Packages/HopTraceCore/Sources/hoptrace-cli` | Command-line tool |
| `agent-windows` | Agent for Windows remote hosts (Go) |
| `App/Sources` | SwiftUI app |
| `project.yml` | XcodeGen project definition |
| `scripts` | Build scripts for the agents |
| `scripts/make-icon.swift` | Draws the app icon |

## Build and test

Requirements:

- macOS 15 or later.
- Xcode 16 or later (tested with Xcode 26).
- [mise](https://mise.jdx.dev) (installs XcodeGen).

```sh
mise trust
mise run test      # unit tests of the core package
mise run run       # generate the project, build Release, open the app
mise run install   # copy the app to /Applications
```

The Xcode project is generated from `project.yml`. Do not commit `HopTrace.xcodeproj`.
To work in Xcode, run `mise run gen` and open `HopTrace.xcodeproj`.

Internet tests are off by default. To run them:

```sh
HOPTRACE_NETWORK_TESTS=1 mise run test
```

Run `mise tasks` to see all tasks (for example the agent builds and the Linux tests).

## Command-line tool

The package also has a small CLI. Use it to check the engine without the app:

```sh
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli 1.1.1.1 20 icmp 1
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli google.com 20 udp 1
```

Arguments: host, number of rounds, protocol, interval in seconds.
