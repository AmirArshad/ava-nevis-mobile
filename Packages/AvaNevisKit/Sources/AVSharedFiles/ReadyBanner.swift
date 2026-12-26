import AVCore
import UserNotifications

/// The notification that a shared file is ready. The share sheet posts it, because an extension
/// may not open its app, and a tap on it brings the person to the file.
///
/// It never names the file: it can appear on a locked screen.
public enum ReadyBanner {
    /// One for all files: the latest takes the place of the one before it.
    private static let identifier = "shared-file"
    private static let fileKey = "sharedFile"

    /// Returns whether the person can see it. Never asks for the permission.
    public static func post(title: String, body: String, for id: ImportID) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else { return false }
        do {
            try await center.add(request(title: title, body: body, for: id))
            return true
        } catch {
            return false
        }
    }

    static func request(title: String, body: String, for id: ImportID) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = [fileKey: id.rawValue]
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    /// The file a notification is about, or `nil` when it is another kind of notification.
    public static func file(of request: UNNotificationRequest) -> ImportID? {
        guard request.identifier == identifier else { return nil }
        return (request.content.userInfo[fileKey] as? String).map { ImportID(rawValue: $0) }
    }

    /// The app is open and shows the file itself.
    public static func remove() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}
