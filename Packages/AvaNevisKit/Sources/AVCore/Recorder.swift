import Foundation

// The recorder as the rest of the app sees it. AVCapture implements `Recorder`.
// The rules behind these types are the recording rules of this app and the
// desktop's recording contract.

/// The states are the desktop's, plus `paused` and `interrupted` for the phone.
public enum RecorderPhase: String, Codable, Sendable {
    case idle
    case starting
    /// Audio is being captured and written.
    case recording
    /// The user paused. Nothing is captured.
    case paused
    /// The system took the audio away (a call, an alarm, another app). Nothing is
    /// captured. The recorder resumes when it can and marks the gap.
    case interrupted
    /// Stop was asked for; the file is being finished and saved.
    case stopping
    /// Discard was asked for; the capture is being removed.
    case cancelling
}

/// Why nothing was captured for a stretch of a recording.
public enum CaptureGapReason: String, Codable, Sendable {
    case userPause
    case interruption
    case routeChange
    case appRelaunch
    /// The storage did not keep up: audio was held in memory until there was no
    /// more room for it, and this much was dropped.
    case storageStall
    case unknown
}

/// A stretch of wall-clock time inside a recording with no audio. The saved
/// file does not contain silence for it: `position` is where the gap sits in
/// the saved audio, and `duration` is how long it lasted in real time.
///
/// A `duration` of 0 means "length not known", never "nothing is missing": raw
/// audio was lost together with the record of how much it was (reason `unknown`).
public struct CaptureGap: Hashable, Codable, Sendable {
    public var position: TimeInterval
    public var duration: TimeInterval
    public var reason: CaptureGapReason

    public init(position: TimeInterval, duration: TimeInterval, reason: CaptureGapReason) {
        self.position = position
        self.duration = duration
        self.reason = reason
    }
}

/// How a recording came to its end. Anything but `stopped` is shown to the user
/// as "ended early", never as a crash.
public enum CaptureEndReason: String, Codable, Sendable {
    /// The user pressed Stop.
    case stopped
    /// An interruption never ended and the user never returned.
    case interruptionNotResumed
    /// The microphone was lost and could not be reopened.
    case inputLost
    /// The storage ran out.
    case storageFull
    /// The capture was cut off (crash, forced quit, dead battery) and was
    /// recovered at a later launch.
    case recoveredAfterInterruption
}

public enum RecorderWarning: String, Codable, Sendable {
    /// The microphone is open but has delivered nothing for a while. Shown in
    /// the warning colour with words: the screen must never look like it is
    /// recording when no audio arrives.
    case noAudioArriving
    case storageLow
    case storageCritical
    /// Encoding during the recording failed. The raw capture goes on and the
    /// file is encoded at Stop.
    case liveEncodingFailed
    /// Writing audio to disk failed. The recording keeps what was committed.
    case writeFailed
    /// The storage is not keeping up; audio is being held in memory and may be
    /// lost. The write may still succeed, so this is not `writeFailed`. It goes
    /// away when writes flow again; what was dropped shows as a gap with reason
    /// `storageStall`.
    case storageSlow
}

/// How much recording time the free storage allows.
public struct StorageEstimate: Hashable, Codable, Sendable {
    public var freeBytes: Int64
    /// Recording time left at the capture's raw data rate, after the reserve.
    public var remainingRecordingTime: TimeInterval

    public init(freeBytes: Int64, remainingRecordingTime: TimeInterval) {
        self.freeBytes = freeBytes
        self.remainingRecordingTime = remainingRecordingTime
    }
}

/// A snapshot of the recorder. Sent on every change and about once per second
/// while recording. A pause without news sends nothing. Levels come
/// separately and faster: see `Recorder.levelStream()`.
public struct RecorderStatus: Hashable, Sendable {
    public var phase: RecorderPhase
    public var sessionID: CaptureSessionID?
    /// When capture opened. `nil` outside a session.
    public var startedAt: Date?
    /// Audio captured and committed to disk so far. This is the timer the user
    /// sees: it stands still while paused or interrupted.
    public var capturedDuration: TimeInterval
    /// True only while audio has arrived within the watchdog's window and is
    /// reaching the disk.
    public var audioArriving: Bool
    public var input: AudioInputDescriptor?
    public var storage: StorageEstimate?
    public var warnings: Set<RecorderWarning>
    public var gaps: [CaptureGap]
    /// Positions in the captured audio of "mark this moment".
    public var markers: [TimeInterval]
    public var audioOnly: Bool
    /// The slug of the recording's tag. See `Recorder.setTag`.
    public var tag: String?
    /// What the recording will be asked for. See `Recorder.setTranscription`.
    public var transcription: TranscriptionRequest?

    public init(
        phase: RecorderPhase = .idle,
        sessionID: CaptureSessionID? = nil,
        startedAt: Date? = nil,
        capturedDuration: TimeInterval = 0,
        audioArriving: Bool = false,
        input: AudioInputDescriptor? = nil,
        storage: StorageEstimate? = nil,
        warnings: Set<RecorderWarning> = [],
        gaps: [CaptureGap] = [],
        markers: [TimeInterval] = [],
        audioOnly: Bool = false,
        tag: String? = nil,
        transcription: TranscriptionRequest? = nil
    ) {
        self.phase = phase
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.capturedDuration = capturedDuration
        self.audioArriving = audioArriving
        self.input = input
        self.storage = storage
        self.warnings = warnings
        self.gaps = gaps
        self.markers = markers
        self.audioOnly = audioOnly
        self.tag = tag
        self.transcription = transcription
    }

    public static let idle = RecorderStatus()
}

/// One level reading for the waveform, from real incoming audio.
public struct AudioLevel: Hashable, Sendable {
    /// Peak of the block, 0...1.
    public var peak: Float
    /// Root mean square of the block, 0...1.
    public var rms: Float

    public init(peak: Float, rms: Float) {
        self.peak = peak
        self.rms = rms
    }

    public static let silence = AudioLevel(peak: 0, rms: 0)
}

public struct RecordingOptions: Hashable, Codable, Sendable {
    /// "Record audio only": fixed at start, belongs to the capture. Such a
    /// recording is saved and never queued for transcription.
    public var audioOnly: Bool
    /// The engine chosen at capture time, kept through recovery so a recovered
    /// recording is transcribed with what the user chose.
    public var transcription: TranscriptionRequest?
    /// The slug of a tag, kept through recovery. It can still change: `Recorder.setTag`.
    public var tag: String?

    public init(audioOnly: Bool = false, transcription: TranscriptionRequest? = nil, tag: String? = nil) {
        self.audioOnly = audioOnly
        self.transcription = transcription
        self.tag = tag
    }
}

public enum RecorderError: Error, Hashable, Sendable {
    /// Microphone permission is denied or restricted.
    case microphoneDenied
    /// Start was called while a session exists, or Stop without one.
    case invalidState(RecorderPhase)
    /// Not enough storage to start.
    case storageFull
    /// The audio session or engine could not be started.
    case startFailed(String)
    /// The capture is safe on disk but could not be saved to the library. It
    /// will be offered for recovery.
    case saveFailed(FailureReason)
    /// The capture holds no audio.
    case noAudio
    /// Stop lost against an earlier Discard, or Discard against an earlier Stop.
    case superseded

    /// The error behind a failed save, for whoever asks for the details.
    public var technical: String? { if case .saveFailed(let reason) = self { reason.technical } else { nil } }
}

/// The result of a Stop that saved a recording.
public struct StoppedRecording: Hashable, Sendable {
    public var recordingID: RecordingID
    public var duration: TimeInterval
    public var endReason: CaptureEndReason

    public init(recordingID: RecordingID, duration: TimeInterval, endReason: CaptureEndReason) {
        self.recordingID = recordingID
        self.duration = duration
        self.endReason = endReason
    }
}

/// A capture found on disk at launch that was never saved and never discarded.
public struct RecoverableCapture: Hashable, Identifiable, Sendable {
    public var id: CaptureSessionID
    public var startedAt: Date
    /// Audio that reached the disk and can be saved.
    public var recoverableDuration: TimeInterval
    public var audioOnly: Bool

    public init(id: CaptureSessionID, startedAt: Date, recoverableDuration: TimeInterval, audioOnly: Bool) {
        self.id = id
        self.startedAt = startedAt
        self.recoverableDuration = recoverableDuration
        self.audioOnly = audioOnly
    }
}

/// The answer to `Recorder.markIfRecording()`.
public enum MarkResult: Hashable, Sendable {
    /// The marker is in the recording, at this position.
    case marked(TimeInterval)
    /// Nothing was marked: the recorder was in this phase, not recording.
    case notMarked(RecorderPhase)
    /// Nothing was marked: audio could not be written, which ended the recording before any
    /// of it reached the disk. Nothing is saved.
    case endedUnsaved
}

/// Something the recorder did by itself that the user must be told about, also
/// by a notification when the app is not on screen.
public enum RecorderEvent: Hashable, Sendable {
    case interrupted
    case resumedAfterInterruption(gap: TimeInterval)
    /// The user's Pause, Stop or Discard ended an interruption that `interrupted` had told
    /// about. Nothing to tell: what was said about the interruption is no longer true.
    case interruptionEndedByPause
    /// The recording ended without the user pressing Stop and was saved.
    case endedEarly(StoppedRecording)
    /// The recording ended without the user and could not be saved; it is kept
    /// for recovery. With what went wrong, for the details.
    case endedEarlyUnsaved(CaptureSessionID, CaptureEndReason, technical: String? = nil)
    /// A kept capture was discarded with `discardRecoverable`. It can never come back.
    case discarded(CaptureSessionID)
}

/// What came of `Recorder.setTag`.
public enum TagChange: Hashable, Sendable {
    case changed
    /// That recording is not open, or it is already being saved or discarded. The tag is
    /// not in it: once saved, it has to be given it with `RecordingLibrary.setTag`.
    case notOpen
    /// The recording keeps the tag it had.
    case notWritten(FailureReason)
}

/// The last levels a recorder sent, for readers that do not follow the stream.
public struct RecentAudioLevels: Hashable, Sendable {
    /// How many levels a recorder keeps at least: a little over six seconds.
    public static let kept = 128

    /// Oldest first. Exactly the levels `levelStream()` sent, in that order.
    public var levels: [AudioLevel]
    /// How many levels this recorder has sent since it was made, these included.
    /// Two readings tell by it how many levels came between them.
    public var total: Int

    public init(levels: [AudioLevel] = [], total: Int = 0) {
        self.levels = levels
        self.total = total
    }
}

public extension Recorder {
    /// Stand-ins for doubles that send no levels worth keeping. `CaptureRecorder`
    /// implements both itself.
    func recentLevels() async -> RecentAudioLevels { RecentAudioLevels() }

    func followLevels() async -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) {
        (RecentAudioLevels(), await levelStream())
    }

    /// For doubles without tags. It says so: the tag is not in the recording.
    func setTag(_ tag: String?, for session: CaptureSessionID) async -> TagChange { .notOpen }
    func setTranscription(_ request: TranscriptionRequest?, for session: CaptureSessionID) async -> TagChange { .notOpen }
}

/// The app builds exactly one recorder per process and keeps it: a capture
/// belongs to the recorder that has it open.
public protocol Recorder: Sendable {
    func status() async -> RecorderStatus

    /// A new stream for each caller. It starts with the current status.
    func statusStream() async -> AsyncStream<RecorderStatus>

    /// Levels of real incoming audio, about 20 per second while recording.
    /// Nothing is sent while paused, interrupted or when no audio arrives.
    func levelStream() async -> AsyncStream<AudioLevel>

    /// The latest levels, kept by the recorder itself. For a reader that looks
    /// now and then, such as a Live Activity: it needs no stream.
    func recentLevels() async -> RecentAudioLevels

    /// The latest levels and a new stream that goes on exactly after them: no
    /// level is in both or in neither. For a screen that was away and shows the
    /// last seconds again as if it had listened all along.
    func followLevels() async -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>)

    func eventStream() async -> AsyncStream<RecorderEvent>

    /// Opens the microphone and starts a capture. Answers exactly once: with
    /// the session, or with an error and no session left behind.
    func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID

    func pause() async throws(RecorderError)
    func resume() async throws(RecorderError)

    /// Marks the current position ("mark this moment"), also while paused or
    /// interrupted: for the screen, which shows which it is.
    func addMarker() async

    /// Marks the current position only while audio is being recorded, and says what it
    /// did. One step inside the recorder: a pause or a call cannot come between the
    /// question and the mark. For whoever cannot see the screen.
    func markIfRecording() async -> MarkResult

    /// Gives the recording of `session`, also while it starts or is paused, a tag by its
    /// slug, or takes it away. A tag that cannot be written changes nothing else: the
    /// recording goes on as it was.
    func setTag(_ tag: String?, for session: CaptureSessionID) async -> TagChange

    /// The same for what the recording will be asked for: its engine and language.
    func setTranscription(_ request: TranscriptionRequest?, for session: CaptureSessionID) async -> TagChange

    /// Finishes the file, saves it to the library and only then removes the
    /// capture data. Stop and Discard are mutually exclusive: the first wins.
    func stop() async throws(RecorderError) -> StoppedRecording

    /// Discards the capture. It is never saved and can never come back.
    func discard() async throws(RecorderError)

    /// Captures left by a crash, forced quit or dead battery. Never contains a
    /// discarded capture.
    func recoverableCaptures() async -> [RecoverableCapture]

    /// Saves a capture found at launch as a recording that "ended early". Answers with
    /// the same recording when it has been saved already.
    func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording

    /// Discards a capture found at launch. It can never come back. Throws
    /// `superseded` when it has been saved meanwhile: the library has the recording.
    ///
    /// This is also Delete for every `KeptCapture` whose `deletion` is `allowed`.
    /// It throws, and removes nothing, while the library cannot be asked about a
    /// capture that may already be a recording.
    func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError)

    /// Everything "Needs attention" shows about captures, from one look at the disk:
    /// the captures `recoverableCaptures()` offers (conditions `cutOff` and
    /// `saveFailed`, with the same start time and duration) and the damaged ones.
    func keptCaptures() async -> KeptCaptures

    /// Writes the raw audio of a kept capture as one playable WAV file into
    /// `directory` and returns it. The capture is not changed in any way: nothing in
    /// its folder is written, renamed or removed, and it stays offered as before.
    /// A raw piece that cannot be read is left out and counted.
    ///
    /// `directory` is made when it is not there. It belongs to the caller, who also
    /// removes the finished file: pass a folder of your own that is cleaned up, never one
    /// inside the captures folder, which is refused. If the app dies during an export, an
    /// unfinished file (`.raw-audio.tmp-…`) stays there; the next export into the same
    /// folder removes it.
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) async throws(RawAudioExportError) -> RawAudioExport
}

// MARK: - Library seam (implemented by AVLibrary, used by AVCapture)
//
// Who may remove or show the audio of a capture. This is the one place where the
// recorder and the library agree on it; both refer to it.
//
// A commit in progress leaves an intent file in the recordings folder that ties
// the copied audio to the capture's session ID. The capture folder
// `<captures>/<sessionID>.capture` stays until everything about it is settled.
//
// | Capture folder | Library | Meaning, and who acts |
// |---|---|---|
// | there, in any state, locked or not | intent, not listed | The capture belongs to the recorder. The library never imports or removes the copy, not even to look at the state or the lock. |
// | `encoded` or `saved` | listed, its audio whole | Saved. The recorder removes the folder and never offers it. |
// | `encoded` or `saved` | listed, its audio gone or damaged | The capture stays and is offered as a repair. |
// | `encoded` or `saved` | not listed, not deleted | Not saved yet, or the list was lost. Saved when the recording was found again with its audio, else offered. |
// | `encoded` or `saved` | deleted by the user | The recorder removes the folder and never offers it. |
// | `discarded` | intent, not listed | The recorder calls `forgetUnfinishedCommit`, which removes copy and intent, and only then removes the folder. |
// | gone | intent, not listed | Discarded where even the marker could not be written. The library never imports the copy, and removes it once its list is sound. |
//
// So the audio of a discarded capture always has either the folder or the intent
// against it, and the library's search for unlisted audio skips it in both cases.

/// A finished, encoded capture on its way into the library.
public struct FinishedCapture: Hashable, Codable, Sendable {
    public var sessionID: CaptureSessionID
    /// The complete audio file, already forced to disk, inside the capture folder.
    public var audioFile: URL
    /// SHA-256 of the file as the encoder wrote it. `nil`: the library takes the file as it is.
    public var audioSHA256: String?
    /// `false` for a file that is known to be damaged and is all there is. It is saved, but
    /// takes the place of no other audio of the recording.
    public var isIntact: Bool
    public var startedAt: Date
    public var duration: TimeInterval
    public var audioOnly: Bool
    public var endReason: CaptureEndReason
    public var gaps: [CaptureGap]
    public var markers: [TimeInterval]
    public var input: AudioInputDescriptor?
    public var transcription: TranscriptionRequest?
    public var tag: String?

    public init(
        sessionID: CaptureSessionID,
        audioFile: URL,
        audioSHA256: String? = nil,
        isIntact: Bool = true,
        startedAt: Date,
        duration: TimeInterval,
        audioOnly: Bool,
        endReason: CaptureEndReason,
        gaps: [CaptureGap] = [],
        markers: [TimeInterval] = [],
        input: AudioInputDescriptor? = nil,
        transcription: TranscriptionRequest? = nil,
        tag: String? = nil
    ) {
        self.sessionID = sessionID
        self.audioFile = audioFile
        self.audioSHA256 = audioSHA256
        self.isIntact = isIntact
        self.startedAt = startedAt
        self.duration = duration
        self.audioOnly = audioOnly
        self.endReason = endReason
        self.gaps = gaps
        self.markers = markers
        self.input = input
        self.transcription = transcription
        self.tag = tag
    }
}

/// What a capture says about its finished audio, and the recording it was saved as.
public struct FinishedAudioNote: Hashable, Sendable {
    /// `nil` when it does not say that it was saved.
    public var recordingID: RecordingID?
    public var sha256: String?
    public var byteCount: Int64?

    public init(recordingID: RecordingID? = nil, sha256: String? = nil, byteCount: Int64? = nil) {
        self.recordingID = recordingID
        self.sha256 = sha256
        self.byteCount = byteCount
    }
}

/// What the library knows about a capture.
public enum CaptureSaveState: Hashable, Sendable {
    /// The library does not have it.
    case notSaved
    /// This recording lists the capture, but its audio file is gone, not complete or not the
    /// bytes that were saved. The capture may hold the only whole copy, and `commit` puts it
    /// back. For an import the answer is `notSaved`.
    case audioLost(RecordingID)
    /// The library has it, forced to disk. The capture is no longer needed.
    case saved(RecordingID)
    /// It was saved and the user deleted the recording. It must not come back.
    case deleted
}

public protocol FinishedCaptureSink: Sendable {
    /// Adds the capture to the library.
    ///
    /// - Copies the audio file; it never moves or deletes the source. The
    ///   recorder removes the capture only after this has returned.
    /// - Returns only after the audio copy and the library metadata are forced
    ///   to disk.
    /// - Idempotent by `sessionID`: a second call for a capture that is already
    ///   in the library returns the same recording and adds nothing.
    /// - Throws for a capture whose recording the user has deleted.
    func commit(_ capture: FinishedCapture) async throws -> RecordingID

    /// The recording this capture was saved as, if the library has it.
    ///
    /// The recorder deletes the capture on the answers `saved` and `deleted`, so
    /// they are given only when that is safe: `saved` means that audio and
    /// metadata are forced to disk, and that the audio was read again and is what was saved. Throws when the library cannot tell.
    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState

    /// The same with what the capture notes about its finished audio. It speaks for a record
    /// that has no digest. And a list that was lost since has the recording again without saying
    /// which capture it came from: with that audio it is `saved` all the same.
    func recordingID(forCapture sessionID: CaptureSessionID, noted: FinishedAudioNote) async throws -> CaptureSaveState

    /// Removes what an unfinished commit of this capture left behind (a copied audio
    /// file that no recording lists). Does nothing to a saved recording.
    ///
    /// Returns only after the removal is forced to disk. Called for every discarded
    /// capture, so usually there is nothing to do.
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws
}

extension FinishedCaptureSink {
    public func recordingID(forCapture sessionID: CaptureSessionID, noted: FinishedAudioNote) async throws -> CaptureSaveState {
        try await recordingID(forCapture: sessionID)
    }
}
