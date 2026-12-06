<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" alt="HopTrace icon">
</p>

<h1 align="center">HopTrace</h1>

<p align="center">
  <strong>Monitor the network path to your hosts, hop by hop, on macOS.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-15%2B-007AFF?style=flat-square&logo=apple" alt="macOS 15+">
  <img src="https://img.shields.io/badge/probes-ICMP%20%2F%20UDP-blue?style=flat-square" alt="ICMP / UDP">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="#screenshots">Screenshots</a> ·
  <a href="#documentation">Documentation</a>
</p>

![Compare view: the path to Cloudflare DNS from this Mac and from three remote hosts](docs/screenshots/compare.png)

*Compare view (6 hours): the hop table of Cloudflare DNS from this Mac, and below it one
timeline for each source of the same target: this Mac, two Linux hosts and one Windows host. Addresses of the home network are blurred
in all screenshots.*

## Overview

HopTrace is a native macOS app that monitors the network path to one or more hosts.
It works like [mtr](https://en.wikipedia.org/wiki/MTR_%28software%29) and [PingPlotter](https://www.pingplotter.com/): it sends a [traceroute](https://en.wikipedia.org/wiki/Traceroute) probe round to each target at a fixed
interval and shows latency and packet loss for **each hop** on the path.

It saves all measurements in a SQLite database (default: 30 days), so you can go back in
time, also after a restart.

## Features

- Continuous traceroute to many targets at the same time (interval 0.2 s to 60 s).
- Hop table: Avg, Min, Max, current, p95, jitter, loss % and reverse DNS for each hop.
- Timelines for the destination and for each hop. Click or drag to see a time period.
- History in a SQLite database. Go back in time, also after a restart.
- Route-change detection. Hints for ICMP rate limiting, so you do not see false loss.
- Status for each target, estimated MOS, and alerts with macOS notifications.
- Remote hosts: run the targets from a Linux or Windows host over SSH.
- Summary view (all targets) and Compare view (one target from all sources).
- Export as CSV or PNG, and copy as an mtr-style text table.
- ICMP or UDP probes, IPv4 and IPv6. No root access and no helper tool.

The [user guide](docs/user-guide.md) tells how to use each function.

## Getting started

HopTrace is source code only. There are no prebuilt releases. Build the app on your Mac.

Requirements: macOS 15 or later, Xcode 16 or later, and [mise](https://mise.jdx.dev).

```sh
git clone https://github.com/hniska/hoptrace.git
cd hoptrace
mise trust
mise run install   # build the app and copy it to /Applications
```

The first time HopTrace probes your router, macOS asks for the Local Network permission.
Click **Allow**. If you clicked "Don't Allow", see
[Local network permission](docs/user-guide.md#local-network-permission).

For tests and the Xcode project, see [Build and test](docs/architecture.md#build-and-test).

## Updates

HopTrace can update itself with [Sparkle](https://sparkle-project.org), but only when the
person who builds the app sets the update settings.

- The source code has no update host and no key. A build from this repository with no settings
  has no update function: no "Check for Updates…" menu item, and no update request.
- The author makes signed and notarized releases for the author's own Macs only. These releases
  and their update feed are not public. There are no prebuilt releases for other persons.
- To get a new version of your own build, pull the source code and run `mise run install` again.
- To give your own builds an update function, make your own Sparkle key and your own feed. Your
  builds then get your updates only. See [Updates](docs/architecture.md#updates).

## Screenshots

![Single view: hop table and timelines of one target](docs/screenshots/single.png)

*Single view: the hop table, the destination timeline and the timeline of hop 1. The hints
below the table show that the loss at hops 10 and 11 is ICMP rate limiting.*

![Summary view: all targets and sources in one table](docs/screenshots/summary.png)

*Summary view: all targets of all sources in one table, with one timeline for each.*

<img src="docs/screenshots/remote.png" width="400" alt="Trace from Remote Host sheet after Check Host">

*Trace from Remote Host: "Check Host" shows the OS and CPU of the host, and if ICMP is
permitted. Here ICMP is not permitted, so HopTrace selects UDP.*

## Documentation

| Document | Content |
|---|---|
| [User guide](docs/user-guide.md) | All functions, settings, remote hosts, alerts, export, permissions |
| [Architecture and development](docs/architecture.md) | Probe engine, statistics, data storage, project structure, build and test, updates, command-line tool |

## Limits

- The longest time range of one view is 48 hours. Use the arrows to see older data.
- No TCP probes.

## License

MIT. See [LICENSE](LICENSE).
