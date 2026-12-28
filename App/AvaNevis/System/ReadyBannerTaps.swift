import AVCore
import AVSharedFiles
import UserNotifications

/// Hears of a tap on the notification that a shared file is ready. It must be in place before
/// the app has finished launching, or the tap that launched it is lost.
///
/// Notifications stay silent while the app is open, as they are without a delegate.
final class ReadyBannerTaps: NSObject, UNUserNotificationCenterDelegate {
    private let onTap: @MainActor (ImportID) -> Void

    init(onTap: @escaping @MainActor (ImportID) -> Void) { self.onTap = onTap }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        answer(
            action: response.actionIdentifier, file: ReadyBanner.file(of: response.notification.request),
            completion: completionHandler
        )
    }

    /// Calls `completion` once, on the main thread, and only after a tap on the banner has been
    /// passed on: the system may put the app to sleep as soon as it is called.
    func answer(action: String, file: ImportID?, completion: @escaping () -> Void) {
        // The system hands the handler over to be called, from whichever thread.
        nonisolated(unsafe) let completion = completion
        Task { @MainActor [onTap] in
            if action == UNNotificationDefaultActionIdentifier, let file { onTap(file) }
            completion()
        }
    }
}
