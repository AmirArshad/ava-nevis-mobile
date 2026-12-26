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
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let id = ReadyBanner.file(of: response.notification.request) {
            let onTap = onTap
            Task { @MainActor in onTap(id) }
        }
        completionHandler()
    }
}
