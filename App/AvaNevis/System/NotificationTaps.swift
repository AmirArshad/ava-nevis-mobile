import AVCore
import AVSharedFiles
import UserNotifications

/// Hears of a tap on a notification: that a shared file is ready, or one about model work and
/// downloads. It must be in place before the app has finished launching, or the tap that launched
/// it is lost.
///
/// Notifications stay silent while the app is open, as they are without a delegate.
final class NotificationTaps: NSObject, UNUserNotificationCenterDelegate {
    private let onTap: @MainActor (ImportID) -> Void
    private let onRoute: @MainActor (NotificationDestination) -> Void

    init(
        onTap: @escaping @MainActor (ImportID) -> Void,
        onRoute: @escaping @MainActor (NotificationDestination) -> Void = { _ in }
    ) {
        self.onTap = onTap
        self.onRoute = onRoute
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        answer(
            action: response.actionIdentifier, file: ReadyBanner.file(of: request),
            destination: ModelAlert.destination(of: request), completion: completionHandler
        )
    }

    /// Calls `completion` once, on the main thread, and only after a tap on the notification has
    /// been passed on: the system may put the app to sleep as soon as it is called.
    func answer(action: String, file: ImportID?, destination: NotificationDestination? = nil, completion: @escaping () -> Void) {
        // The system hands the handler over to be called, from whichever thread.
        nonisolated(unsafe) let completion = completion
        Task { @MainActor [onTap, onRoute] in
            if action == UNNotificationDefaultActionIdentifier {
                if let file { onTap(file) }
                if let destination { onRoute(destination) }
            }
            completion()
        }
    }
}
