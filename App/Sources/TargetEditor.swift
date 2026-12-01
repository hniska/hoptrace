import HopTraceCore
import SwiftUI

struct TargetEditor: View {
    @State var config: TargetConfig
    let isNew: Bool
    let onSave: (TargetConfig) -> Void
    @Environment(\.dismiss) private var dismiss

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
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    config.host = config.host.trimmingCharacters(in: .whitespaces)
                    config.interval = min(60, max(0.2, config.interval))
                    onSave(config)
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
