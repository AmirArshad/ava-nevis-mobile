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

    // MARK: - What runs

    static var loadingModel: String { String(localized: "Loading model") }
    static var saving: String { String(localized: "Saving") }
    static var pausing: String { String(localized: "Pausing") }
    static var downloading: String { String(localized: "Downloading") }
    static var verifying: String { String(localized: "Verifying download") }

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
        case .needs(.speakers): String(localized: "Waiting for speakers")
        case .needs(.summary), .turn: isNext ? String(localized: "Waiting · Next") : String(localized: "Waiting")
        case .checkingModel: String(localized: "Checking model files")
        case .needsModel: String(localized: "Waiting for model setup")
        case .lowPower: lowPowerPaused
        case .leftApp: String(localized: "Paused when you left AvaNevis")
        case .endedBySystem: String(localized: "Paused by the system")
        }
    }

    static var lowPowerPaused: String { String(localized: "Paused in Low Power Mode") }

    static func download(_ wait: ModelWaitReason) -> String {
        switch wait {
        case .waitingForWiFi: String(localized: "Waiting for Wi-Fi")
        case .waitingForConnection: String(localized: "Waiting for a connection")
        }
    }

    // MARK: - Counts in the row

    static func waitingCount(_ count: Int) -> String { String(localized: "\(count) waiting") }
    static func pausedCount(_ count: Int) -> String { String(localized: "\(count) paused") }
    static func failedCount(_ count: Int) -> String { String(localized: "\(count) failed") }
    static func remainingCount(_ count: Int) -> String { String(localized: "\(count) remaining") }
    static func downloadCount(_ count: Int) -> String { String(localized: "\(count) downloads") }
}
