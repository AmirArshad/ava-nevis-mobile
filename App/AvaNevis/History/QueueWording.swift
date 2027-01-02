import AVCore
import Foundation

/// The words of the queue, in Library's row and on its page. Kept together for the copy pass.
///
/// Nothing here promises work after the app is left, and nothing says that something runs
/// which the snapshot does not say is running.
enum QueueWording {
    static var title: String { String(localized: "Queue") }

    static func percent(_ fraction: Double) -> String { fraction.formatted(.percent.precision(.fractionLength(0))) }

    static func joined(_ parts: [String]) -> String { parts.joined(separator: " · ") }
    static func parts(of text: String) -> [String] { text.components(separatedBy: " · ") }

    // MARK: - What runs

    static var loadingModel: String { String(localized: "Loading model · slower the first time") }
    static var saving: String { String(localized: "Saving") }
    static var pausing: String { String(localized: "Pausing") }
    static var downloading: String { String(localized: "Downloading") }
    static var verifying: String { String(localized: "Checking download…") }

    static func running(_ kind: WorkKind) -> String {
        switch kind {
        case .transcription: String(localized: "Transcribing")
        case .speakers: String(localized: "Finding speakers")
        case .summary: String(localized: "Making summary")
        }
    }

    // MARK: - Why it waits

    static func waiting(_ wait: WorkWait, isNext: Bool, device: String) -> String {
        switch wait {
        case .recording: String(localized: "Waiting for the recording to finish")
        case .tooHot: String(localized: "Paused until this \(device) cools down")
        case .lowMemory: String(localized: "This \(device) is low on memory. Trying again shortly.")
        case .paused: String(localized: "Paused")
        case .needs(.transcription): String(localized: "Waiting for transcript")
        case .needs(.speakers): String(localized: "Waiting for speaker labels")
        case .needs(.summary), .turn: isNext ? String(localized: "Waiting · Next") : String(localized: "Waiting")
        case .checkingModel: String(localized: "Checking model files")
        case .needsModel: String(localized: "Set up model")
        case .lowPower: lowPowerPaused
        case .leftApp: String(localized: "Paused because you left AvaNevis")
        case .endedBySystem: String(localized: "Paused by the system")
        }
    }

    static var waitingForDownload: String { String(localized: "Waiting for download") }
    static var lowPowerPaused: String { String(localized: "Paused in Low Power Mode") }

    static func download(_ wait: ModelWaitReason) -> String {
        switch wait {
        case .waitingForWiFi: String(localized: "Waiting for Wi-Fi")
        case .waitingForConnection: String(localized: "Waiting for a connection")
        }
    }

    // MARK: - Counts in the row

    /// Recordings whose jobs stand in different places.
    static func recordingCount(_ count: Int) -> String { String(localized: "\(count) recordings") }
    static func failedCount(_ count: Int) -> String { String(localized: "\(count) failed") }
    static func remainingCount(_ count: Int) -> String { String(localized: "\(count) remaining") }
    static func downloadCount(_ count: Int) -> String { String(localized: "\(count) downloads") }

    // MARK: - The page

    static var needsAttention: String { String(localized: "Needs attention") }
    static var inProgress: String { String(localized: "In progress") }
    static var waitingSection: String { String(localized: "Waiting") }
    static var downloads: String { String(localized: "Downloads") }
    static var queuePaused: String { String(localized: "Queue paused") }
    static var nothing: String { String(localized: "Nothing in the queue") }
    static var unreadable: String { String(localized: "The list of tasks could not be read. Nothing was deleted.") }
    static var setAside: String { String(localized: "A saved task could not be read and was set aside.") }
    static var recording: String { String(localized: "Recording") }
    static var unexpected: String { String(localized: "That didn’t work.") }

    static func kind(_ kind: WorkKind) -> String {
        switch kind {
        case .transcription: String(localized: "Transcription")
        case .speakers: String(localized: "Speakers")
        case .summary: String(localized: "Summary")
        }
    }

    static var download: String { String(localized: "Download") }

    static func failed(_ kind: WorkKind) -> String {
        switch kind {
        case .transcription: String(localized: "Transcription failed")
        case .speakers: String(localized: "Finding speakers failed")
        case .summary: String(localized: "Summary failed")
        }
    }

    static var downloadFailed: String { String(localized: "Download failed") }

    static func progress(_ download: QueueDownload.State) -> String {
        switch download {
        case .waiting(let reason): QueueWording.download(reason)
        case .downloading(let received, let total, let fraction):
            if let total {
                joined([downloading, percent(fraction),
                        String(localized: "\(bytes(received)) of \(bytes(total))")])
            } else {
                joined([downloading, percent(fraction)])
            }
        case .verifying: verifying
        case .failed(let message): message
        }
    }

    private static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    static var pausesOnLeaving: String { String(localized: "Pauses when you leave AvaNevis.") }

    static func conditionTitle(_ condition: QueueCondition, device: String) -> String {
        switch condition {
        case .tooHot: String(localized: "This \(device) is too hot. Paused until it cools down.")
        case .pausedInLowPower: lowPowerPaused + "."
        case .lowPowerAhead: String(localized: "Low Power Mode is on. Work pauses when you leave AvaNevis.")
        }
    }

    static var continueAnyway: String { String(localized: "Continue anyway") }

    static func button(_ action: QueueAction) -> String {
        switch action {
        case .pause: String(localized: "Pause")
        case .resume: String(localized: "Resume")
        case .doNext: String(localized: "Do next")
        case .cancel: String(localized: "Cancel")
        case .retry: String(localized: "Try again")
        case .setUpModel: String(localized: "Set up model")
        case .dismiss: String(localized: "Dismiss")
        }
    }

    /// What VoiceOver calls a button: it names the kind and the recording or model.
    static func spoken(_ action: QueueAction, _ kind: String, _ name: String) -> String {
        "\(button(action)), \(kind), \(name)"
    }

    static var more: String { String(localized: "More") }
    static var inSettings: String { String(localized: "Set up the model in Settings.") }

    static func movedNext(_ kind: WorkKind, name: String) -> String {
        String(localized: "Runs next: \(self.kind(kind)), \(name)")
    }

    static var notSavedTitle: String { String(localized: "Nothing changed") }
    static var notSavedMessage: String { String(localized: "The change could not be saved. Check your free storage.") }

    // MARK: - Questions

    static func lost(_ kind: WorkKind, done: Double) -> String {
        kind == .summary
            ? String(localized: "The \(percent(done)) of the summary made so far will be lost.")
            : String(localized: "The \(percent(done)) transcribed so far will be lost.")
    }

    static var lostWork: String { String(localized: "The work done so far will be lost.") }
    static var lostSpeakers: String { String(localized: "All progress finding speakers will be lost.") }

    static func cancel(_ kind: WorkKind, lost: String) -> QueueAsk {
        let (title, confirm) = switch kind {
        case .transcription: (String(localized: "Cancel transcription?"), String(localized: "Cancel transcription"))
        case .speakers: (String(localized: "Cancel finding speakers?"), String(localized: "Cancel finding speakers"))
        case .summary: (String(localized: "Cancel summary?"), String(localized: "Cancel summary"))
        }
        return QueueAsk(title: title, message: lost, confirm: confirm, keep: keep, isDestructive: true)
    }

    static var cancelDownload: QueueAsk {
        QueueAsk(
            title: String(localized: "Cancel download?"),
            message: String(localized: "Files downloaded so far are kept."),
            confirm: String(localized: "Cancel download"), keep: String(localized: "Keep downloading"), isDestructive: false
        )
    }

    static var pauseQuestion: QueueAsk {
        QueueAsk(
            title: String(localized: "Pause finding speakers?"),
            message: String(localized: "Progress so far will be lost. It starts again when you resume."),
            confirm: String(localized: "Pause"), keep: String(localized: "Don’t pause"), isDestructive: true
        )
    }

    private static var keep: String { String(localized: "Don’t cancel") }
}
