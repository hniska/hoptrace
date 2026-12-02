# HopTrace

HopTrace is a native macOS app that monitors the network path to one or more hosts.
It works like PingPlotter: it sends a traceroute probe round to each target at a fixed
interval and shows latency and packet loss for **each hop** on the path.

It uses the measurement ideas of ping-monitor
(HomeTrace), but it is a desktop app. It saves all measurements in a SQLite database
(default: 30 days), so you can go back in time, also after a restart.

## Screenshots

Private addresses in the screenshots are blurred.

![Compare view: the path to Cloudflare DNS from this Mac and from three remote hosts](docs/screenshots/compare.png)

*Compare view (6 hours): the hop table of Cloudflare DNS from this Mac, and below it one
timeline for each source of the same target: this Mac, two Linux hosts and one Windows host.*

![Single view: hop table and timelines of one target](docs/screenshots/single.png)

*Single view: the hop table, the destination timeline and the timeline of hop 1. The hints
below the table show that the loss at hops 10 and 11 is ICMP rate limiting.*

![Summary view: all targets and sources in one table](docs/screenshots/summary.png)

*Summary view: all targets of all sources in one table, with one timeline for each.*

<img src="docs/screenshots/remote.png" width="400" alt="Trace from Remote Host sheet after Check Host">

*Trace from Remote Host: "Check Host" shows the OS and CPU of the host, and if ICMP is
permitted. Here ICMP is not permitted, so HopTrace selects UDP.*

## Features

- Continuous traceroute to many targets at the same time (interval 0.2 s to 60 s).
- Hop table: Avg, Min, Max, current, p95, jitter, loss %, sent, and a latency graph for each hop.
- Reverse DNS names for each hop.
- **Summary view**: select "Summary" at the top of the sidebar to see all targets in one table.
  Columns: name, host and IP, protocol, current RTT, avg, min, max, jitter, loss %, MOS, hops,
  route changes, last route change, and a small graph. Click a column title to sort.
  Pick a time range in the toolbar. The range cannot be longer than the memory retention
  (see Settings). The Summary view uses data in memory only.
  Double-click a row to open that target. The context menu has Pause/Resume and Clear Data.
  Below the table, one latency timeline for each target shares the same time axis.
- Timeline graphs: one for the destination, and one for each hop that you add.
  Double-click a hop in the table (or use its context menu) to add or remove its graph.
  The graph follows the router by its address, also when the route changes.
  Each graph shows the average line, the min–max band, latency color zones, and red loss bars
  (loss scale on the right).
- **Focus period**: click on a timeline to show the hop table for that time, or drag to
  select a time window. Press Esc or click "Clear Focus" to show the full range again.
- **Go back in time**: use the arrows above the timelines, or click the time range and
  select a date. "Go Live" shows the newest data again. Windows older than the data in
  memory come from the database.
- **Timeline comments**: right-click a timeline graph and choose "Add Comment Here...".
  The comment shows as a purple marker on all graphs of the target. Point at the marker to
  read the text. Click the marker to edit or delete the comment. The "Comments" button shows
  the list of comments. Click a comment to go to its time. Comments are in
  `~/Library/Application Support/HopTrace/comments.json`, not in the database. They stay
  when you clear the data. HopTrace deletes them when you remove the target.
- Route-change detection. The table splits the statistics per route, so one hop never mixes
  two routers. The "Route changes" button shows the old and new path side by side.
- Problem attribution. Loss at a hop is important only when it continues to all later hops.
  If it does not continue, HopTrace shows a hint: the router probably limits its ICMP answers.
- Estimated MOS (E-model, G.711) for the destination.
- Status for each target (OK / Warning / Down) in the sidebar and in the menu bar.
- "Copy as Text" puts an mtr-style table on the clipboard (for example for your ISP).
- Export menu (toolbar button and File › Export): "Export Hop Table as CSV…", "Export Samples as CSV…"
  (one row for each hop in each round, for the shown time range, also from the database),
  "Export Image…" (PNG of the hop table and the timelines, 2x), "Copy Image" and "Copy as Text".
  The file name is `target_yyyy-MM-dd_HHmm.csv`. CSV files follow RFC 4180. Times are UTC (ISO 8601).
- Probe protocol: **ICMP** (default) or **UDP**. Set the default for new targets in
  Settings › Probing ("Use for All Targets" changes all targets). Change one target with the
  ICMP/UDP control in the toolbar, or in the target menu in the sidebar. The data stays
  when you change the protocol.
- SQLite database with all rounds and route changes.
- **Alerts**: rules for average latency, packet loss, MOS, route change, and destination down.
  An alert triggers once when the condition starts. It clears when the condition ends.
  The app sends a macOS notification (with an optional sound) and writes the event to the
  alert log (menu File > Show Alerts, or Shift-Command-A). A bell shows in the sidebar for
  a target with an active alert. Edit the rules in Settings > Alerts. A target can opt out
  in its Edit dialog. Use "Send Test Notification" to check that notifications work.
- IPv4 and IPv6.
- **Remote hosts**: run the targets from a Linux or Windows host over SSH. Click the
  server-rack button in the toolbar (or File › Trace from Remote Host…). Type `user@host` or
  an SSH alias, click "Check Host", select the duration, the protocol and the targets, and
  click "Start". The host shows as a group in the sidebar. HopTrace uploads a small agent
  program to the host for each run and removes it after the run. The SSH login must work
  with a key and without a password prompt. A Windows host needs the OpenSSH server and
  PowerShell in FullLanguage mode. UDP on Windows needs a firewall that lets ICMP error
  messages in.
- **Compare view**: select "Compare" in the toolbar to show one timeline for each source
  (this Mac and the remote hosts) of the same target, on the same time axis.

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
- The loss hint uses the 95 % Wilson interval, so hops with few samples do not give
  false alarms. Values from fewer than 30 probes have a warning icon.

## Project structure

| Path | Content |
|---|---|
| `Packages/HopTraceCore` | Engine: sockets, packets, trace sessions, route tracking, statistics, SQLite store. Unit tests. |
| `Packages/HopTraceCore/Sources/hoptrace-cli` | Command-line tool |
| `App/Sources` | SwiftUI app |
| `project.yml` | XcodeGen project definition |
| `scripts/make-icon.swift` | Draws the app icon |

## Limits

- The longest time range of one view is 48 hours. Use the arrows to see older data.
- No alerts or notifications yet.
- No TCP probes.

## License

MIT. See [LICENSE](LICENSE).
