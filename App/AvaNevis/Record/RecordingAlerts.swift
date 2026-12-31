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

    private static func left(_ audio: UnsavedAudio, device: String) -> String {
        switch audio {
        case .recoverable: String(localized: "The audio so far is on this \(device). Open AvaNevis to recover it.")
        case .notChecked: RecordWording.audioNotChecked
        case .none: String(localized: "No recoverable audio was found.")
        }
    }

    /// Never names the recording: a notification is on the lock screen for everybody.
    /// `nil` when there is nothing to say.
    static func alert(for event: RecorderEvent, audio: UnsavedAudio, device: String) -> Alert? {
        switch event {
        case .interrupted:
            Alert(
                title: String(localized: "Recording interrupted"),
                body: String(localized: "Not recording. Resumes when the microphone is free. If not, open AvaNevis.")
            )
        case .resumedAfterInterruption(let gap):
            Alert(
                title: String(localized: "Recording continues"),
                body: String(localized: "A gap of \(RecordWording.length(gap)) is marked.")
            )
        case .interruptionEndedByPause, .discarded:
            nil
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
                    left(audio, device: device),
                ].compactMap { $0 }.joined(separator: " ")
            )
        }
    }
}

/// What is left of a recording that could not be saved.
enum UnsavedAudio {
    case recoverable
    /// It is there, and the storage or the library cannot say more right now.
    case notChecked
    case none
}

extension Recorder {
    func unsavedAudio(of id: CaptureSessionID) async -> UnsavedAudio {
        let kept = await keptCaptures()
        guard let capture = kept.captures.first(where: { $0.id == id }) else { return kept.isComplete ? .none : .notChecked }
        if capture.canRecover { return .recoverable }
        return capture.condition == .noAudioFound ? .none : .notChecked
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
    /// The last notification posted says that the recording is interrupted. The next event
    /// makes that untrue, whether it has a notification of its own or not.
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

    isolated deinit { follower?.cancel() }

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
    }

    func handle(_ event: RecorderEvent) async {
        // About an earlier recording, not the one that may be interrupted now.
        if case .discarded = event { return }
        let mustNotify = !isAppActive()
        var audio = UnsavedAudio.none
        if case .endedEarlyUnsaved(let id, _, _) = event {
            audio = await services.recorder.unsavedAudio(of: id)
        }
        if mustNotify, let alert = RecordingNotifier.alert(for: event, audio: audio, device: RecordWording.device) {
            saysInterrupted = event == .interrupted
            await notifier.post(alert)
        } else if saysInterrupted, event != .interrupted {
            saysInterrupted = false
            notifier.withdraw()
        }
        if case .endedEarly(let recording) = event {
            _ = await TranscriptionHandoff(library: services.library, transcription: services.transcription)
                .run(recording.recordingID, origin: .automatic)
        }
    }
}
