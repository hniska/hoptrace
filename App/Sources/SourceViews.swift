import AppKit
import HopTraceCore
import SwiftUI

/// Header of a remote source in the sidebar: name, host, state and actions.
struct SourceHeaderView: View {
    let source: TraceSource
    let driver: RemoteTraceDriver
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(source.name).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    Text(source.host).lineLimit(1)
                    Text("·")
                    stateText
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Actions of this source")
        }
        .textCase(nil)
        .padding(.vertical, 2)
        .contextMenu { actions }
        .help(helpText)
    }

    @ViewBuilder private var actions: some View {
        if source.active {
            Button("Stop") { model.stopSource(source.id) }
        } else {
            Button("Run Again") { model.runSourceAgain(source.id) }
        }
        Button("Show Log") { model.logSource = source }
        Divider()
        Button("Remove", role: .destructive) { model.removeSource(source.id) }
    }

    private var helpText: String {
        guard let until = source.until else { return "Runs until you stop it." }
        return "Runs until \(until.formatted(date: .abbreviated, time: .shortened))."
    }

    @ViewBuilder private var stateText: some View {
        if !source.active {
            Text("Stopped")
        } else {
            switch driver.phase {
            case .idle: Text("Stopped")
            case .connecting, .uploading, .starting: Text("Connecting…").foregroundStyle(.orange)
            case .stopping: Text("Stopping…").foregroundStyle(.secondary)
            case .live: Text("Live").foregroundStyle(.green)
            case .waiting(let retryAt, let reason):
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let n = max(0, Int(retryAt.timeIntervalSince(context.date).rounded(.up)))
                    Text("Reconnecting in \(n) s: \(reason)").foregroundStyle(.orange)
                }
            case .failed(let msg): Text("Failed: \(msg)").foregroundStyle(.red)
            case .ended(let msg): Text("Ended: \(msg)")
            }
        }
    }
}

/// Sheet with the log of the agent run of one source.
struct AgentLogView: View {
    let source: TraceSource
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Agent Log – \(source.name)").font(.headline)
            if let driver = model.driver(for: source) {
                info(driver)
                logList(driver)
            } else {
                Text("This source does not exist any more.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Copy") { copy() }
                    .help("Copy the log lines to the clipboard")
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 640, idealWidth: 720, minHeight: 360, idealHeight: 460)
    }

    private func info(_ driver: RemoteTraceDriver) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
            GridRow {
                Text("Host").foregroundStyle(.secondary)
                Text(source.host).textSelection(.enabled)
            }
            GridRow {
                Text("Run ID").foregroundStyle(.secondary)
                Text(driver.runID ?? "–").monospaced().textSelection(.enabled)
            }
            GridRow {
                Text("Clock offset").foregroundStyle(.secondary)
                if let c = driver.clock {
                    Text(String(format: "%+.3f s", c.offset)).monospacedDigit()
                } else {
                    Text("–")
                }
            }
            GridRow {
                Text("Uncertainty").foregroundStyle(.secondary)
                if let c = driver.clock {
                    HStack(spacing: 4) {
                        Text(String(format: "± %.3f s", c.uncertainty)).monospacedDigit()
                            .foregroundStyle(c.uncertainty > 0.5 ? .orange : .primary)
                        if c.uncertainty > 0.5 {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help("The time of the host is not exact. Times of the remote data can be wrong by this value.")
                        }
                    }
                } else {
                    Text("–")
                }
            }
        }
        .font(.callout)
    }

    private func logList(_ driver: RemoteTraceDriver) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(driver.log) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Fmt.time.string(from: line.time)).foregroundStyle(.secondary)
                            Text(line.text).textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                        .id(line.id)
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .padding(8)
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .onAppear { scrollToEnd(proxy, driver) }
            .onChange(of: driver.log.last?.id) { scrollToEnd(proxy, driver) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, _ driver: RemoteTraceDriver) {
        if let id = driver.log.last?.id { proxy.scrollTo(id, anchor: .bottom) }
    }

    private func copy() {
        guard let driver = model.driver(for: source) else { return }
        var lines = ["Source: \(source.name) (\(source.host))", "Run ID: \(driver.runID ?? "-")"]
        if let c = driver.clock {
            lines.append(String(format: "Clock offset: %+.3f s, uncertainty: %.3f s", c.offset, c.uncertainty))
        }
        lines += driver.log.map { "\(Fmt.time.string(from: $0.time)) \($0.text)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}
