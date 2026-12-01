import AppKit
import HopTraceCore
import SwiftUI
import UniformTypeIdentifiers

/// Export actions of the shown target. Used by the toolbar menu and the File menu.
@MainActor
struct ExportActions {
    let hopTableCSV: () -> Void
    let samplesCSV: () -> Void
    let exportImage: () -> Void
    let copyImage: () -> Void
    let copyText: () -> Void
}

struct ExportActionsKey: FocusedValueKey { typealias Value = ExportActions }

extension FocusedValues {
    var exportActions: ExportActions? {
        get { self[ExportActionsKey.self] }
        set { self[ExportActionsKey.self] = newValue }
    }
}

/// The items of the Export menu (toolbar and File menu).
struct ExportMenuItems: View {
    let actions: ExportActions?

    var body: some View {
        Button("Export Hop Table as CSV…") { actions?.hopTableCSV() }
        Button("Export Samples as CSV…") { actions?.samplesCSV() }
        Divider()
        Button("Export Image…") { actions?.exportImage() }
        Button("Copy Image") { actions?.copyImage() }
        Divider()
        Button("Copy as Text") { actions?.copyText() }
    }
}

/// File menu: Export submenu for the target in the front window.
struct ExportCommands: Commands {
    @FocusedValue(\.exportActions) private var actions

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Menu("Export") { ExportMenuItems(actions: actions) }
                .disabled(actions == nil)
        }
    }
}

/// Export work: file names, save panels, CSV files off the main thread, images.
@MainActor
enum Exporter {
    static func fileName(label: String, ext: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        var safe = label.map { $0.isLetter || $0.isNumber || ".-_".contains($0) ? String($0) : "-" }.joined()
        while safe.contains("--") { safe = safe.replacingOccurrences(of: "--", with: "-") }
        safe = safe.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "\(safe.isEmpty ? "hoptrace" : safe)_\(f.string(from: date)).\(ext)"
    }

    private static func askURL(name: String, type: UTType) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        return await panel.begin() == .OK ? panel.url : nil
    }

    private static func fail(_ error: Error) {
        let a = NSAlert(error: error)
        a.messageText = "Export failed"
        a.runModal()
    }

    static func actions(target: TargetModel, detail: DetailModel, model: AppModel) -> ExportActions {
        ExportActions(
            hopTableCSV: { Task { await hopTable(target, detail, model) } },
            samplesCSV: { Task { await samples(target, detail) } },
            exportImage: { Task { await image(target, detail, model) } },
            copyImage: { copyImage(target, detail, model) },
            copyText: { copyText(target, detail, model) })
    }

    // MARK: CSV

    private static func hopTable(_ target: TargetModel, _ detail: DetailModel, _ model: AppModel) async {
        let stats = detail.stats
        guard let url = await askURL(name: fileName(label: target.displayName, ext: "csv"), type: .commaSeparatedText) else { return }
        var names: [IPAddr: String] = [:]
        for ip in stats.sections.lazy.flatMap(\.rows).flatMap({ $0.responders.map(\.ip) }) {
            if let n = model.names.cached(ip) { names[ip] = n }
        }
        let known = names
        do {
            try await Task.detached(priority: .userInitiated) {
                try CSVExport.writeHopTable(stats, name: { known[$0] }, to: url)
            }.value
        } catch { fail(error) }
    }

    private static func samples(_ target: TargetModel, _ detail: DetailModel) async {
        guard let url = await askURL(name: fileName(label: target.displayName + "_samples", ext: "csv"), type: .commaSeparatedText) else { return }
        // Same data source as `DetailModel`: memory, or the database for older windows.
        let from = detail.from, to = detail.to
        let history = target.history, store = target.store, id = target.id
        let useDB = store != nil && from < Date().addingTimeInterval(-history.retention)
        do {
            try await Task.detached(priority: .userInitiated) {
                let rounds = useDB && store != nil
                    ? store!.rounds(target: id, from: from, to: to)
                    : Array(history.window(from: from, to: to))
                try CSVExport.writeSamples(rounds, to: url)
            }.value
        } catch { fail(error) }
    }

    // MARK: Image

    private static func render(_ target: TargetModel, _ detail: DetailModel, _ model: AppModel) -> NSImage? {
        var names: [IPAddr: String] = [:]
        for ip in detail.stats.sections.lazy.flatMap(\.rows).flatMap({ $0.responders.map(\.ip) }) {
            if let n = model.names.cached(ip) { names[ip] = n }
        }
        let view = ExportImageView(
            title: target.displayName,
            subtitle: "\(target.address?.description ?? target.config.host) · \(target.config.proto.rawValue.uppercased()) · "
                + "\(Fmt.dateTime.string(from: detail.from)) – \(Fmt.dateTime.string(from: detail.to))",
            stats: detail.stats, series: detail.series, from: detail.from, to: detail.to,
            routeChanges: detail.routeChanges, settings: model.settings, names: names)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        return renderer.nsImage
    }

    private static func image(_ target: TargetModel, _ detail: DetailModel, _ model: AppModel) async {
        guard let img = render(target, detail, model), let tiff = img.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        guard let url = await askURL(name: fileName(label: target.displayName, ext: "png"), type: .png) else { return }
        do { try png.write(to: url, options: .atomic) } catch { fail(error) }
    }

    private static func copyImage(_ target: TargetModel, _ detail: DetailModel, _ model: AppModel) {
        guard let img = render(target, detail, model) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([img])
    }

    private static func copyText(_ target: TargetModel, _ detail: DetailModel, _ model: AppModel) {
        let text = Report.text(title: "\(target.displayName) (\(target.address?.description ?? target.config.host), \(target.config.proto.rawValue.uppercased()))",
                               stats: detail.stats, name: { model.names.cached($0) })
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Static (non-interactive) picture of the hop table and the timelines. Used only for image export.
struct ExportImageView: View {
    let title: String
    let subtitle: String
    let stats: WindowStats
    let series: [TimelineSeries]
    let from: Date
    let to: Date
    let routeChanges: [RouteChange]
    let settings: AppSettings
    let names: [IPAddr: String]

    private var scale: Double {
        let m = stats.sections.flatMap(\.rows).compactMap { $0.stats.p95 ?? $0.stats.max }.max() ?? 10
        let steps: [Double] = [5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000]
        return steps.first { $0 >= m * 1.1 } ?? m * 1.1
    }

    private func seriesTitle(_ s: TimelineSeries) -> String {
        let addr = s.address?.description ?? "*"
        let who = s.address.flatMap { names[$0] }.map { "\($0) (\(addr))" } ?? addr
        return s.kind == .destination ? "Destination · \(who)" : (s.ttl.map { "Hop \($0) · " } ?? "") + who
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            table
            ForEach(series) { s in
                LatencyChart(title: seriesTitle(s), kind: s.kind, buckets: s.buckets, from: from, to: to,
                             routeChanges: routeChanges, focus: nil, settings: settings,
                             onFocus: { _ in }, onPoint: { _ in }, onPin: nil)
            }
        }
        .padding(16)
        .frame(width: 1100)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    }

    private func cell(_ s: String, _ width: CGFloat, bold: Bool = false, color: Color = .primary) -> some View {
        Text(s).font(.callout.monospacedDigit().weight(bold ? .semibold : .regular)).foregroundStyle(color)
            .lineLimit(1).frame(width: width, alignment: .trailing)
    }

    private var table: some View {
        let scale = scale
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(stats.sections) { section in
                if stats.sections.count > 1 {
                    Text("Route · \(Fmt.dateTime.string(from: section.firstSeen)) – \(Fmt.dateTime.string(from: section.lastSeen)) · \(section.roundCount) rounds")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 4)
                }
                headerRow(scale)
                ForEach(Array(section.rows.enumerated()), id: \.element.id) { i, row in
                    HStack(spacing: 6) {
                        cell("\(row.ttl)", 30, bold: true)
                        Text(row.primary?.description ?? "*").font(.callout.monospaced()).lineLimit(1).frame(width: 140, alignment: .leading)
                        Text(row.primary.flatMap { names[$0] } ?? "").font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).frame(width: 200, alignment: .leading)
                        cell(Fmt.ms(row.stats.avg), 50, color: row.stats.avg == nil ? .secondary : settings.color(forLatency: row.stats.avg))
                        cell(Fmt.ms(row.stats.min), 50)
                        cell(Fmt.ms(row.stats.max), 50)
                        cell(Fmt.ms(row.stats.p95), 50, color: row.stats.p95 == nil ? .secondary : settings.color(forLatency: row.stats.p95))
                        cell(Fmt.ms(row.stats.jitter), 50)
                        cell(row.stats.sent == 0 ? "–" : Fmt.pct(row.stats.lossPct), 50, bold: row.stats.lossPct > 0,
                             color: row.stats.sent == 0 ? .secondary : lossColor(row.stats.lossPct))
                        cell("\(row.stats.sent)", 50)
                        TraceGraphCell(row: row, scale: scale, settings: settings)
                    }
                    .padding(.vertical, 2)
                    .background(i % 2 == 1 ? Color.gray.opacity(0.08) : .clear)
                }
            }
        }
    }

    private func headerRow(_ scale: Double) -> some View {
        HStack(spacing: 6) {
            Text("Hop").frame(width: 30, alignment: .trailing)
            Text("Address").frame(width: 140, alignment: .leading)
            Text("Name").frame(width: 200, alignment: .leading)
            ForEach(["Avg", "Min", "Max", "p95", "Jitter", "Loss %", "Sent"], id: \.self) { Text($0).frame(width: 50, alignment: .trailing) }
            Text("Latency 0–\(Int(scale)) ms").frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) { Divider() }
    }
}
