import AVCore
import AVIntents
import Foundation

/// A scripted app: answers with what it was given and writes down what it was asked.
actor ActionsDouble: RecordingActions {
    private var current: RecorderStatus
    private(set) var calls: [String] = []
    var startOutcome = RecordingStartOutcome.recording
    var stopResult = Result<StoppedRecording, RecorderError>.success(
        StoppedRecording(recordingID: RecordingID("20260102_030405"), duration: 65, endReason: .stopped)
    )
    var pauseError: RecorderError?
    /// One entry per `resume()`; empty means success.
    var resumeErrors: [RecorderError] = []
    /// What the one step inside the recorder answers; `nil` means by the phase.
    var markResult: MarkResult?

    init(_ phase: RecorderPhase) {
        current = RecorderStatus(
            phase: phase, sessionID: phase == .idle ? nil : CaptureSessionID(), audioArriving: phase == .recording
        )
    }

    /// Happens while `pause()` or `resume()` is under way, before it answers.
    var meanwhile: (@Sendable (isolated ActionsDouble) -> Void)?
    func set(meanwhile: @escaping @Sendable (isolated ActionsDouble) -> Void) { self.meanwhile = meanwhile }

    /// The open recording ends, and another one is in `phase`. Idle: no other one.
    func replace(with phase: RecorderPhase) {
        current.sessionID = phase == .idle ? nil : CaptureSessionID()
        set(phase: phase)
    }

    /// Whether audio comes once the microphone is open.
    var hasAudio = true
    func set(hasAudio: Bool) {
        self.hasAudio = hasAudio
        current.audioArriving = hasAudio && current.phase == .recording
    }

    func set(phase: RecorderPhase) {
        current.phase = phase
        if phase == .idle { current.sessionID = nil } else if current.sessionID == nil { current.sessionID = CaptureSessionID() }
        current.audioArriving = hasAudio && phase == .recording
    }
    func set(start: RecordingStartOutcome) { startOutcome = start }
    func set(stop: Result<StoppedRecording, RecorderError>) { stopResult = stop }
    func set(pause: RecorderError?) { pauseError = pause }
    func set(resume: [RecorderError]) { resumeErrors = resume }
    func set(mark: MarkResult) { markResult = mark }
    func note(_ call: String) { calls.append(call) }

    func status() -> RecorderStatus { current }
    func requestStart(audioOnly: Bool?) -> RecordingStartOutcome {
        calls.append("requestStart \(audioOnly.map(String.init) ?? "setting")")
        return startOutcome
    }
    func stop() throws(RecorderError) -> StoppedRecording {
        calls.append("stop")
        return try stopResult.get()
    }
    func pause() throws(RecorderError) {
        calls.append("pause")
        if let pauseError { throw pauseError }
        set(phase: .paused)
        meanwhile?(self)
    }
    func resume() throws(RecorderError) {
        calls.append("resume")
        if !resumeErrors.isEmpty {
            let error = resumeErrors.removeFirst()
            meanwhile?(self)
            throw error
        }
        set(phase: .recording)
        meanwhile?(self)
    }
    func mark() -> MarkResult {
        calls.append("mark")
        return markResult ?? (current.phase == .recording ? .marked(12) : .notMarked(current.phase))
    }
}

let allPhases: [RecorderPhase] = [.idle, .starting, .recording, .paused, .interrupted, .stopping, .cancelling]
let openPhases: [RecorderPhase] = [.recording, .paused, .interrupted]
