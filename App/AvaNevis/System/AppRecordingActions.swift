import AVCore
import AVIntents
import Foundation

/// The app's one implementation of `RecordingActions`, on the same recorder as the
/// Record screen. (History has a class called `RecordingActions` too, hence the module name.)
struct AppRecordingActions: AVIntents.RecordingActions {
    struct Limits: Sendable {
        /// For the Record screen to appear and take the request, also after a cold launch.
        var take = Duration.seconds(8)
        /// From then until audio arrives. The user may be reading the reminder, so the
        /// intent does not wait long for them.
        var start = Duration.seconds(4)
        var step = Duration.milliseconds(100)
    }

    let recorder: any Recorder
    let requests: RecordingStartRequests
    /// Hands a saved recording to the transcription queue. The Record screen uses the
    /// same function; the rules for what is queued live there and nowhere else.
    let queueTranscription: @Sendable (StoppedRecording) async -> Void
    let limits: Limits

    init(
        recorder: any Recorder,
        requests: RecordingStartRequests,
        queueTranscription: @escaping @Sendable (StoppedRecording) async -> Void,
        limits: Limits = Limits()
    ) {
        self.recorder = recorder
        self.requests = requests
        self.queueTranscription = queueTranscription
        self.limits = limits
    }

    @MainActor init(services: AppServices, requests: RecordingStartRequests) {
        self.init(
            recorder: services.recorder, requests: requests,
            queueTranscription: { [library = services.library, transcription = services.transcription] stopped in
                _ = await TranscriptionHandoff(library: library, transcription: transcription).run(stopped.recordingID, origin: .person)
            }
        )
    }

    func status() async -> RecorderStatus { await recorder.status() }

    func requestStart(audioOnly: Bool?) async -> RecordingStartOutcome {
        let phase = await recorder.status().phase
        guard phase == .idle else { return .alreadyOpen(phase) }

        let request: RecordingStartRequests.Request
        switch await requests.submit(audioOnly: audioOnly) {
        case .accepted(let accepted): request = accepted
        case .waitsForUnlock: return .waitsForUnlock
        case .alreadyStarting: return .alreadyStarting
        case .needsSetup: return .needsSetup
        }

        let clock = ContinuousClock()
        var deadline = clock.now + limits.take
        waiting: while true {
            switch await requests.state(of: request) {
            case .waiting: break
            case .waitingForUnlock: return .waitsForUnlock
            case .dropped: return .notShown
            case .taken, .started, .cancelled, .declined: break waiting
            }
            if clock.now >= deadline || Task.isCancelled {
                if await requests.withdraw(request) { return .notShown }
                break
            }
            try? await Task.sleep(for: limits.step)
        }

        deadline = clock.now + limits.start
        while true {
            let status = await recorder.status()
            // Whatever is recording now, it is not this request.
            switch await requests.state(of: request) {
            case .declined:
                return status.phase == .idle ? .alreadyStarting : .alreadyOpen(status.phase)
            case .cancelled:
                return status.phase == .idle ? .notShown : .alreadyOpen(status.phase)
            case .started(let session):
                if let other = status.sessionID, other != session { return .alreadyOpen(status.phase) }
            case .waiting, .waitingForUnlock, .taken, .dropped:
                break
            }
            if status.phase == .recording, status.audioArriving { return .recording }
            if clock.now >= deadline || Task.isCancelled {
                return status.phase == .recording ? .openWithoutAudio : .waitingInApp
            }
            try? await Task.sleep(for: limits.step)
        }
    }

    func stop() async throws(RecorderError) -> StoppedRecording {
        // In a task of its own: when the system gives up on a slow intent, the
        // recording is still saved and queued.
        let work = Task { () -> Result<StoppedRecording, RecorderError> in
            let time = await BackgroundTime("Save recording")
            let result: Result<StoppedRecording, RecorderError>
            do throws(RecorderError) {
                let recording = try await recorder.stop()
                await queueTranscription(recording)
                result = .success(recording)
            } catch {
                result = .failure(error)
            }
            await time.end()
            return result
        }
        return try await work.value.get()
    }

    func pause() async throws(RecorderError) { try await recorder.pause() }
    func resume() async throws(RecorderError) { try await recorder.resume() }

    func mark() async -> MarkResult { await recorder.markIfRecording() }
}
