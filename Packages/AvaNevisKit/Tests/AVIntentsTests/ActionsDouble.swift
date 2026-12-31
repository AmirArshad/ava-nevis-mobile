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

    init(_ phase: RecorderPhase) { current = RecorderStatus(phase: phase, audioArriving: phase == .recording) }

    /// Whether audio comes once the microphone is open.
    var hasAudio = true
    func set(hasAudio: Bool) {
        self.hasAudio = hasAudio
        current.audioArriving = hasAudio && current.phase == .recording
    }

    func set(phase: RecorderPhase) {
        current.phase = phase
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
    }
    func resume() throws(RecorderError) {
        calls.append("resume")
        if !resumeErrors.isEmpty { throw resumeErrors.removeFirst() }
        set(phase: .recording)
    }
    func mark() -> MarkResult {
        calls.append("mark")
        return markResult ?? (current.phase == .recording ? .marked(12) : .notMarked(current.phase))
    }
}

let allPhases: [RecorderPhase] = [.idle, .starting, .recording, .paused, .interrupted, .stopping, .cancelling]
let openPhases: [RecorderPhase] = [.recording, .paused, .interrupted]
