import AVCore
import SwiftUI

/// What the language pack screen shows and offers for one state. iOS reports
/// progress but no size, so no size ever appears here.
struct SpeechLanguagePresentation: Hashable {
    enum Action: Hashable {
        case download, tryAgain, cancel, release

        var startsDownload: Bool { self == .download || self == .tryAgain }

        var title: String {
            switch self {
            case .download: String(localized: "Download")
            case .tryAgain: String(localized: "Try again")
            case .cancel: String(localized: "Cancel download")
            case .release: String(localized: "Remove language pack")
            }
        }
    }

    static let unsupportedCode = "APPLE_SPEECH_UNSUPPORTED"

    var row: ModelSetupState?
    var notes: [String] = []
    var actions: [Action] = []
    var showsFacts: Bool { actions.contains(where: \.startsDownload) }

    init(state: ModelSetupState, deviceName: String) {
        switch state {
        // iOS updates its own packs, so this one never needs an update from the user.
        case .notInstalled, .updateRequired:
            actions = [.download]
        case .waiting, .downloading:
            row = state
            notes = [
                String(localized: "The system reports progress, not size."),
                String(localized: "Cancelling may not stop a download the system shares with other apps."),
            ]
            actions = [.cancel]
        case .verifying, .preparing, .removing:
            row = state
        case .ready:
            row = state
            notes = [String(localized: "Installed on this \(deviceName). The system updates it automatically.")]
            actions = [.release]
        case .failed(code: Self.unsupportedCode, _):
            row = state
        case .failed:
            row = state
            actions = [.tryAgain]
        }
    }
}

/// Setup of Apple's language pack for one language at a time.
@MainActor
@Observable
final class SpeechLanguageModel {
    let deviceName: String
    private let speech: any SpeechLanguageSetup
    /// Whose recordings may need the pack. `nil` in tests of the pack alone.
    private let services: AppServices?
    /// Recordings wait to be transcribed with this pack, as of the last question about removing it.
    private(set) var isWaitedFor = false
    private(set) var language: String?
    private(set) var descriptor: ModelDescriptor?
    private(set) var state: ModelSetupState?
    /// The first answer for `language` has arrived.
    private(set) var hasLoaded = false
    private(set) var notice: String?

    init(speech: any SpeechLanguageSetup, deviceName: String, services: AppServices? = nil) {
        self.speech = speech
        self.services = services
        self.deviceName = deviceName
    }

    var isDeviceSupported: Bool { speech.isDeviceSupported }

    var presentation: SpeechLanguagePresentation? {
        guard descriptor != nil, let state else { return nil }
        return SpeechLanguagePresentation(state: state, deviceName: deviceName)
    }

    /// The system does not have the chosen language.
    var isUnsupported: Bool { hasLoaded && language != nil && descriptor == nil }

    /// Follows one language until the task is cancelled. Never starts a download.
    func observe(_ language: String?) async {
        self.language = language
        descriptor = nil
        state = nil
        notice = nil
        hasLoaded = false
        guard let language, speech.isDeviceSupported else { hasLoaded = true; return }
        let found = await speech.descriptor(for: language)
        guard !Task.isCancelled else { return }
        if var found {
            // The system's sentence repeats what the card says about the size.
            found.purpose = String(localized: "Transcribes \(LanguageNames.name(language)) on this \(deviceName).")
            descriptor = found
        }
        hasLoaded = true
        guard descriptor != nil else { return }
        for await next in await speech.stateStream(for: language) {
            guard !Task.isCancelled else { return }
            state = next
        }
    }

    /// Call before the question about removing the pack.
    func lookForWaiting() async {
        guard let language else { return }
        isWaitedFor = await use(of: language).isWaitedFor
    }

    /// Which jobs need this pack now.
    private func use(of language: String) async -> (isWorking: Bool, isWaitedFor: Bool) {
        guard let services else { return (false, false) }
        let states = await services.transcription.jobStates()
        func isWorking(_ id: RecordingID) -> Bool {
            switch states[id] {
            case .preparing, .running: true
            default: false
            }
        }
        // Something runs and its language cannot be told. Waiting costs less than taking
        // away a pack that is in use.
        guard let recordings = try? await services.library.recordings() else {
            return (states.keys.contains(where: isWorking), false)
        }
        var use = (isWorking: false, isWaitedFor: false)
        for recording in recordings where !recording.audioOnly && recording.transcription == .pending {
            guard let request = recording.transcriptionRequest, request.engine == .appleSpeech, let asked = request.language,
                  await speech.isSamePack(asked, language) else { continue }
            if isWorking(recording.id) { use.isWorking = true } else { use.isWaitedFor = true }
        }
        return use
    }

    func perform(_ action: SpeechLanguagePresentation.Action) async {
        guard let language, descriptor != nil else { return }
        notice = nil
        switch action {
        case .download, .tryAgain:
            do { try await speech.install(language: language) } catch {
                if error == .busy { notice = String(localized: "Language pack is busy. Try again shortly.") }
            }
        case .cancel:
            await speech.cancel(language: language)
        case .release:
            if await use(of: language).isWorking {
                notice = String(localized: "Model is transcribing. Wait until it finishes to remove it.")
                return
            }
            await speech.release(language: language)
            notice = String(localized: "Language pack removed from AvaNevis. The system deletes it once no other app needs it.")
        }
    }
}
