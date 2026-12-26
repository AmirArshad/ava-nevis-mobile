import AVCore
import Foundation

/// Something the user has to know about a running recording, most important
/// first. The screen has one status line, so only the first one speaks.
///
/// Missing audio comes before everything: nothing is being recorded. A failed
/// write comes next, then storage. `writeFailed` and `liveEncodingFailed` stay set
/// until the recording ends, so they must never hide what is happening now.
enum RecordConcern: Int, CaseIterable, Comparable {
    case interrupted
    /// The storage is not taking audio. It comes before "no audio": the
    /// microphone is fine, so the advice must not be to check it.
    case storageSlow
    case noAudio
    case writeFailed
    case storageCritical
    case storageLow
    case liveEncodingFailed

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The most important concern of an open recording.
    static func first(in status: RecorderStatus) -> RecordConcern? {
        switch status.phase {
        case .interrupted:
            return .interrupted
        case .recording where status.warnings.contains(.storageSlow),
             .paused where status.warnings.contains(.storageSlow):
            return .storageSlow
        case .recording where !status.audioArriving || status.warnings.contains(.noAudioArriving):
            return .noAudio
        case .recording, .paused:
            return status.warnings.compactMap { warning in
                switch warning {
                case .writeFailed: .writeFailed
                case .storageCritical: .storageCritical
                case .storageLow: .storageLow
                case .liveEncodingFailed: .liveEncodingFailed
                case .noAudioArriving, .storageSlow: nil
                }
            }.min()
        case .idle, .starting, .stopping, .cancelling:
            return nil
        }
    }
}

/// What the Record screen shows for a recorder status, and nothing else decides it.
struct RecordDisplay: Equatable {
    struct Line: Equatable {
        var text: String
        var detail: String?
        var tone: StatusLine.Tone
        /// Without one, a neutral line is words alone. The other tones have their own.
        var symbol: String?
    }

    enum Controls: Equatable {
        /// The Start button.
        case start
        /// The microphone is opening; only Cancel.
        case starting
        /// Pause, Stop, Mark, More.
        case session
        /// Saving or deleting; nothing can be pressed.
        case finishing
    }

    var waveform: LiveWaveform.State
    var line: Line
    var controls: Controls
    var concern: RecordConcern?

    init(status: RecorderStatus, device: String) {
        waveform = LiveWaveform.State(status: status)
        concern = RecordConcern.first(in: status)
        switch status.phase {
        case .idle:
            controls = .start
            line = Line(text: String(localized: "Ready to record"), tone: .neutral)
        case .starting:
            controls = .starting
            line = Line(
                text: String(localized: "Starting"),
                detail: String(localized: "Opening the microphone. Not recording yet."),
                tone: .neutral, symbol: "hourglass"
            )
        case .recording, .paused, .interrupted:
            controls = .session
            line = Self.sessionLine(status, concern, device: device)
        case .stopping:
            controls = .finishing
            line = Line(
                text: String(localized: "Saving"),
                detail: String(localized: "Saving to this \(device)."),
                tone: .neutral, symbol: "hourglass"
            )
        case .cancelling:
            controls = .finishing
            line = Line(text: String(localized: "Discarding recording"), tone: .neutral, symbol: "trash")
        }
    }

    private static func sessionLine(_ status: RecorderStatus, _ concern: RecordConcern?, device: String) -> Line {
        let paused = status.phase == .paused
        switch concern {
        case .interrupted:
            return Line(
                text: String(localized: "Interrupted"),
                detail: String(localized: "Paused by the system. Resumes when the microphone is free; the gap is marked."),
                tone: .warning
            )
        case .noAudio:
            // Without the watchdog's warning the microphone has only just opened.
            guard status.warnings.contains(.noAudioArriving) else {
                return Line(
                    text: String(localized: "Waiting for audio"),
                    detail: String(localized: "The recording is open, but no audio is arriving yet."),
                    tone: .warning
                )
            }
            return Line(
                text: String(localized: "No audio arriving"),
                detail: String(localized: "Nothing is being recorded. Check the microphone."),
                tone: .warning
            )
        case .storageSlow:
            return Line(
                text: String(localized: "Storage is not keeping up"),
                detail: String(localized: "This \(device) is writing too slowly. Audio is held in memory and some may be lost; any lost part is marked as a gap."),
                tone: .warning
            )
        case .writeFailed:
            return Line(
                text: paused ? String(localized: "Paused, and writing audio failed") : String(localized: "Recording, but writing audio failed"),
                detail: String(localized: "This \(device)’s storage refused a write. Audio shown on the timer is stored. Stop soon to save it."),
                tone: .warning
            )
        case .storageCritical:
            return Line(
                text: paused ? String(localized: "Paused, storage is almost full") : String(localized: "Recording, storage is almost full"),
                detail: String(localized: "Ends early if storage runs out. Audio so far stays on this \(device)."),
                tone: .warning
            )
        case .storageLow:
            return Line(
                text: paused ? String(localized: "Paused, storage is low") : String(localized: "Recording, storage is low"),
                detail: String(localized: "The audio so far is stored on this \(device)."),
                tone: .warning
            )
        case .liveEncodingFailed:
            var line = plainLine(paused)
            line.detail = String(localized: "No audio lost; saving will take longer when you stop.")
            return line
        case nil:
            return plainLine(paused)
        }
    }

    private static func plainLine(_ paused: Bool) -> Line {
        paused
            ? Line(
                text: String(localized: "Paused"), detail: String(localized: "Nothing is being recorded."),
                tone: .neutral, symbol: "pause.circle"
            )
            : Line(text: String(localized: "Recording"), tone: .recording)
    }
}
