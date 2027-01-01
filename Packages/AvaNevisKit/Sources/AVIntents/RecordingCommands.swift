import AVCore
import AppIntents
import Foundation

/// What the intents do, without the parts only the system can supply. Registered
/// with `AppDependencyManager` by the app at launch.
public struct RecordingCommands: Sendable {
    private let actions: any RecordingActions
    private let audioLimit: Duration

    /// - Parameter audioLimit: how long an answer waits for the first audio.
    public init(_ actions: any RecordingActions, audioLimit: Duration = .seconds(4)) {
        self.actions = actions
        self.audioLimit = audioLimit
    }

    /// Makes the intents work. Call it in the app's `init()`: the system may launch
    /// the app in the background only to run an intent, and an intent that finds
    /// nothing registered ends the process.
    public static func register(_ actions: any RecordingActions, with manager: AppDependencyManager = .shared) {
        let commands = RecordingCommands(actions)
        manager.add(dependency: commands)
    }

    /// The app must be in the foreground.
    public func start(audioOnly: Bool?) async -> RecordingReply {
        let phase = await actions.status().phase
        guard phase == .idle else { return await onceAudioArrives(.alreadyOpen(phase)) }
        return switch await actions.requestStart(audioOnly: audioOnly) {
        case .recording: .started
        case .openWithoutAudio: .startedWithoutAudio
        case .waitingInApp: .startWaitsInApp
        case .alreadyOpen(let phase): await onceAudioArrives(.alreadyOpen(phase))
        case .notShown: .startNotShown
        case .waitsForUnlock: .startWaitsForUnlock
        case .alreadyStarting: .busy(.starting)
        case .needsSetup: .startNeedsSetup
        }
    }

    public func stop() async throws -> RecordingReply {
        switch await actions.status().phase {
        case .idle: return .nothingRecording
        case .cancelling: return .busy(.cancelling)
        // `stop()` during `stopping` waits for the running save and gives its answer.
        case .starting, .recording, .paused, .interrupted, .stopping: break
        }
        do throws(RecorderError) {
            let recording = try await actions.stop()
            return recording.endReason == .stopped ? .saved(recording.duration) : .savedEndedEarly(recording.duration)
        } catch {
            switch error {
            case .invalidState(.idle): return .nothingRecording
            case .invalidState(let phase): return .busy(phase)
            case .superseded: return .busy(.cancelling)
            case .noAudio: return .nothingToSave
            case .saveFailed: throw RecordingIntentError.notSaved
            case .microphoneDenied, .storageFull, .startFailed: throw RecordingIntentError.notStopped
            }
        }
    }

    public func pause() async throws -> RecordingReply {
        let asked = await actions.status()
        switch asked.phase {
        case .idle: return .nothingRecording
        case .paused: return .alreadyPaused
        case let phase where phase.isBusy: return .busy(phase)
        default: break
        }
        do throws(RecorderError) {
            try await actions.pause()
            // The recorder waits for the microphone to close. The recording can have ended by then.
            let now = await actions.status()
            return now.sessionID == asked.sessionID && now.phase == .paused ? .paused : await whatIsOpen()
        } catch {
            switch error {
            case .invalidState(.idle): return .nothingRecording
            case .invalidState(let phase): return .busy(phase)
            default: throw RecordingIntentError.notPaused
            }
        }
    }

    /// Pause gives the microphone back to the system, and the system may refuse it to
    /// an app in the background. So a resume that fails there is tried once more with
    /// the app in the foreground.
    ///
    /// - Parameter openApp: brings the app to the foreground, or throws.
    public func resume(openApp: @Sendable () async throws -> Void) async throws -> RecordingReply {
        let asked = await actions.status()
        switch asked.phase {
        case .idle: return .nothingRecording
        case .recording: return await onceAudioArrives(.alreadyOpen(.recording))
        case let phase where phase.isBusy: return .busy(phase)
        default: break
        }
        let session = asked.sessionID
        if let reply = try await resumeOnce(session, retrying: true) { return await onceAudioArrives(reply, in: session) }
        try await openApp()
        // That can take as long as the user takes. Another recording is not the one to resume.
        let now = await actions.status()
        guard now.sessionID == session else { return await whatIsOpen() }
        // Coming to the foreground may have resumed an interrupted recording already.
        if now.phase == .recording { return await onceAudioArrives(.resumed, in: session) }
        return await onceAudioArrives(try await resumeOnce(session, retrying: false) ?? .resumed, in: session)
    }

    /// The answer when the recording that a command was for has ended meanwhile. It confirms
    /// nothing: another recording may be open by now.
    private func whatIsOpen() async -> RecordingReply {
        let phase = await actions.status().phase
        if phase == .idle { return .nothingRecording }
        return phase.isBusy ? .busy(phase) : await onceAudioArrives(.alreadyOpen(phase))
    }

    /// An open microphone is not a recording yet. `reply` is given only when audio backs it up;
    /// one that does not say that something is being recorded is given as it is.
    ///
    /// - Parameter session: the recording that `.resumed` is about. Audio of another one does
    ///   not back it up.
    private func onceAudioArrives(_ reply: RecordingReply, in session: CaptureSessionID? = nil) async -> RecordingReply {
        guard reply == .resumed || reply == .alreadyOpen(.recording) else { return reply }
        var reply = reply
        let clock = ContinuousClock()
        let deadline = clock.now + audioLimit
        while true {
            let status = await actions.status()
            if reply == .resumed, status.sessionID != session { reply = .alreadyOpen(.recording) }
            switch status.phase {
            case .recording where status.audioArriving: return reply
            case .recording: break
            case .idle: return .nothingRecording
            case let phase: return phase.isBusy ? .busy(phase) : .alreadyOpen(phase)
            }
            if clock.now >= deadline || Task.isCancelled { return .startedWithoutAudio }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// `nil`: the microphone did not open and it is worth trying in the foreground.
    private func resumeOnce(_ session: CaptureSessionID?, retrying: Bool) async throws -> RecordingReply? {
        do throws(RecorderError) {
            try await actions.resume()
            return .resumed
        } catch {
            switch error {
            case .invalidState(.idle): return .nothingRecording
            case .invalidState(.recording): return .resumed
            case .invalidState(let phase): return .busy(phase)
            case .superseded:
                let now = await actions.status()
                return now.sessionID == session ? .busy(now.phase) : await whatIsOpen()
            case .startFailed where retrying: return nil
            case .microphoneDenied: throw RecordingIntentError.microphoneOff
            default: throw RecordingIntentError.notResumed
            }
        }
    }

    public func mark() async -> RecordingReply {
        // The recorder would also mark a pause. Outside the app nobody sees that
        // nothing is being recorded, so it is said instead.
        switch await actions.mark() {
        case .marked(let position): .marked(position)
        case .endedUnsaved: .endedUnsaved
        case .notMarked(.idle): .nothingRecording
        case .notMarked(let phase) where phase == .paused || phase == .interrupted: .notMarkedWhile(phase)
        case .notMarked(let phase): .busy(phase)
        }
    }

    /// Starts when idle, stops and saves when a recording is open. Between the two it
    /// changes nothing: a second press must not undo what the first one is doing.
    ///
    /// - Parameter openApp: brings the app to the foreground, or throws. Called
    ///   before every start, because the microphone cannot be opened from the background.
    public func toggle(openApp: @Sendable () async throws -> Void) async throws -> RecordingReply {
        let phase = await actions.status().phase
        switch phase {
        case .idle:
            try await openApp()
            return await start(audioOnly: nil)
        case .recording, .paused, .interrupted:
            return try await stop()
        case .starting, .stopping, .cancelling:
            return .busy(phase)
        }
    }
}

extension RecorderPhase {
    /// On its way from one state to another.
    fileprivate var isBusy: Bool { self == .starting || self == .stopping || self == .cancelling }
}
