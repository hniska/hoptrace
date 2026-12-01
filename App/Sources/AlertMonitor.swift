import AppKit
import Foundation
import HopTraceCore
import Observation
import UserNotifications

/// One line of the alert log.
struct AlertLogEntry: Identifiable {
    let id = UUID()
    let targetID: UUID
    let targetName: String
    let event: AlertEvent
    let ruleTitle: String
}

/// Shows banners also while the app is in front.
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .list, .sound] }
}

/// Evaluates the global alert rules for all targets, keeps the alert log, and sends
/// notifications. Owned by `AppModel`; `TargetModel` calls `process` for each new round.
@MainActor
@Observable
final class AlertMonitor {
    static let maxLog = 500

    /// Newest first.
    private(set) var log: [AlertLogEntry] = []
    /// Active rule IDs of each target.
    private(set) var activeRules: [UUID: Set<UUID>] = [:]

    @ObservationIgnored private var settings = AppSettings()
    @ObservationIgnored private var evaluators: [UUID: AlertEvaluator] = [:]
    @ObservationIgnored private var authorizationRequested = false
    @ObservationIgnored private let delegate = NotificationDelegate()

    func hasActiveAlert(_ target: UUID) -> Bool { !(activeRules[target]?.isEmpty ?? true) }

    /// Titles of the active alerts of a target.
    func activeTitles(_ target: UUID) -> [String] {
        let ids = activeRules[target] ?? []
        return settings.alertRules.filter { ids.contains($0.id) }.map(\.title)
    }

    func configure(_ s: AppSettings) {
        let wasOn = settings.alertsEnabled
        settings = s
        if !s.alertsEnabled { evaluators.removeAll(); activeRules.removeAll() }
        for id in Array(evaluators.keys) {
            evaluators[id]?.update(rules: s.alertRules)
            activeRules[id] = evaluators[id]?.active
        }
        if s.alertsEnabled && !wasOn { requestAuthorization() }
    }

    func reset(target: UUID) {
        evaluators[target] = nil
        activeRules[target] = nil
    }

    func clearLog() { log.removeAll() }

    // MARK: Evaluation

    func process(_ round: RoundRecord, target: TargetModel) {
        guard var ev = prepare(target) else { return }
        let events = ev.process(round)
        finish(ev, events, target)
    }

    func process(_ change: RouteChange, target: TargetModel) {
        guard var ev = prepare(target) else { return }
        let events = ev.process(change)
        finish(ev, events, target)
    }

    private func prepare(_ target: TargetModel) -> AlertEvaluator? {
        guard settings.alertsEnabled, !target.config.alertsMuted else { return nil }
        return evaluators[target.id] ?? AlertEvaluator(rules: settings.alertRules)
    }

    private func finish(_ ev: AlertEvaluator, _ events: [AlertEvent], _ target: TargetModel) {
        evaluators[target.id] = ev
        if activeRules[target.id] ?? [] != ev.active { activeRules[target.id] = ev.active }
        for e in events { record(e, target: target) }
    }

    private func record(_ e: AlertEvent, target: TargetModel) {
        let rule = settings.alertRules.first { $0.id == e.ruleID }
        let entry = AlertLogEntry(targetID: target.id, targetName: target.displayName, event: e,
                                  ruleTitle: rule?.title ?? e.detail)
        log.insert(entry, at: 0)
        if log.count > Self.maxLog { log.removeLast(log.count - Self.maxLog) }
        let verb = e.state == .triggered ? "Alert" : "Cleared"
        notify(title: "\(verb): \(target.displayName)", body: "\(entry.ruleTitle) (\(e.valueText))")
    }

    // MARK: Notifications

    private func requestAuthorization() {
        guard !authorizationRequested, Bundle.main.bundleIdentifier != nil else { return }
        authorizationRequested = true
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        requestAuthorization()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if settings.alertSound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    func sendTestNotification() {
        notify(title: "HopTrace test", body: "Alert notifications work.")
    }
}
