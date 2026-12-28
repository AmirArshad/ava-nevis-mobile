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
    /// Takes back what was posted last, also while it is still on its way.
    var withdraw: @Sendable () -> Void = {}

    // One identifier: "continues" replaces "interrupted" instead of leaving a
    // notification that is no longer true.
    private static let identifier = "recording-state"

    static let live = RecordingNotifier(post: { alert in
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }, withdraw: {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    })

    /// Never names the recording: a notification is on the lock screen for everybody.
    static func alert(for event: RecorderEvent, isRecoverable: Bool, device: String) -> Alert {
        switch event {
        case .interrupted:
            Alert(
                title: String(localized: "Recording interrupted"),
                body: String(localized: "Nothing is being recorded. It resumes when the microphone is free. If it doesn’t, open AvaNevis.")
            )
        case .resumedAfterInterruption(let gap):
            Alert(
                title: String(localized: "Recording continues"),
                body: String(localized: "A gap of \(RecordWording.length(gap)) is marked.")
            )
        case .endedEarly(let recording):
            Alert(
                title: String(localized: "Recording ended early and was saved"),
                body: RecordWording.endedEarly(recording.endReason, device: device) ?? ""
            )
        case .endedEarlyUnsaved(_, let reason, _):
            Alert(
                title: String(localized: "Recording ended early and was not saved"),
                body: [
                    RecordWording.endedEarly(reason, device: device),
                    isRecoverable
                        ? String(localized: "The audio so far is on this \(device). Open AvaNevis to recover it.")
                        : String(localized: "No recoverable audio was found."),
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
    private let notifier: RecordingNotifier
    private let isAppActive: @MainActor () -> Bool
    private var follower: Task<Void, Never>?
    private var pauseFollower: Task<Void, Never>?
    /// The last notification posted says that the recording is interrupted.
    private var saysInterrupted = false

    init(
        services: AppServices,
        notifier: RecordingNotifier = .live,
        isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    ) {
        self.services = services
        self.notifier = notifier
        self.isAppActive = isAppActive
    }

    isolated deinit {
        follower?.cancel()
        pauseFollower?.cancel()
    }

    func start() {
        guard follower == nil else { return }
        follower = Task { [weak self, recorder = services.recorder] in
            for await event in await recorder.eventStream() {
                guard let self else { return }
                // Without audio the system suspends the app soon.
                let time = BackgroundTime("Recording event")
                await self.handle(event)
                time.end()
            }
        }
        // A pause by the user ends an interruption without an event, and "it resumes when
        // the microphone is free" is no longer true.
        pauseFollower = Task { [weak self, recorder = services.recorder] in
            for await status in await recorder.statusStream() where status.phase == .paused {
                guard let self else { return }
                guard self.saysInterrupted else { continue }
                self.saysInterrupted = false
                self.notifier.withdraw()
            }
        }
    }

    func handle(_ event: RecorderEvent) async {
        let mustNotify = !isAppActive()
        var isRecoverable = false
        if case .endedEarlyUnsaved(let id, _, _) = event {
            isRecoverable = await services.recorder.recoverableCaptures().contains { $0.id == id }
        }
        if mustNotify {
            saysInterrupted = event == .interrupted
            await notifier.post(RecordingNotifier.alert(for: event, isRecoverable: isRecoverable, device: RecordWording.device))
            // The user may have paused before this was out.
            if event == .interrupted, await services.recorder.status().phase == .paused { notifier.withdraw() }
        }
        if case .endedEarly(let recording) = event {
            _ = await TranscriptionHandoff(library: services.library, transcription: services.transcription)
                .run(recording.recordingID)
        }
    }
}
