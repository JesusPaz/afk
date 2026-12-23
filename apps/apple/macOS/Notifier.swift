import AppKit
import UserNotifications
import AFKCore
import AFKHost

/// Shows questions and notices as macOS notifications, answerable from the banner.
@MainActor final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private weak var host: HostController?
    private let center = UNUserNotificationCenter.current()
    private var shown: Set<String> = []
    static let answerPrefix = "answer:"

    init(host: HostController) {
        self.host = host
        super.init()
        center.delegate = self
        host.alert = { [weak self] items in Task { await self?.show(items) } }
    }
    /// One button per answer. Several answers at once need AFK's own list.
    nonisolated static func category(for item: Decision) -> UNNotificationCategory {
        let answers = item.kind == .multiple ? [] : item.options
        return UNNotificationCategory(identifier: item.id, actions: answers.enumerated().map {
            // A locked Mac asks who you are before it takes an answer.
            UNNotificationAction(identifier: answerPrefix + String($0.offset), title: item.label($0.element), options: .authenticationRequired)
        }, intentIdentifiers: [])
    }
    nonisolated static func answer(from action: String, to item: Decision) -> [String]? {
        guard action.hasPrefix(answerPrefix), let index = Int(action.dropFirst(answerPrefix.count)), item.options.indices.contains(index), item.kind != .multiple else { return nil }
        return [item.options[index]]
    }
    nonisolated static func content(for items: [Decision], sound: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        if items.count == 1, let item = items.first {
            content.title = item.title; content.subtitle = item.source; content.body = item.detail ?? ""
            content.categoryIdentifier = item.id; content.threadIdentifier = item.source
            if item.kind != .notice, sound { content.sound = .default }
        } else {
            content.title = L10n.format("%lld preguntas te esperan", items.count); content.body = items.prefix(3).map(\.title).joined(separator: "\n")
            if sound { content.sound = .default }
        }
        return content
    }
    private func show(_ items: [Decision]) async {
        guard let host, let first = items.first, (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
        // It may have been answered while macOS asked for permission.
        let items = items.filter { $0.kind == .notice || host.decisions.pending.map(\.id).contains($0.id) }
        guard !items.isEmpty else { return }
        center.setNotificationCategories(Set(host.decisions.pending.map(Self.category)))
        // Reading them back waits until the new buttons are in place.
        _ = await center.notificationCategories()
        let id = items.count == 1 ? items[0].id : "summary-" + first.id
        if items[0].kind != .notice { shown.insert(id) }
        try? await center.add(UNNotificationRequest(identifier: id, content: Self.content(for: items, sound: host.notifications.sound != false), trigger: nil))
    }
    /// Removes banners whose question is over and counts the rest on the Dock.
    func refresh() {
        guard let host else { return }
        let pending = host.decisions.pending
        let over = shown.filter { id in id.hasPrefix("summary-") ? pending.isEmpty : !pending.contains { $0.id == id } }
        if !over.isEmpty { center.removeDeliveredNotifications(withIdentifiers: Array(over)); shown.subtract(over) }
        let badge = pending.isEmpty ? nil : pending.count.formatted()
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await chose(response.actionIdentifier, on: response.notification.request.identifier)
    }
    private func chose(_ action: String, on id: String) {
        guard let host else { return }
        let item = (host.decisions.pending + host.decisions.recent).first { $0.id == id }
        if let item, let answer = Self.answer(from: action, to: item) {
            if !host.answer(decision: id, answer) { host.showsDecisions = true }
            return
        }
        guard action == UNNotificationDefaultActionIdentifier else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let item, item.kind == .notice, let session = item.botID.flatMap(host.botSession)?.id ?? item.sessionID { host.shown = session } else { host.showsDecisions = true }
    }
}
