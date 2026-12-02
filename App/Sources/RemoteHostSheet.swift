import HopTraceCore
import SwiftUI

/// Sheet "Trace from Remote Host": checks a host over SSH and starts copies of local
/// targets on it.
struct RemoteHostSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Duration: String, CaseIterable, Identifiable {
        case forever = "Until stopped", m15 = "15 min", h1 = "1 h", h24 = "24 h"
        var id: String { rawValue }
        var seconds: TimeInterval? {
            switch self {
            case .forever: nil
            case .m15: 900
            case .h1: 3600
            case .h24: 86400
            }
        }
    }

    @State private var host = ""
    @State private var name = ""
    @State private var nameEdited = false
    @State private var selected: Set<UUID> = []
    @State private var duration = Duration.forever
    @State private var proto = ProbeProtocol.icmp
    @State private var info: RemoteInfo?
    @State private var checking = false
    @State private var error: String?
    @State private var checkTask: Task<Void, Never>?
    @State private var sshHosts: [String] = []

    private var hostTrimmed: String { host.trimmingCharacters(in: .whitespaces) }

    /// The agent program for the host (nil when the app has none).
    private var hasAgent: Bool {
        guard let info else { return false }
        return model.agentBinaries.binary(os: info.os, cpu: info.cpu) != nil
    }

    private var problem: String? {
        guard let info else { return nil }
        if let w = info.windows { return w.problem }
        if info.baseDir == nil {
            return "The host has no directory that is writable and allows execution (/tmp, ~/.cache/hoptrace)."
        }
        if !hasAgent { return "HopTrace has no agent for \(info.os) \(info.cpu)." }
        return nil
    }

    private var canStart: Bool {
        info != nil && problem == nil && !selected.isEmpty && !hostTrimmed.isEmpty && !checking
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trace from Remote Host").font(.headline)
            Form {
                hostRow
                TextField("Name", text: Binding(get: { name }, set: { name = $0; nameEdited = true }),
                          prompt: Text(hostTrimmed.isEmpty ? "Name in HopTrace" : hostTrimmed))
                checkSection
                Picker("Duration", selection: $duration) {
                    ForEach(Duration.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Protocol", selection: $proto) {
                    Text("ICMP").tag(ProbeProtocol.icmp)
                        .disabled(info?.icmpPermitted == false)
                    // Windows hosts have no UDP probes (the agent uses the .NET Ping class).
                    if info?.isWindows != true {
                        Text("UDP").tag(ProbeProtocol.udp)
                    }
                }
                .pickerStyle(.segmented)
                .help("Probe protocol of the targets on the remote host")
            }
            .formStyle(.columns)
            targetList
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart)
            }
        }
        .padding()
        .frame(width: 480)
        .onAppear {
            sshHosts = SSHConfig.hosts()
            if selected.isEmpty { selected = Set(model.localTargets.map(\.id)) }
        }
        .onChange(of: host) {
            // Another host: the result of the check does not apply.
            checkTask?.cancel()
            checking = false
            info = nil
            error = nil
        }
        .onDisappear { checkTask?.cancel() }
    }

    private var hostRow: some View {
        LabeledContent("Host") {
            HStack(spacing: 6) {
                TextField("Host", text: $host, prompt: Text("user@host or SSH alias"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .onSubmit { check() }
                if !sshHosts.isEmpty {
                    Menu {
                        ForEach(sshHosts, id: \.self) { h in
                            Button(h) { host = h }
                        }
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Hosts from ~/.ssh/config")
                }
            }
        }
        .onChange(of: host) {
            if !nameEdited { name = "" }
        }
    }

    @ViewBuilder private var checkSection: some View {
        LabeledContent("Check") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("Check Host") { check() }
                        .disabled(hostTrimmed.isEmpty || checking)
                    if checking { ProgressView().controlSize(.small) }
                }
                if let error {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let info {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                        if let w = info.windows {
                            GridRow { Text("OS").foregroundStyle(.secondary); Text("\(w.osName) (\(info.osVersion))") }
                            GridRow { Text("CPU").foregroundStyle(.secondary); Text(info.cpu) }
                            GridRow {
                                Text("PowerShell").foregroundStyle(.secondary)
                                Text("\(w.psVersion) (\(w.languageMode))")
                            }
                            GridRow {
                                Text("Agent").foregroundStyle(.secondary)
                                Text("PowerShell script, nothing on disk")
                            }
                        } else {
                            GridRow { Text("OS").foregroundStyle(.secondary); Text("\(info.os) \(info.osVersion)") }
                            GridRow { Text("CPU").foregroundStyle(.secondary); Text(info.cpu) }
                            GridRow {
                                Text("ICMP").foregroundStyle(.secondary)
                                Text(info.icmpPermitted ? "Permitted" : "Not permitted")
                            }
                            GridRow { Text("Directory").foregroundStyle(.secondary); Text(info.baseDir ?? "None") }
                        }
                    }
                    .font(.callout)
                    if info.isWindows, problem == nil {
                        Label("Windows hosts use only ICMP. PowerShell measures the times: single values can be some milliseconds too high.",
                              systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !info.icmpPermitted, !info.isWindows {
                        Label("ICMP is not permitted for this user on the host. HopTrace uses UDP.",
                              systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var targetList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Targets").font(.subheadline.weight(.semibold))
            if model.localTargets.isEmpty {
                Text("There are no targets on this Mac.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.localTargets) { t in
                        Toggle(isOn: Binding(get: { selected.contains(t.id) },
                                             set: { if $0 { selected.insert(t.id) } else { selected.remove(t.id) } })) {
                            HStack(spacing: 6) {
                                Text(t.baseName).lineLimit(1)
                                Text(t.config.host).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 120)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func check() {
        let h = hostTrimmed
        guard !h.isEmpty, !checking else { return }
        checking = true
        error = nil
        info = nil
        checkTask = Task {
            do {
                let result = try await SSHRunner().detect(host: h)
                guard !Task.isCancelled, h == hostTrimmed else { return }
                info = result
                if result.isWindows { proto = .icmp } else if !result.icmpPermitted { proto = .udp }
            } catch let e as SSHError {
                guard !Task.isCancelled, h == hostTrimmed else { return }
                error = e.message
            } catch {
                guard !Task.isCancelled, h == hostTrimmed else { return }
                self.error = "\(error)"
            }
            checking = false
        }
    }

    private func start() {
        let configs = model.localTargets.filter { selected.contains($0.id) }.map(\.config)
        let until = duration.seconds.map { Date().addingTimeInterval($0) }
        let chosen: ProbeProtocol = info?.isWindows == true ? .icmp : info?.icmpPermitted == false ? .udp : proto
        model.startSource(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? hostTrimmed : name.trimmingCharacters(in: .whitespaces),
                          host: hostTrimmed, targets: configs, until: until, proto: chosen)
        dismiss()
    }
}

/// Reads the host aliases of `~/.ssh/config`.
enum SSHConfig {
    /// Names of `Host` lines. Patterns (`*`, `?`) and negations are skipped.
    static func hosts(file: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".ssh/config")) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return parse(text)
    }

    static func parse(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let words = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard let first = words.first, first.lowercased() == "host" else { continue }
            for w in words.dropFirst() {
                if w.hasPrefix("#") { break }
                if w.contains("*") || w.contains("?") || w.hasPrefix("!") { continue }
                let s = String(w)
                if !out.contains(s) { out.append(s) }
            }
        }
        return out
    }
}
