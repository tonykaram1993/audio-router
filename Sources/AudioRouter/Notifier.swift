import Foundation
import UserNotifications

/// Tells through a notification that the microphone is at its limit.
@MainActor
final class Notifier: NSObject, ObservableObject {
    @Published private(set) var problem: String?

    /// Notifications need an app bundle, which `swift run` does not have.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    func start() { center?.delegate = self }

    /// Asks for the permission the first time.
    func check() {
        guard let center else { return }
        Task {
            do {
                let isAllowed = try await center.requestAuthorization(options: [.alert])
                problem = isAllowed ? nil : "Turn on notifications for Audio Router in System Settings, under Notifications."
            } catch {
                problem = "macOS does not allow notifications: \(error.localizedDescription)"
            }
        }
    }

    func microphoneIsMaxed(_ name: String) {
        let content = UNMutableNotificationContent()
        content.title = "Your microphone is too loud"
        content.body = "\(name) is at its limit, so you sound distorted. Turn it down."
        // The same identifier replaces the last one, so that they don't pile up.
        center?.add(UNNotificationRequest(identifier: "microphone-maxed", content: content, trigger: nil))
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    /// Shows it also while a window of this app is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
