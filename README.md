# HopTrace

HopTrace is a native macOS app that monitors the network path to one or more hosts.
It works like PingPlotter: it sends a traceroute probe round to each target at a fixed
interval and shows latency and packet loss for **each hop** on the path.

It uses the measurement ideas of [ping-monitor](https://github.com/hniska/ping-monitor)
(HomeTrace), but it is a desktop app. It keeps data in memory only. When you quit the app,
the measurements are lost. The app keeps only your target list and settings.

## Features

- Continuous traceroute to many targets at the same time (interval 0.2 s to 60 s).
- Hop table: Avg, Min, Max, current, p95, jitter, loss %, sent, and a latency graph for each hop.
- Reverse DNS names for each hop.
- Timeline for the destination and for a selected hop: min–max band, average line, loss bars.
- **Focus period**: drag on a timeline to select a time window. The hop table then shows
  the statistics for that window only. Double-click or press Esc to clear the focus.
- **Freeze view**: stop the live scroll while probing continues.
- Route-change detection. The table splits the statistics per route, so one hop never mixes
  two routers. The "Route changes" button shows the old and new path side by side.
- Problem attribution. Loss at a hop is important only when it continues to all later hops.
  If it does not continue, HopTrace shows a hint: the router probably limits its ICMP answers.
- Estimated MOS (E-model, G.711) for the destination.
- Status for each target (OK / Warning / Down) in the sidebar and in the menu bar.
- "Copy as Text" puts an mtr-style table on the clipboard (for example for your ISP).
- Probe protocol for each target: **ICMP** (default) or **UDP**.
- IPv4 and IPv6.

## Requirements

- macOS 15 or later.
- Xcode 16 or later (tested with Xcode 26).
- [mise](https://mise.jdx.dev) (installs XcodeGen).

## Build and run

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

## Command-line tool

The package also has a small CLI. Use it to check the engine without the app:

```sh
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli 1.1.1.1 20 icmp 1
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli google.com 20 udp 1
```

Arguments: host, number of rounds, protocol, interval in seconds.

## Local network permission

macOS 15 and later block apps from sending to devices on the local network until you
allow it. The first time HopTrace probes your router, macOS shows the question
"Allow HopTrace to find devices on local networks?". Click **Allow**.

If you clicked "Don't Allow", the Gateway target shows "No route to host", and hop 1 of
all targets shows `*`. To fix this, open System Settings › Privacy & Security ›
Local Network and turn on HopTrace.

The app has an ad-hoc signature. When you build it again, macOS can ask again.

## How it works

### No root access

macOS lets a normal app open an ICMP socket of the type `SOCK_DGRAM`. With this socket the
app can set the TTL of each probe and receive the ICMP "Time Exceeded" and "Destination
Unreachable" answers. Thus HopTrace does not need root access or a helper tool.

- **ICMP probes** are echo requests. All probes of one target use the same identifier and
  the same checksum (Paris-traceroute method), so load balancers keep them on one path.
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
so these hops can show false loss. HopTrace gives each router a budget (default 1 probe/s,
burst 6). When the budget is used up, the probe is not sent. The hop shows fewer "Sent"
probes, but no loss. The destination probe is always sent. You can change or turn off the
budget in Settings.

### Statistics

- Loss % uses only probes that were sent. Missing rounds (for example when the Mac sleeps)
  are "no data", not loss.
- Jitter is the mean absolute difference between RTTs of consecutive rounds.
- The loss hint uses the 95 % Wilson interval, so hops with few samples do not give
  false alarms. Values from fewer than 30 probes have a warning icon.

## Project structure

| Path | Content |
|---|---|
| `Packages/HopTraceCore` | Engine: sockets, packets, trace sessions, route tracking, statistics. Unit tests. |
| `Packages/HopTraceCore/Sources/hoptrace-cli` | Command-line tool |
| `App/Sources` | SwiftUI app |
| `project.yml` | XcodeGen project definition |
| `scripts/make-icon.swift` | Draws the app icon |

## Limits

- No long-term storage. Data older than the retention time (default 12 h, maximum 48 h) is
  deleted from memory.
- No alerts or notifications yet.
- No TCP probes.
