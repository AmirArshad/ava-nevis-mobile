#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// What the Lock Screen and Dynamic Island show while a recording runs. The
/// same honesty rule as the Record screen applies: it never looks live unless
/// audio is arriving.
public struct RecordingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: RecorderPhase
        /// False when the microphone is open but nothing arrives.
        public var audioArriving: Bool
        /// Audio captured when this state was sent.
        public var capturedDuration: TimeInterval
        /// When this state was sent. While `phase` is `recording` and audio
        /// arrives, the timer counts on from here; otherwise it stands still.
        public var sentAt: Date
        /// Recent level, 0...1, for a small meter.
        public var level: Double

        public init(phase: RecorderPhase, audioArriving: Bool, capturedDuration: TimeInterval, sentAt: Date, level: Double) {
            self.phase = phase
            self.audioArriving = audioArriving
            self.capturedDuration = capturedDuration
            self.sentAt = sentAt
            self.level = level
        }

        /// The moment a running timer counts from, so the system can draw it
        /// without the app sending a state every second.
        public var timerStart: Date { sentAt.addingTimeInterval(-capturedDuration) }

        public var isLive: Bool { phase == .recording && audioArriving }
    }

    public var sessionID: String
    public var startedAt: Date

    public init(sessionID: String, startedAt: Date) {
        self.sessionID = sessionID
        self.startedAt = startedAt
    }
}
#endif
