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
                String(localized: "iOS reports progress but not the size."),
                String(localized: "If you cancel, iOS may still finish a download it shares with other apps."),
            ]
            actions = [.cancel]
        case .verifying, .preparing, .removing:
            row = state
        case .ready:
            row = state
            notes = [String(localized: "Installed on this \(deviceName). iOS keeps it up to date by itself.")]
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
    private(set) var language: String?
    private(set) var descriptor: ModelDescriptor?
    private(set) var state: ModelSetupState?
    /// The first answer for `language` has arrived.
    private(set) var hasLoaded = false
    private(set) var notice: String?

    init(speech: any SpeechLanguageSetup, deviceName: String) {
        self.speech = speech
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
            found.purpose = String(localized: "Turns recordings in \(LanguageNames.name(language)) into text on this \(deviceName). iOS downloads the language pack from Apple.")
            descriptor = found
        }
        hasLoaded = true
        guard descriptor != nil else { return }
        for await next in await speech.stateStream(for: language) {
            guard !Task.isCancelled else { return }
            state = next
        }
    }

    func perform(_ action: SpeechLanguagePresentation.Action) async {
        guard let language, descriptor != nil else { return }
        notice = nil
        switch action {
        case .download, .tryAgain:
            do { try await speech.install(language: language) } catch {
                if error == .busy { notice = String(localized: "The language pack is busy. Try again in a moment.") }
            }
        case .cancel:
            await speech.cancel(language: language)
        case .release:
            await speech.release(language: language)
            notice = String(localized: "AvaNevis no longer keeps this language pack. iOS deletes it when no other app uses it, so it can stay ready for a while.")
        }
    }
}
