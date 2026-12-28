import Foundation

/// What the Lock Screen and Dynamic Island show while a recording runs. The
/// same honesty rule as the Record screen applies: it never looks live unless
/// audio is arriving.
///
/// It holds no title and nothing that was said, so it is safe to show with app
/// lock on. Keep it that way.
public struct RecordingActivityState: Codable, Hashable, Sendable {
    /// How the recording left the screen. `nil` while it is open.
    public enum Outcome: String, Codable, Sendable {
        /// The user stopped it and it is in the library.
        case saved
        /// It ended without the user and is in the library.
        case endedEarlySaved
        /// It ended without the user and waits for recovery.
        case endedEarlyKept
        /// Stop could not save it. It waits for recovery.
        case notSavedKept
        /// It ended, and what became of it is not known here.
        case ended
        /// AvaNevis was closed or crashed during the recording.
        case cutOff
        /// The recording goes on, but the system's time limit for this display is over.
        case continuesInApp
    }

    public var phase: RecorderPhase
    /// False when the microphone is open but nothing arrives.
    public var audioArriving: Bool
    /// Audio captured when this state was sent.
    public var capturedDuration: TimeInterval
    /// When this state was sent. While the state is live, the timer counts on
    /// from here; otherwise it stands still.
    public var sentAt: Date
    /// The warning that matters most now, of those that change what the user should know.
    public var warning: RecorderWarning?
    /// Recent levels of real incoming audio, 0...1, oldest first. Empty unless live.
    public var levels: [Double]
    public var outcome: Outcome?

    public init(
        phase: RecorderPhase,
        audioArriving: Bool,
        capturedDuration: TimeInterval,
        sentAt: Date,
        warning: RecorderWarning? = nil,
        levels: [Double] = [],
        outcome: Outcome? = nil
    ) {
        self.phase = phase
        self.audioArriving = audioArriving
        self.capturedDuration = capturedDuration
        self.sentAt = sentAt
        self.warning = warning
        self.levels = levels
        self.outcome = outcome
    }

    /// Audio is being recorded as far as this state knows. Nothing else may look live.
    public var isLive: Bool {
        phase == .recording && audioArriving && outcome == nil
            && ![.writeFailed, .storageSlow, .noAudioArriving].contains(warning)
    }

    /// How long a live state may be believed without a new one. The app renews it
    /// far more often; when it does not, it is no longer running.
    public static let trustedFor: TimeInterval = 60

    /// When the state stops being true by itself. `nil` for states that claim no
    /// activity: a paused app may be suspended by the system, and "Paused" stays true.
    public var staleDate: Date? {
        guard outcome == nil else { return nil }
        return switch phase {
        case .paused, .interrupted, .idle: nil
        case .starting, .recording, .stopping, .cancelling: sentAt.addingTimeInterval(Self.trustedFor)
        }
    }

    /// The range of a running timer, so that the system can draw it without a new
    /// state every second. It ends with the state's own trust: a timer whose app
    /// has died stops counting by itself.
    public var timerRange: ClosedRange<Date> {
        let start = sentAt.addingTimeInterval(-max(0, capturedDuration))
        return start...sentAt.addingTimeInterval(Self.trustedFor)
    }
}

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

public struct RecordingActivityAttributes: ActivityAttributes {
    public typealias ContentState = RecordingActivityState

    public var sessionID: String
    public var startedAt: Date

    public init(sessionID: String, startedAt: Date) {
        self.sessionID = sessionID
        self.startedAt = startedAt
    }
}
#endif
