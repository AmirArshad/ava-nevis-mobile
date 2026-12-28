import AVCore
import Foundation

extension RecordingActivityState {
    /// The state to show for a snapshot of the recorder.
    ///
    /// - Parameter levels: used only when the result is live.
    public init(status: RecorderStatus, levels: [Double] = [], at now: Date) {
        self.init(
            phase: status.phase,
            audioArriving: status.audioArriving,
            capturedDuration: status.capturedDuration,
            sentAt: now,
            warning: Self.shownWarning(status)
        )
        if isLive { self.levels = levels }
    }

    /// The last state of a display whose recording is over.
    public init(outcome: Outcome, duration: TimeInterval, at now: Date) {
        self.init(phase: .idle, audioArriving: false, capturedDuration: duration, sentAt: now, outcome: outcome)
    }

    /// The order of the Record screen (`RecordConcern`): what is happening now comes
    /// first, and `writeFailed` stays set until the recording ends. `liveEncodingFailed`
    /// is left out: the raw audio goes on and there is nothing for the user to do.
    private static func shownWarning(_ status: RecorderStatus) -> RecorderWarning? {
        guard [.recording, .paused, .interrupted].contains(status.phase) else { return nil }
        let order: [RecorderWarning] = [.storageSlow, .noAudioArriving, .writeFailed, .storageCritical, .storageLow]
        return order.first(where: status.warnings.contains)
    }

    /// The same apart from time and level: no reason for an update before the next
    /// regular one.
    public func showsSame(as other: RecordingActivityState) -> Bool {
        phase == other.phase && isLive == other.isLive && warning == other.warning && outcome == other.outcome
    }
}

/// Turns the recorder's fast level readings into the few bars a Live Activity shows.
public struct LevelHistory: Sendable {
    public static let barCount = 16
    /// At about 20 readings per second, the bars cover the time between two updates.
    private static let readingsPerBar = 6

    private var bars: [Double] = []
    private var pending: [Double] = []

    public init() {}

    /// The same bars as appending every level the recorder has sent since it had sent
    /// `begin` of them, for a reader that looks only now and then. The recorder keeps
    /// enough levels for all bars.
    public init(_ recent: RecentAudioLevels, after begin: Int) {
        let sent = max(0, recent.total - begin)
        let levels = recent.levels.suffix(sent)
        // Where the oldest level is gone, begin with the next whole bar.
        let missing = sent - levels.count
        for level in levels.dropFirst((Self.readingsPerBar - missing % Self.readingsPerBar) % Self.readingsPerBar) { append(level) }
    }

    public mutating func append(_ level: AudioLevel) {
        let peak = level.peak.isFinite ? min(1, max(0, Double(level.peak))) : 0
        pending.append(peak)
        guard pending.count == Self.readingsPerBar else { return }
        // Two decimals: the state travels as JSON and may not exceed 4 KB.
        bars.append(((pending.max() ?? 0) * 100).rounded() / 100)
        pending.removeAll()
        if bars.count > Self.barCount { bars.removeFirst() }
    }

    /// Oldest first.
    public var levels: [Double] { bars }
}

/// Everything the Live Activity says, in words. The views only lay it out.
public struct RecordingActivityDisplay: Equatable, Sendable {
    public enum Tone: Hashable, Sendable { case recording, neutral, warning, success }
    public enum Timer: Hashable, Sendable {
        /// Counted by the system.
        case running(ClosedRange<Date>)
        case still(TimeInterval)
        case none
    }
    public enum Control: Hashable, Sendable { case pause, resume, stop }

    public var symbol: String
    public var tone: Tone
    public var title: LocalizedStringResource
    public var detail: LocalizedStringResource?
    public var timer: Timer
    public var controls: [Control]
    /// Empty unless live.
    public var levels: [Double]
    public var isLive: Bool { if case .running = timer { true } else { false } }

    private init(
        _ symbol: String, _ tone: Tone, _ title: LocalizedStringResource, _ detail: LocalizedStringResource? = nil,
        timer: Timer = .none, controls: [Control] = [], levels: [Double] = []
    ) {
        self.symbol = symbol
        self.tone = tone
        self.title = title
        self.detail = detail
        self.timer = timer
        self.controls = controls
        self.levels = levels
    }

    /// - Parameter isStale: the system's word that the state has outlived its stale date.
    public init(_ state: RecordingActivityState, isStale: Bool) {
        let still = Timer.still(state.capturedDuration)
        if let outcome = state.outcome {
            self = switch outcome {
            case .saved: Self("checkmark.circle.fill", .success, "Saved", timer: still)
            case .endedEarlySaved:
                Self("checkmark.circle.fill", .success, "Ended early, saved", timer: still)
            case .endedEarlyKept:
                Self("exclamationmark.triangle.fill", .warning, "Ended early, kept for recovery",
                     "Open AvaNevis to recover it.", timer: still)
            case .notSavedKept:
                Self("exclamationmark.triangle.fill", .warning, "Not saved, kept for recovery",
                     "Open AvaNevis to recover it.", timer: still)
            case .ended: Self("info.circle", .neutral, "Recording ended", "Open AvaNevis to check it.")
            case .cutOff:
                Self("exclamationmark.triangle.fill", .warning, "AvaNevis was closed while a recording was open",
                     "Open it to check your recording.")
            case .continuesInApp:
                Self("info.circle", .neutral, "Open AvaNevis to see your recording",
                     "The system shows a recording here for 8 hours at most.")
            }
            return
        }
        if isStale {
            self = Self("exclamationmark.triangle.fill", .warning, "AvaNevis is not running",
                        "Open it to check your recording.")
            return
        }
        self = switch state.phase {
        case .recording where state.warning == .storageSlow, .paused where state.warning == .storageSlow:
            Self("exclamationmark.triangle.fill", .warning, "Storage is not keeping up",
                 "Audio is held in memory and some may be lost.",
                 timer: still, controls: [state.phase == .paused ? .resume : .pause, .stop])
        case .recording where !state.audioArriving || state.warning == .noAudioArriving:
            Self("mic.slash.fill", .warning, "No audio arriving", "Nothing is being recorded.",
                 timer: still, controls: [.pause, .stop])
        case .recording where state.warning == .writeFailed:
            Self("exclamationmark.triangle.fill", .warning, "Audio cannot be written", "Open AvaNevis.",
                 timer: still, controls: [.stop])
        case .recording:
            Self("record.circle.fill", .recording, "Recording", Self.storageNote(state.warning),
                 timer: .running(state.timerRange), controls: [.pause, .stop], levels: state.levels)
        case .paused where state.warning == .writeFailed:
            Self("exclamationmark.triangle.fill", .warning, "Audio cannot be written", "Paused. Open AvaNevis.",
                 timer: still, controls: [.resume, .stop])
        case .paused: Self("pause.fill", .neutral, "Paused", timer: still, controls: [.resume, .stop])
        case .interrupted:
            Self("phone.down.fill", .warning, "Interrupted", "Nothing is being recorded.",
                 timer: still, controls: [.resume, .stop])
        case .stopping: Self("square.and.arrow.down", .neutral, "Saving", timer: still)
        case .starting: Self("mic", .neutral, "Starting")
        case .cancelling: Self("trash", .neutral, "Discarding")
        case .idle: Self("info.circle", .neutral, "Not recording")
        }
    }

    private static func storageNote(_ warning: RecorderWarning?) -> LocalizedStringResource? {
        switch warning {
        case .storageCritical: "Storage is almost full."
        case .storageLow: "Storage is running low."
        default: nil
        }
    }
}
