#if DEBUG
import AVCore
import AVModels
import SwiftUI

/// Shows one page of the first setup in one state. Launch with `-SetupPreview <state>`. The
/// states without a page of their own are of the page they begin with; `alone…` are the pages as
/// Settings opens them.
struct SetupDebugHost: View {
    enum State: String, CaseIterable {
        /// The phone's languages, one with more mistakes, and one that nobody takes.
        case language, languageweak, languageunsupported
        case speech, speechpartly, speecharriving, speechwaiting, speechfailed, speechstorage, speechready
        /// None chosen, nobody takes it, Apple's pack, the same with another model on offer, and installed.
        case speechnone, speechunsupported, speechapple, speechalternative, speechappleready
        /// Nothing chosen, one selected, one arriving, and one here but not in use.
        case speakers, speakersselected, speakersarriving, speakersready, speakersunchosen
        /// The row of the downloads: one, several, several with a failure.
        case transfer, transfers, transferfailed
        case alonelanguage, alonespeech, alonespeakers

        var step: SetupStep {
            if rawValue.contains("language") { return .language }
            return rawValue.contains("speech") ? .speech : .speakers
        }

        var isAlone: Bool { rawValue.hasPrefix("alone") }
    }

    private let state: State
    @SwiftUI.State private var script: SettingsScript
    @SwiftUI.State private var isFinished = false

    init(state: State) {
        self.state = state
        _script = SwiftUI.State(initialValue: Self.script(state))
    }

    /// `nil` without the launch argument.
    static var requested: SetupDebugHost? {
        UserDefaults.standard.string(forKey: "SetupPreview").flatMap(State.init).map { SetupDebugHost(state: $0) }
    }

    var body: some View {
        Group {
            if state.isAlone {
                NavigationStack { SetupStepPage(step: state.step) }
            } else if isFinished {
                Text(verbatim: "Finished")
            } else {
                SetupScreen { isFinished = true }
            }
        }
        .environment(script.preferences)
        .environment(script.services)
        .environment(script.dependencies)
        .tint(AvaTheme.accent)
    }

    private static func script(_ state: State) -> SettingsScript {
        let parakeet = ModelCatalogue.parakeetV3
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let part = ModelSetupState.downloading(receivedBytes: 187_400_000, totalBytes: 632_169_729, fraction: 0.3)
        let failure = ModelSetupState.failed(code: "MODEL_DOWNLOAD_FAILED", message: "The download stopped: the source could not be reached.")
        var models: [ModelID: ModelSetupState] = [:]
        var speech = ModelSetupState.notInstalled
        var language: String? = "en-GB"
        switch state {
        case .language, .alonelanguage, .speechnone: language = nil
        case .languageweak: language = "he"
        case .languageunsupported, .speechunsupported: language = "zu"
        case .speecharriving, .transfer: models = [parakeet: part]
        case .speechwaiting: models = [parakeet: .waiting(.waitingForWiFi)]
        case .speechfailed: models = [parakeet: failure]
        case .speechready: models = [parakeet: .ready]
        case .speechapple: language = "ja-JP"
        case .speechappleready: (language, speech) = ("ja-JP", .ready)
        case .speakersarriving: models = [community: .ready, nemotron: part]
        case .speakersready, .speakersunchosen: models = [community: .ready, nemotron: .ready]
        case .transfers: models = [parakeet: part, community: part]
        case .transferfailed: models = [parakeet: failure, community: part]
        case .speech, .speechpartly, .speechstorage, .speechalternative, .speakers, .speakersselected, .alonespeech, .alonespeakers: break
        }
        return SettingsScript(
            models: ScriptedModelStore(staged: state == .speechpartly ? 187_400_000 : 0, separate: models),
            speech: ScriptedSpeech(speech), storage: ScriptedStorage(free: state == .speechstorage ? 640_000_000 : 48_000_000_000)
        ) { preferences in
            preferences.systemLanguages = ScriptedSpeech.languages
            if let language { preferences.languages.add(language) }
            if state == .speechalternative, let language {
                preferences.languages.choose(.appleSpeech, for: language, table: preferences.table)
            }
            switch state {
            case .speakersselected, .speakersarriving: preferences.wantedSpeakerModel = nemotron
            case .speakersready: preferences.speakerModel = nemotron
            case .transfers, .transferfailed: preferences.wantedSpeakerModel = community
            default: break
            }
            if !state.isAlone { preferences.setupStep = state.step }
        }
    }
}

#Preview("Language") { SetupDebugHost(state: .language) }
#Preview("Transcription") { SetupDebugHost(state: .speech) }
#Preview("Find speakers") { SetupDebugHost(state: .speakers) }
#Preview("Downloads") { SetupDebugHost(state: .transfers) }
#endif
