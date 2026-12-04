# HopTrace user guide

This guide tells how to use the functions of HopTrace. For the build steps, see the
[README](../README.md#getting-started). For the probe engine, see [architecture.md](architecture.md).

- [Targets and probing](#targets-and-probing)
- [Hop table](#hop-table)
- [Summary view](#summary-view)
- [Timelines](#timelines)
- [Timeline comments](#timeline-comments)
- [Route changes and problem hints](#route-changes-and-problem-hints)
- [Status and MOS](#status-and-mos)
- [Alerts](#alerts)
- [Remote hosts](#remote-hosts)
- [Compare view](#compare-view)
- [Export and copy](#export-and-copy)
- [Data storage](#data-storage)
- [Local network permission](#local-network-permission)

## Targets and probing

- Continuous traceroute to many targets at the same time (interval 0.2 s to 60 s).
- IPv4 and IPv6.
- Probe protocol: **ICMP** (default) or **UDP**. Set the default for new targets in
  Settings › Probing ("Use for All Targets" changes all targets). Change one target with the
  ICMP/UDP control in the toolbar, or in the target menu in the sidebar. The data stays
  when you change the protocol.
- Use UDP when a host or path blocks ICMP. For the details of the two probe types, see
  [architecture.md](architecture.md#no-root-access).

## Hop table

- Hop table: Avg, Min, Max, current, p95, jitter, loss %, sent, and a latency graph for each hop.
- Reverse DNS names for each hop.
- A hop that never answers shows "no data".

## Summary view

Select "Summary" at the top of the sidebar to see all targets in one table.

- Columns: name, host and IP, protocol, current RTT, avg, min, max, jitter, loss %, MOS, hops,
  route changes, last route change, and a small graph. Click a column title to sort.
- Pick a time range in the toolbar. The range cannot be longer than the memory retention
  (see Settings). The Summary view uses data in memory only.
- Double-click a row to open that target. The context menu has Pause/Resume and Clear Data.
- Below the table, one latency timeline for each target shares the same time axis.

## Timelines

- Timeline graphs: one for the destination, and one for each hop that you add.
  Double-click a hop in the table (or use its context menu) to add or remove its graph.
  The graph follows the router by its address, also when the route changes.
- Each graph shows the average line, the min–max band, latency color zones, and red loss bars
  (loss scale on the right).
- **Focus period**: click on a timeline to show the hop table for that time, or drag to
  select a time window. Press Esc or click "Clear Focus" to show the full range again.
- **Go back in time**: use the arrows above the timelines, or click the time range and
  select a date. "Go Live" shows the newest data again. Windows older than the data in
  memory come from the database.
- The longest time range of one view is 48 hours. Use the arrows to see older data.

## Timeline comments

- Right-click a timeline graph and choose "Add Comment Here...".
- The comment shows as a purple marker on all graphs of the target. Point at the marker to
  read the text. Click the marker to edit or delete the comment.
- The "Comments" button shows the list of comments. Click a comment to go to its time.
- Comments are in `~/Library/Application Support/HopTrace/comments.json`, not in the
  database. They stay when you clear the data. HopTrace deletes them when you remove the target.

## Route changes and problem hints

- Route-change detection. The table splits the statistics per route, so one hop never mixes
  two routers. The "Route changes" button shows the old and new path side by side.
- Problem attribution. Loss at a hop is important only when it continues to all later hops.
  If it does not continue, HopTrace shows a hint: the router probably limits its ICMP answers.

## Status and MOS

- Estimated [MOS](https://en.wikipedia.org/wiki/Mean_opinion_score) (E-model, G.711) for the destination.
- Status for each target (OK / Warning / Down) in the sidebar and in the menu bar.

## Alerts

- Rules for average latency, packet loss, MOS, route change, and destination down.
- An alert triggers once when the condition starts. It clears when the condition ends.
- The app sends a macOS notification (with an optional sound) and writes the event to the
  alert log (menu File > Show Alerts, or Shift-Command-A).
- A bell shows in the sidebar for a target with an active alert.
- Edit the rules in Settings > Alerts. A target can opt out in its Edit dialog.
- Use "Send Test Notification" to check that notifications work.

## Remote hosts

Run the targets from a Linux or Windows host over SSH.

1. Click the server-rack button in the toolbar (or File › Trace from Remote Host…).
2. Type `user@host` or an SSH alias, and click "Check Host". HopTrace shows the OS and CPU
   of the host, and if ICMP is permitted. If ICMP is not permitted, HopTrace selects UDP and
   shows a warning below "Protocol". The warning gives the reason: on Linux, no group of the SSH
   user is in the kernel setting `net.ipv4.ping_group_range`. To use ICMP, add a group of the
   user to this setting on the host, then click "Check Host" again.
3. Select the duration, the protocol and the targets, and click "Start".

The host shows as a group in the sidebar. HopTrace uploads a small agent program to the host
for each run and removes it after the run.

To run a new target on the remote hosts too:

- When you add a target, the "New Target" sheet shows the remote hosts that run now. All of them
  are selected. Clear a host if it must not run the target.
- For a target that you added before, right-click it in the sidebar and select
  "Run on Remote Host" › the host.

The run on the host does not stop: the agent starts the new target at once. The new target on the
host uses the protocol of the other targets on that host (for example UDP, if ICMP is not
permitted).

Requirements:

- The SSH login must work with a key and without a password prompt.
- A Windows host needs the OpenSSH server and PowerShell in FullLanguage mode.
- UDP on Windows needs a firewall that lets ICMP error messages in.

<img src="screenshots/remote.png" width="400" alt="Trace from Remote Host sheet after Check Host">

## Compare view

Select "Compare" in the toolbar to show one timeline for each source (this Mac and the remote
hosts) of the same target, on the same time axis.

## Export and copy

- "Copy as Text" puts an [mtr](https://en.wikipedia.org/wiki/MTR_%28software%29)-style table on the clipboard (for example for your ISP).
- Export menu (toolbar button and File › Export):
  - "Export Hop Table as CSV…"
  - "Export Samples as CSV…" (one row for each hop in each round, for the shown time range,
    also from the database)
  - "Export Image…" (PNG of the hop table and the timelines, 2x)
  - "Copy Image" and "Copy as Text"
- The file name is `target_yyyy-MM-dd_HHmm.csv`. CSV files follow [RFC 4180](https://www.rfc-editor.org/rfc/rfc4180). Times are UTC (ISO 8601).

## Data storage

- HopTrace saves all rounds and route changes in a SQLite database. The default storage time
  is 30 days (Settings › Data). You can go back in time, also after a restart.
- To turn off the database, clear "Save measurements in a database" in Settings.
- For the file location and the format, see [architecture.md](architecture.md#data-storage).

## Local network permission

macOS 15 and later block apps from sending to devices on the local network until you
allow it. The first time HopTrace probes your router, macOS shows the question
"Allow HopTrace to find devices on local networks?". Click **Allow**.

If you clicked "Don't Allow", the Gateway target shows "No route to host", and hop 1 of
all targets shows `*`. To fix this, open System Settings › Privacy & Security ›
Local Network and turn on HopTrace.

The app has an ad-hoc signature. When you build it again, macOS can ask again.
