import HopTraceCore
import SwiftUI

/// The "Alerts" window: the log of the last alert events.
struct AlertsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let alerts = model.alerts
        Group {
            if alerts.log.isEmpty {
                ContentUnavailableView("No alerts yet", systemImage: "bell",
                                       description: Text("Alert events appear here when a rule triggers or clears."))
            } else {
                Table(alerts.log) {
                    TableColumn("Time") { Text(Self.format.string(from: $0.event.time)).monospacedDigit() }
                        .width(min: 120, ideal: 130)
                    TableColumn("Target") { Text($0.targetName).lineLimit(1) }
                    TableColumn("Rule") { Text($0.ruleTitle).lineLimit(1) }
                        .width(min: 200, ideal: 280)
                    TableColumn("State") { e in
                        Label(e.event.state == .triggered ? "Triggered" : "Cleared",
                              systemImage: e.event.state == .triggered ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(e.event.state == .triggered ? .red : .green)
                    }
                    .width(min: 90, ideal: 100)
                    TableColumn("Value") { Text($0.event.valueText).monospacedDigit() }
                        .width(min: 80, ideal: 100)
                }
            }
        }
        .toolbar {
            Button("Clear Log") { alerts.clearLog() }.disabled(alerts.log.isEmpty)
        }
        .frame(minWidth: 700, minHeight: 300)
    }

    private static let format: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}

/// Settings section for alerts.
struct AlertSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section("Alerts") {
            Toggle("Enable alerts", isOn: $model.settings.alertsEnabled)
            if model.settings.alertsEnabled {
                Toggle("Play a sound", isOn: $model.settings.alertSound)
                ForEach($model.settings.alertRules) { $rule in
                    AlertRuleRow(rule: $rule)
                }
                Text("An alert triggers once when its condition starts. It clears when the condition ends. A target can opt out in its Edit dialog.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Send Test Notification") { model.alerts.sendTestNotification() }
                    Button("Reset Rules") { model.settings.alertRules = AlertRule.defaults }
                }
            }
        }
    }
}

private struct AlertRuleRow: View {
    @Binding var rule: AlertRule

    var body: some View {
        HStack {
            Toggle(label, isOn: $rule.enabled)
            Spacer()
            if rule.kind != .routeChange {
                if let unit = unit {
                    TextField("", value: $rule.threshold, format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 56).multilineTextAlignment(.trailing)
                    Text(unit).foregroundStyle(.secondary)
                }
                Stepper("\(rule.rounds) rounds", value: $rule.rounds, in: 1...1000)
                    .frame(width: 130)
            }
        }
    }

    private var label: String {
        switch rule.kind {
        case .avgLatency: return "Average latency above"
        case .loss: return "Packet loss above"
        case .mos: return "MOS below"
        case .routeChange: return "Route change"
        case .down: return "Destination down"
        }
    }

    private var unit: String? {
        switch rule.kind {
        case .avgLatency: return "ms"
        case .loss: return "%"
        case .mos: return ""
        default: return nil
        }
    }
}
