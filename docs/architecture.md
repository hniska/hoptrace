# HopTrace architecture and development

This document tells how the probe engine works and how to build and test HopTrace.
For the functions of the app, see the [user guide](user-guide.md).

- [How it works](#how-it-works)
- [Project structure](#project-structure)
- [Build and test](#build-and-test)
- [Updates](#updates)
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
- A test copy of the app with another bundle ID (see [Updates](#updates)) uses its own folder,
  `HopTrace-<bundle ID>`. It cannot change the database of the real app.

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
| `scripts` | Build scripts for the app, the agents and the updates |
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
mise run test-update-build   # tests of the update build (offline, about 1 minute)
```

`mise run build` runs `scripts/build-app.sh`. It writes `build/HopTrace.app` and
`build/HopTrace.zip`. A plain build uses an ad-hoc signature, so it works offline. With
`--notarize` or `--require-updates`, it signs with the first "Developer ID Application" identity
in your Keychain (ad-hoc if there is none). `SIGN_IDENTITY` always wins; `SIGN_IDENTITY=-`
forces an ad-hoc signature. A copy with `HOPTRACE_APP_NAME` but with the release
`HOPTRACE_BUNDLE_ID` is refused, because it would open the real database. Run `scripts/build-app.sh --help` for all settings.

The Xcode project is generated from `project.yml`. Do not commit `HopTrace.xcodeproj`.
To work in Xcode, run `mise run gen` and open `HopTrace.xcodeproj`.

Internet tests are off by default. To run them:

```sh
HOPTRACE_NETWORK_TESTS=1 mise run test
```

Run `mise tasks` to see all tasks (for example the agent builds and the Linux tests).

## Updates

HopTrace can update itself with [Sparkle](https://sparkle-project.org), through the package
[mac-app-updates](https://github.com/hniska/mac-app-updates) (exact version in `project.yml`).

A build has the update function only when its builder sets the update settings. The source
code has no default update host. With no settings, the app has no "Check for Updates…" menu
item, no "Updates" section in Settings, and it sends no update request. A build from the Xcode
IDE has no settings, so it has no update function.

### Settings

Set the settings in the environment or in `update.local.env` in the repo root (`KEY=value`
lines). Git ignores this file. Do not commit it. The environment wins over the file.

| Setting | Value |
|---|---|
| `UPDATE_FEED_URL` | https URL of `appcast.xml`. This address is permanent: each build holds it. |
| `UPDATE_PUBLIC_ED_KEY` | Sparkle public key (base64 of 32 bytes) |
| `UPDATE_DOWNLOAD_URL_PREFIX` | Folder URL where the zips are served (`make-update.sh`) |
| `UPDATE_UPLOAD_COMMAND` | Or: a program that uploads one file and prints its URL (`publish-update.sh`) |
| `UPDATE_KEY_ACCOUNT` | Keychain account of the private signing key |
| `UPDATE_ED_KEY_FILE` | Or: a file with the private signing key |

Set the first two settings together, or none. One setting alone stops the build. Use one key
and one feed for HopTrace only. To make a key, see section 3 of the
[mac-app-updates README](https://github.com/hniska/mac-app-updates#3-set-up-updates-for-your-build).

Example `update.local.env`:

```sh
UPDATE_FEED_URL=https://updates.example.org/hoptrace/appcast.xml
UPDATE_PUBLIC_ED_KEY=<your public key>
UPDATE_DOWNLOAD_URL_PREFIX=https://updates.example.org/hoptrace
UPDATE_KEY_ACCOUNT=<your key account>
```

### Make and publish a release

1. Increase the build number. The default is the number of changes in the history, without the
   working-copy change (jj and git give the same number for the same revision). After a history
   rewrite (squash, abandon), the number can go down. Then set `BUILD_NUMBER=<n>`. Sparkle
   installs only a higher build number.
2. Make the update:
   ```sh
   mise run make-update                  # or: scripts/make-update.sh --notarize
   ```
   The script builds the app with the update settings (`--require-updates`), and writes the zip
   and a signed `appcast.xml` to `build/update/`. It uploads nothing. With only
   `UPDATE_UPLOAD_COMMAND`, it writes only the zip.
3. Upload. With a plain folder host, upload the zip first and `appcast.xml` last. With an upload
   command, run:
   ```sh
   mise run publish-update
   ```
   This script uploads the zip, checks it, writes the signed feed, uploads the feed and checks
   the live feed.

`scripts/build-app.sh --notarize` notarizes the app. It needs a Developer ID identity and a
notarytool profile (`NOTARY_PROFILE`, default `HopTrace-notary`).

### Test

`mise run test-update-build` runs offline with an ad-hoc signature and a throw-away key file. It
does not read `update.local.env` or the Keychain. It checks a build with no settings, a build with
settings (Info.plist keys, Sparkle, signature, zip and signed feed), one setting alone, a bad
build number, the signing choice, the build number in jj and git, the version of the package
checkout, and the `--help` text. `scripts/test-update-build.sh --fast` runs the checks without a
build. The scripts use the package checkout in `build/dd` only when its version is the
`exactVersion` in `project.yml`; else `scripts/build-app.sh` resolves the packages again.

Manual end-to-end test (build 1000 updates to build 1001, feed on `127.0.0.1`):

1. Use a test bundle ID and a test app name. Then the test copy has its own preferences and its
   own data folder, and it cannot change the real app. Do not use your real feed, key or
   `update.local.env`.
   ```sh
   W=/tmp/hoptrace-update && mkdir -p $W
   head -c 32 /dev/urandom | base64 > $W/key        # throw-away private key, no Keychain
   export UPDATE_SETTINGS_FILE=$W/none.env SIGN_IDENTITY=-
   export HOPTRACE_BUNDLE_ID=se.niska.hoptrace.updatetest HOPTRACE_APP_NAME=HopTraceUpdateTest
   export UPDATE_FEED_URL=http://127.0.0.1:8765/appcast.xml
   export UPDATE_DOWNLOAD_URL_PREFIX=http://127.0.0.1:8765 UPDATE_ED_KEY_FILE=$W/key
   export UPDATE_PUBLIC_ED_KEY="$(python3 -I build/dd/SourcePackages/checkouts/mac-app-updates/scripts/lib/ed25519_public_key.py $W/key)"
   ```
   (Run `mise run build` one time first, so that the package checkout exists.)
2. Make build 1001 and its feed:
   `HOPTRACE_OUT_DIR=$W/new BUILD_NUMBER=1001 scripts/make-update.sh --no-feed-check --out $W/feed`
3. Make build 1000: `HOPTRACE_OUT_DIR=$W/old BUILD_NUMBER=1000 scripts/build-app.sh`
4. Serve the feed: `cd $W/feed && python3 -m http.server 8765 --bind 127.0.0.1`
5. Open `$W/old/HopTraceUpdateTest.app`. **Expected:** the app menu has "Check for Updates…".
   Settings › Updates shows "Version 0.1.0 (build 1000)". The first start can show the Sparkle
   window at once (a scheduled check).
6. Choose **Check for Updates…**, then **Install Update**, then **Install and Relaunch**.
   **Expected:** the app starts again. Settings › Updates shows build 1001.
7. Cases that must fail (start from a new copy of build 1000 each time):
   - Change one byte of `appcast.xml` in a copy of the feed. **Expected:** "The update feed is
     improperly signed and could not be validated."
   - Sign the zip with a second key, and sign the feed again with the first key
     (`sign_update --ed-key-file`). **Expected:** "The update is improperly signed and could
     not be validated." Build 1000 stays.
8. Clean up: stop the server, quit the test app, then
   `defaults delete se.niska.hoptrace.updatetest` and remove `$W`,
   `~/Library/Application Support/HopTrace-se.niska.hoptrace.updatetest`,
   `~/Library/Caches/se.niska.hoptrace.updatetest` and
   `~/Library/HTTPStorages/se.niska.hoptrace.updatetest`.

## Command-line tool

The package also has a small CLI. Use it to check the engine without the app:

```sh
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli 1.1.1.1 20 icmp 1
swift run -c release --package-path Packages/HopTraceCore hoptrace-cli google.com 20 udp 1
```

Arguments: host, number of rounds, protocol, interval in seconds.
