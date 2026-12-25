import AVCore
import AppIntents
import Foundation

/// What the intents do, without the parts only the system can supply. Registered
/// with `AppDependencyManager` by the app at launch.
public struct RecordingCommands: Sendable {
    private let actions: any RecordingActions

    public init(_ actions: any RecordingActions) {
        self.actions = actions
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
        guard phase == .idle else { return .alreadyOpen(phase) }
        return switch await actions.requestStart(audioOnly: audioOnly) {
        case .recording: .started
        case .openWithoutAudio: .startedWithoutAudio
        case .waitingInApp: .startWaitsInApp
        case .alreadyOpen(let phase): .alreadyOpen(phase)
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
        switch await actions.status().phase {
        case .idle: return .nothingRecording
        case .paused: return .alreadyPaused
        case let phase where phase.isBusy: return .busy(phase)
        default: break
        }
        do throws(RecorderError) {
            try await actions.pause()
            return .paused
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
        switch await actions.status().phase {
        case .idle: return .nothingRecording
        case .recording: return .alreadyOpen(.recording)
        case let phase where phase.isBusy: return .busy(phase)
        default: break
        }
        if let reply = try await resumeOnce(retrying: true) { return reply }
        try await openApp()
        // Coming to the foreground may have resumed an interrupted recording already.
        if await actions.status().phase == .recording { return .resumed }
        return try await resumeOnce(retrying: false) ?? .resumed
    }

    /// `nil`: the microphone did not open and it is worth trying in the foreground.
    private func resumeOnce(retrying: Bool) async throws -> RecordingReply? {
        do throws(RecorderError) {
            try await actions.resume()
            return .resumed
        } catch {
            switch error {
            case .invalidState(.idle): return .nothingRecording
            case .invalidState(.recording): return .resumed
            case .invalidState(let phase): return .busy(phase)
            case .superseded: return .busy(await actions.status().phase)
            case .startFailed where retrying: return nil
            case .microphoneDenied: throw RecordingIntentError.microphoneOff
            default: throw RecordingIntentError.notResumed
            }
        }
    }

    public func mark() async -> RecordingReply {
        let phase = await actions.status().phase
        // The recorder would also mark a pause. Outside the app nobody sees that
        // nothing is being recorded, so it is said instead.
        switch phase {
        case .idle: return .nothingRecording
        case .paused, .interrupted: return .notMarkedWhile(phase)
        case let phase where phase.isBusy: return .busy(phase)
        default: break
        }
        guard let position = await actions.mark() else { return .nothingRecording }
        return .marked(position)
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
