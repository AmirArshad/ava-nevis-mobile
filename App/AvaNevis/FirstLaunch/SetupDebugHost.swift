#if DEBUG
import AVCore
import AVModels
import SwiftUI

/// Shows one page of the first setup in one state. Launch with `-SetupPreview <state>`. The
/// states without a page of their own are of the page they begin with; `alone…` are the pages as
/// Settings opens them. Those of the try-out are in `TryOutDebugHost`.
struct SetupDebugHost: View {
    enum State: String, CaseIterable {
        /// Single suggested language, none supported, weak language, and explicitly chosen unsupported language.
        case language, languagenone, languageweak, languageunsupported
        case speech, speechmetered, speechpartly, speecharriving, speechwaiting, speechfailed, speechstorage, speechready
        /// None chosen, nobody takes it, Apple's pack, the same with another model on offer, and installed.
        case speechnone, speechunsupported, speechapple, speechalternative, speechappleready
        /// Nothing chosen, arriving, in use, here but not in use, stopped, and no room for it.
        case speakers, speakersarriving, speakersready, speakersunchosen, speakersfailed, speakersstorage
        /// Community-1 from an earlier version, in use.
        case speakerscommunity
        /// The row of the downloads: one, several, several with a failure.
        case transfer, transfers, transferfailed
        /// In use, chosen away, off, getting ready, no Persian, not on this device, and too little memory.
        case summaries, summariesother, summariesoff, summariespreparing, summariespersian, summariesineligible, summariesnone
        /// Without a language, and a download on its way.
        case summariesnolanguage, summariesarriving
        case alonelanguage, alonespeech, alonespeakers, alonesummaries

        var step: SetupStep {
            if rawValue.contains("summaries") { return .summaries }
            if rawValue.contains("language") { return .language }
            return rawValue.contains("speech") ? .speech : .speakers
        }

        /// Steps outside `firstLaunchSteps` always render as standalone Settings pages.
        var isAlone: Bool {
            rawValue.hasPrefix("alone") || !SetupStep.firstLaunchSteps.contains(step)
        }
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
                SetupScreen { _, _ in isFinished = true }
            }
        }
        .environment(script.preferences)
        .environment(script.services)
        .environment(script.dependencies)
        .environment(\.summaryProbe, Self.probe(state))
        .environment(\.assumedMeteredConnection, state == .speechmetered ? true : nil)
        .environment(\.setupPreferredLanguages, state == .languagenone ? ["zu-ZA"] : nil)
        .tint(AvaTheme.accent)
    }

    private static func probe(_ state: State) -> SummaryProbe {
        let apple: SummaryAvailability = switch state {
        case .summariesoff: .turnedOff
        case .summariespreparing: .notReady
        case .summariespersian: .unsupportedLanguage("fa")
        case .summariesineligible, .summariesnone, .summariesarriving: .deviceNotEligible
        default: .ready
        }
        return SummaryProbe(fit: state == .summariesnone ? .tooLittleMemory : .fits, apple: { apple })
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
        case .language, .languagenone, .alonelanguage, .speechnone, .summariesnolanguage: language = nil
        case .summariespersian: language = "fa"
        case .summariesarriving: models = [ModelCatalogue.summaryBonsai: part]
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
        case .speakerscommunity: models = [community: .ready]
        case .speakersfailed: models = [community: .ready, nemotron: failure]
        case .transfers: models = [parakeet: part, community: part]
        case .transferfailed: models = [parakeet: failure, community: part]
        case .speech, .speechmetered, .speechpartly, .speechstorage, .speechalternative, .speakers, .speakersstorage,
             .alonespeech, .alonespeakers, .alonesummaries, .summaries, .summariesother, .summariesoff, .summariespreparing,
             .summariesineligible, .summariesnone: break
        }
        return SettingsScript(
            models: ScriptedModelStore(staged: state == .speechpartly ? 187_400_000 : 0, separate: models),
            speech: ScriptedSpeech(speech), storage: ScriptedStorage(free: state == .speechstorage ? 640_000_000 : state == .speakersstorage ? 90_000_000 : 48_000_000_000)
        ) { preferences in
            preferences.systemLanguages = ScriptedSpeech.languages
            if let language { preferences.languages.add(language) }
            if state == .speechalternative, let language {
                preferences.languages.choose(.appleSpeech, for: language, table: preferences.table)
            }
            switch state {
            case .speakersarriving: preferences.wantedSpeakerModel = nemotron
            case .speakersready: preferences.speakerModel = nemotron
            case .speakerscommunity: preferences.speakerModel = community
            case .transfers, .transferfailed: preferences.wantedSpeakerModel = community
            case .summariesother: preferences.summaryWriter = .downloaded(ModelCatalogue.summaryGemma)
            case .summariesarriving: preferences.wantedSummaryModel = ModelCatalogue.summaryBonsai
            default: break
            }
            if !state.isAlone { preferences.setupStep = state.step }
        }
    }
}

#Preview("Language") { SetupDebugHost(state: .language) }
#Preview("Language (none)") { SetupDebugHost(state: .languagenone) }
#Preview("Transcription") { SetupDebugHost(state: .speech) }
#Preview("Transcription (metered)") { SetupDebugHost(state: .speechmetered) }
#Preview("Transcription (Apple)") { SetupDebugHost(state: .speechapple) }
#Preview("Transcription (alternative)") { SetupDebugHost(state: .speechalternative) }
#Preview("Transcription (storage)") { SetupDebugHost(state: .speechstorage) }
#Preview("Transcription (ready)") { SetupDebugHost(state: .speechready) }
#Preview("Find speakers") { SetupDebugHost(state: .speakers) }
#Preview("Summaries") { SetupDebugHost(state: .summariesoff) }
#Preview("Downloads") { SetupDebugHost(state: .transfers) }
#endif
