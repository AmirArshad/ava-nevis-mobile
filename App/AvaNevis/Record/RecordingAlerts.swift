import AVCore
import UIKit
import UserNotifications

/// Posts local notifications about a recording. It never asks for permission: the
/// Record screen offers that after a recording was saved, on the user's tap.
struct RecordingNotifier: Sendable {
    struct Alert: Equatable, Sendable {
        var title: String
        var body: String
    }

    var post: @Sendable (Alert) async -> Void

    static let live = RecordingNotifier { alert in
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        // One identifier: "continues" replaces "interrupted" instead of leaving a
        // notification that is no longer true.
        let request = UNNotificationRequest(identifier: "recording-state", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// - Parameter recordingTitle: `nil` when unknown or when app lock hides it.
    static func alert(for event: RecorderEvent, recordingTitle: String?, isRecoverable: Bool, device: String) -> Alert {
        switch event {
        case .interrupted:
            Alert(
                title: String(localized: "Recording interrupted"),
                body: String(localized: "Nothing is being recorded. It continues when the microphone is free again. If it does not, open AvaNevis.")
            )
        case .resumedAfterInterruption(let gap):
            Alert(
                title: String(localized: "Recording continues"),
                body: String(localized: "A gap of \(RecordWording.length(gap)) is marked.")
            )
        case .endedEarly(let recording):
            Alert(
                title: String(localized: "Recording ended early and was saved"),
                body: [
                    recordingTitle.map { String(localized: "“\($0)”.") },
                    RecordWording.endedEarly(recording.endReason, device: device),
                    String(localized: "\(RecordWording.length(recording.duration)) of audio is on this \(device)."),
                ].compactMap { $0 }.joined(separator: " ")
            )
        case .endedEarlyUnsaved(_, let reason):
            Alert(
                title: String(localized: "Recording ended early and was not saved"),
                body: [
                    RecordWording.endedEarly(reason, device: device),
                    isRecoverable
                        ? String(localized: "The audio so far is on this \(device). Open AvaNevis to recover it.")
                        : String(localized: "No audio that can be recovered was found."),
                ].compactMap { $0 }.joined(separator: " ")
            )
        }
    }
}

/// Follows the recorder for as long as the app runs, whatever screen is open: tells
/// the user what happened while the app was not active, and queues the transcription
/// of a recording that ended by itself. The app makes one and calls `start()`.
@MainActor
final class RecordingAlerts {
    private let services: AppServices
    private let preferences: AppPreferences
    private let notifier: RecordingNotifier
    private let isAppActive: @MainActor () -> Bool
    private var follower: Task<Void, Never>?

    init(
        services: AppServices,
        preferences: AppPreferences,
        notifier: RecordingNotifier = .live,
        isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    ) {
        self.services = services
        self.preferences = preferences
        self.notifier = notifier
        self.isAppActive = isAppActive
    }

    isolated deinit { follower?.cancel() }

    func start() {
        guard follower == nil else { return }
        follower = Task { [weak self, recorder = services.recorder] in
            for await event in await recorder.eventStream() {
                guard let self else { return }
                // Without audio the system suspends the app soon.
                let time = UIApplication.shared.beginBackgroundTask(withName: "Recording event")
                await self.handle(event)
                UIApplication.shared.endBackgroundTask(time)
            }
        }
    }

    func handle(_ event: RecorderEvent) async {
        let mustNotify = !isAppActive()
        var title: String?
        var isRecoverable = false
        switch event {
        case .endedEarly(let recording):
            if !preferences.appLockEnabled {
                title = (try? await services.library.recording(recording.recordingID))?.title
            }
        case .endedEarlyUnsaved(let id, _):
            isRecoverable = await services.recorder.recoverableCaptures().contains { $0.id == id }
        case .interrupted, .resumedAfterInterruption:
            break
        }
        if mustNotify {
            await notifier.post(RecordingNotifier.alert(
                for: event, recordingTitle: title, isRecoverable: isRecoverable, device: RecordWording.device
            ))
        }
        if case .endedEarly(let recording) = event {
            _ = await TranscriptionHandoff(library: services.library, transcription: services.transcription)
                .run(recording.recordingID)
        }
    }
}
