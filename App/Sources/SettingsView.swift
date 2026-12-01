import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Data") {
                LabeledContent("Keep data for") {
                    Stepper("\(Int(model.settings.retentionHours)) h", value: $model.settings.retentionHours, in: 1...48)
                }
                Text("Data is kept in memory only. It is lost when you quit the app.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Default interval") {
                    Stepper(String(format: "%.1f s", model.settings.defaultInterval), value: $model.settings.defaultInterval, in: 0.5...60, step: 0.5)
                }
            }
            Section("Probing") {
                LabeledContent("Timeout") {
                    Stepper(String(format: "%.1f s", model.settings.timeout), value: $model.settings.timeout, in: 0.5...10, step: 0.5)
                }
                LabeledContent("Maximum hops") {
                    Stepper("\(model.settings.maxHops)", value: $model.settings.maxHops, in: 5...30)
                }
                LabeledContent("Spread each round over") {
                    Stepper("\(Int(model.settings.pacingMs)) ms", value: $model.settings.pacingMs, in: 0...500, step: 10)
                }
                LabeledContent("Shared-hop budget") {
                    Stepper(model.settings.sharedHopBudget == 0 ? "Off" : String(format: "%.1f probes/s per router", model.settings.sharedHopBudget),
                            value: $model.settings.sharedHopBudget, in: 0...20, step: 0.5)
                }
                Text("Many routers answer only about one probe per second. All targets share the first hops, so without a budget these hops show false loss. Skipped probes are not counted as loss.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Route change after") {
                    Stepper("\(model.settings.routeConfirmRounds) rounds", value: $model.settings.routeConfirmRounds, in: 1...20)
                }
            }
            Section("Colors and warnings") {
                LabeledContent("Latency green below") {
                    Stepper("\(Int(model.settings.goodMs)) ms", value: $model.settings.goodMs, in: 5...1000, step: 5)
                }
                LabeledContent("Latency yellow below") {
                    Stepper("\(Int(model.settings.warnMs)) ms", value: $model.settings.warnMs, in: 10...2000, step: 10)
                }
                LabeledContent("Warning when loss (5 min) above") {
                    Stepper(String(format: "%.1f %%", model.settings.lossWarnPct), value: $model.settings.lossWarnPct, in: 0.5...50, step: 0.5)
                }
                LabeledContent("Warning when p95 (3 min) above") {
                    Stepper("\(Int(model.settings.latencyWarnP95Ms)) ms", value: $model.settings.latencyWarnP95Ms, in: 10...2000, step: 10)
                }
                LabeledContent("Warning when jitter (5 min) above") {
                    Stepper("\(Int(model.settings.jitterWarnMs)) ms", value: $model.settings.jitterWarnMs, in: 1...500)
                }
            }
            Section {
                Button("Restore Defaults") { model.settings = AppSettings() }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 640)
    }
}
