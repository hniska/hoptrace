import HopTraceCore
import SwiftUI

struct TargetEditor: View {
    @State var config: TargetConfig
    let isNew: Bool
    /// Active remote hosts that can also run a new target.
    let remoteSources: [TraceSource]
    /// The target, and the remote hosts that also run it.
    let onSave: (TargetConfig, [UUID]) -> Void
    /// Remote hosts that also run the new target. All are on at the start.
    @State private var runOn: Set<UUID>
    @Environment(\.dismiss) private var dismiss

    init(config: TargetConfig, isNew: Bool, remoteSources: [TraceSource] = [],
         onSave: @escaping (TargetConfig, [UUID]) -> Void) {
        _config = State(initialValue: config)
        self.isNew = isNew
        self.remoteSources = isNew ? remoteSources : []
        self.onSave = onSave
        _runOn = State(initialValue: Set(self.remoteSources.map(\.id)))
    }

    private var hostValid: Bool { !config.host.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "New Target" : "Edit Target").font(.title2.bold()).padding([.horizontal, .top])
            Form {
                Section {
                    TextField("Host or IP address", text: $config.host, prompt: Text("example.com or 192.168.1.1"))
                    TextField("Label", text: $config.label, prompt: Text("Optional"))
                }
                Section("Probing") {
                    Picker("Protocol", selection: $config.proto) {
                        Text("ICMP (ping)").tag(ProbeProtocol.icmp)
                        Text("UDP").tag(ProbeProtocol.udp)
                    }
                    if config.proto == .udp {
                        TextField("Destination port", value: $config.udpPort, format: .number.grouping(.never))
                        Text("Use UDP when the destination or the path filters ICMP. The destination answers with “port unreachable”, so use a closed port (default 33434).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Address family", selection: $config.family) {
                        Text("Automatic (IPv4 first)").tag(TargetConfig.AddressFamily.auto)
                        Text("IPv4").tag(TargetConfig.AddressFamily.v4)
                        Text("IPv6").tag(TargetConfig.AddressFamily.v6)
                    }
                    LabeledContent("Interval") {
                        HStack {
                            Slider(value: $config.interval, in: 0.2...60) { EmptyView() }
                            TextField("", value: $config.interval, format: .number.precision(.fractionLength(0...2)))
                                .frame(width: 56)
                            Text("s")
                        }
                    }
                    Stepper("Payload: \(config.payloadLength) bytes", value: $config.payloadLength, in: 4...1400, step: 4)
                        .disabled(config.proto == .udp)
                        .help("ICMP payload size. UDP uses the length to identify probes.")
                }
                Section("Alerts") {
                    Toggle("Send alerts for this target", isOn: Binding(get: { !config.alertsMuted }, set: { config.alertsMuted = !$0 }))
                }
                if !remoteSources.isEmpty {
                    Section {
                        ForEach(remoteSources) { s in
                            Toggle(isOn: Binding(get: { runOn.contains(s.id) },
                                                 set: { if $0 { runOn.insert(s.id) } else { runOn.remove(s.id) } })) {
                                Text(s.name)
                                if s.name != s.host { Text(s.host) }
                            }
                        }
                    } header: {
                        Text("Also Run on Remote Hosts")
                    } footer: {
                        Text("A remote host uses the protocol of its other targets.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    config.host = config.host.trimmingCharacters(in: .whitespaces)
                    config.interval = min(60, max(0.2, config.interval))
                    onSave(config, remoteSources.map(\.id).filter { runOn.contains($0) })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!hostValid)
            }
            .padding()
        }
        .frame(width: 460)
    }
}
