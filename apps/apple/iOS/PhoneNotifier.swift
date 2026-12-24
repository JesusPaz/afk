import UIKit
import UserNotifications
import AFKCore

/// Tells the person that something arrived: with its text while AFK is open, and through Apple, without
/// any text, while it is closed.
@MainActor final class PhoneNotifier: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = RemoteModel()
    private var badge: Int?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        model.onTrusted = { [weak self] in Task { await self?.enable() } }
        model.onDecisions = { [weak self] in self?.count($0) }
        model.onAlert = { items, sound in
            // Behind another app, the banner would leave the text on the lock screen.
            guard UIApplication.shared.applicationState == .active else { return }
            // A nil trigger shows it at once.
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: Self.content(for: items, sound: sound), trigger: nil))
        }
        return true
    }
    /// Only a trusted iPhone gets questions, so only then does it ask for permission.
    private func enable() async {
        let center = UNUserNotificationCenter.current()
        // Whatever arrived while it was closed is in the list now.
        center.removeAllDeliveredNotifications()
        guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }
    private func count(_ pending: [Decision]) {
        guard badge != pending.count else { return }
        badge = pending.count
        UNUserNotificationCenter.current().setBadgeCount(pending.count)
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        // Apple keeps development builds on a separate service.
        #if DEBUG
        let sandbox = true
        #else
        let sandbox = false
        #endif
        Task { await model.registerPush(token.map { String(format: "%02x", $0) }.joined(), sandbox: sandbox) }
    }
    nonisolated static func content(for items: [Decision], sound: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        if items.count == 1, let item = items.first {
            content.title = item.title; content.subtitle = item.source; content.body = item.detail ?? ""
        } else {
            content.title = L10n.format("%lld preguntas te esperan", items.count); content.body = items.prefix(3).map(\.title).joined(separator: "\n")
        }
        if sound { content.sound = .default }
        return content
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // While connected the same thing arrives from the Mac with its text. Without `.list`, that text never
        // stays in Notification Center or on the lock screen.
        if notification.request.trigger is UNPushNotificationTrigger, await model.hostAvailable { return [] }
        // The list on screen already shows it.
        return await model.showsDecisions ? .sound : [.banner, .sound]
    }
    // Not the async form: UIKit stops the app when that one finishes outside the main thread.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        Task { @MainActor in model.showsDecisions = true; done() }
    }
}
