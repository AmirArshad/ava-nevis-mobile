#if DEBUG
import AVCore
import AVModels
import SwiftUI

/// Shows one scripted screen. Launch with `-SettingsPreview <page>`; the root
/// view must return this host when `SettingsDebugHost.isRequested`.
struct SettingsDebugHost: View {
    enum Page: String, CaseIterable {
        case settings, languages, persian, licences
        /// The page behind "Set up AvaNevis", and where nothing can write summaries.
        case setupsteps, setupstepslow
        /// The Languages page with several languages, and with a choice kept from before.
        case languagesmany, languageskept
        /// The consent for the download of one language.
        case tinyasr
        /// One language's page, and the list of every model.
        case languagepage, allmodels
        /// Settings with the longest values: one language with its country, and three with downloads to come.
        case settingslong, settingsthree
        /// Settings further down.
        case settingsmiddle, settingsend
        /// The end, with everything unfolded.
        case settingsopen
        case consent, storage, waiting, downloading, verifying, preparing, failed, partial, ready, update, updatepartial
        /// The models that find speakers.
        case speakers, speakersready
        /// The second speaker model: alone, with Community-1 already there, chosen.
        case nemotron, nemotronmore, nemotronchosen
        /// Community-1 installed and none chosen, as a stopped Nemotron 3 download leaves it.
        case speakersunchosen
        /// The chooser of the summary model: nothing set up, one ready and chosen, too little memory.
        case summarymodels, summarymodelsready, summarymodelslow
        /// The system's model turned off, and getting ready.
        case summaryappleoff, summaryapplepreparing
        /// The setup of one summary model: to agree to, downloading, chosen.
        case summaryconsent, summarydownload, summarychosen
        case speech, speechlanguage, speechprogress, speechready
        /// The compact row of downloads: one running, one waiting, one failed, several, the system's.
        case transferrow, transferwaiting, transferfailed, transfers, transferspeech
        case lock, lockrecording
        /// Unlocks once, with a sheet open. Leave for 15 seconds and return.
        case lockreturn
    }

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-SettingsPreview") }

    private let page: Page
    @State private var script: SettingsScript
    @State private var attention: NeedsAttentionModel

    init(page: Page? = nil) {
        let page = page ?? UserDefaults.standard.string(forKey: "SettingsPreview").flatMap(Page.init) ?? .settings
        self.page = page
        let script = Self.script(page)
        _script = State(initialValue: script)
        _attention = State(initialValue: NeedsAttentionModel(services: script.services))
    }

    var body: some View {
        content
            .environment(script.preferences)
            .environment(script.services)
            .environment(script.dependencies)
            .environment(attention)
            .environment(\.summaryProbe, page == .setupstepslow
                ? SummaryProbe(fit: .tooLittleMemory, apple: { .deviceNotEligible }) : SummaryProbe(fit: .fits, apple: { .ready }))
            .tint(AvaTheme.accent)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .settings, .settingslong, .settingsthree, .persian, .settingsmiddle, .settingsend, .settingsopen:
            TabView(selection: .constant(3)) {
                Tab("Record", systemImage: "mic", value: 0) { Color(.background) }
                Tab("Import", systemImage: "tray.and.arrow.down", value: 1) { Color(.background) }
                Tab("Library", systemImage: AppTab.librarySymbol, value: 2) { Color(.background) }
                Tab("Settings", systemImage: "gearshape", value: 3) { SettingsScreen(startsUnfolded: page == .settingsopen) }
            }
            .task {
                if page == .settingsmiddle { await Self.scroll(to: 0.5) }
                if page == .settingsend || page == .settingsopen { await Self.scroll(to: 1) }
            }
        case .setupsteps, .setupstepslow: NavigationStack { SetupStepsPreview() }
        case .languages, .languagesmany, .languageskept: NavigationStack { LanguagesScreen() }
        case .tinyasr:
            NavigationStack {
                SpeechAssetScreen(asset: .tinyASR(TinyASRLanguage.entry(for: "fa")?.model ?? ModelCatalogue.parakeetV3), languages: ["fa"])
            }
        case .languagepage:
            NavigationStack { LanguagePage(language: "de", settings: Bindable(script.preferences).languages) }
        case .allmodels: NavigationStack { AllModelsScreen() }
        case .licences: NavigationStack { LicencesScreen() }
        case .speech, .speechlanguage, .speechprogress, .speechready:
            NavigationStack { SpeechSetupScreen(language: "en-GB") }
        case .speakers, .speakersready, .nemotronchosen, .speakersunchosen: NavigationStack { SpeakerSetupScreen() }
        case .nemotron, .nemotronmore: NavigationStack { ModelChoicePage(model: ModelCatalogue.speakersNemotron) }
        case .summarymodels, .summarymodelsready: NavigationStack { SummaryModelScreen(fit: .fits) }
        case .summarymodelslow: NavigationStack { SummaryModelScreen(fit: .tooLittleMemory) }
        case .summaryappleoff: NavigationStack { SummaryModelScreen(fit: .fits, readApple: { .turnedOff }) }
        case .summaryapplepreparing: NavigationStack { SummaryModelScreen(fit: .fits, readApple: { .notReady }) }
        case .summaryconsent, .summarydownload, .summarychosen: NavigationStack { ModelChoicePage(model: ModelCatalogue.summaryGemma) }
        case .lock, .lockrecording: SettingsScreen().appLock()
        case .lockreturn:
            SettingsScreen()
                .sheet(isPresented: .constant(true)) { Text("Private text in a sheet").font(.title) }
                .appLock()
        default: NavigationStack { SpeechAssetScreen(asset: .parakeet) }
        }
    }

    /// Rows get their heights as they come into view, so it takes a few goes.
    private static func scroll(to part: CGFloat) async {
        func list(in view: UIView) -> UICollectionView? { view as? UICollectionView ?? view.subviews.lazy.compactMap(list).first }
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(200))
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            guard let list = windows.lazy.compactMap(list).first else { continue }
            let insets = list.adjustedContentInset
            let range = max(0, list.contentSize.height + insets.top + insets.bottom - list.bounds.height)
            list.contentOffset.y = range * part - insets.top
        }
    }

    private static func script(_ page: Page) -> SettingsScript {
        let total: Int64 = 632_169_729
        let received: Int64 = 187_400_000
        switch page {
        case .settings, .setupsteps, .setupstepslow, .settingsmiddle, .settingsend, .settingsopen, .languages, .licences, .tinyasr:
            return SettingsScript()
        case .languagepage, .allmodels:
            return SettingsScript(models: ScriptedModelStore(.ready)) {
                for language in ["de", "fa"] { $0.languages.add(language) }
            }
        case .settingslong:
            return SettingsScript(models: ScriptedModelStore(.failed(code: "", message: "The download stopped: the source could not be reached."))) {
                $0.languages.add("en-GB")
            }
        case .settingsthree:
            return SettingsScript { for language in ["en-GB", "de", "fa"] { $0.languages.add(language) } }
        case .persian:
            return SettingsScript(models: ScriptedModelStore(.ready)) {
                $0.languages.add("fa")
                $0.languages.add("en")
            }
        case .languagesmany:
            return SettingsScript(models: ScriptedModelStore(.ready)) {
                for language in ["fa", "en", "de", "ja", "he", "zu"] { $0.languages.add(language) }
            }
        case .languageskept:
            return SettingsScript(models: ScriptedModelStore(.ready)) { $0.keep(engine: .parakeetV3, language: "fa") }
        case .consent, .speakers, .nemotron, .summarymodels, .summarymodelslow, .summaryconsent,
             .summaryappleoff, .summaryapplepreparing: return SettingsScript()
        case .speakersunchosen:
            return SettingsScript(models: ScriptedModelStore(separate: [ModelCatalogue.speakers: .ready]))
        case .nemotronmore: return SettingsScript(models: ScriptedModelStore(separate: [ModelCatalogue.speakers: .ready]))
        case .nemotronchosen:
            return SettingsScript(models: ScriptedModelStore(separate: [
                ModelCatalogue.speakers: .ready, ModelCatalogue.speakersNemotron: .ready,
            ])) { $0.speakerModel = ModelCatalogue.speakersNemotron }
        case .summarydownload:
            return SettingsScript(models: ScriptedModelStore(separate: [
                ModelCatalogue.summaryGemma: .downloading(receivedBytes: 1_800_000_000, totalBytes: 4_590_807_392, fraction: 0.39),
            ]))
        case .summarymodelsready, .summarychosen:
            return SettingsScript(models: ScriptedModelStore(separate: [ModelCatalogue.summaryGemma: .ready])) {
                $0.summaryWriter = .downloaded(ModelCatalogue.summaryGemma)
            }
        case .storage: return SettingsScript(storage: ScriptedStorage(free: 640_000_000))
        case .waiting: return SettingsScript(models: ScriptedModelStore(.waiting(.waitingForWiFi)))
        case .downloading:
            return SettingsScript(models: ScriptedModelStore(
                .downloading(receivedBytes: received, totalBytes: total, fraction: Double(received) / Double(total))
            ))
        case .verifying: return SettingsScript(models: ScriptedModelStore(.verifying))
        case .preparing: return SettingsScript(models: ScriptedModelStore(.preparing))
        case .failed:
            return SettingsScript(models: ScriptedModelStore(
                .failed(code: "MODEL_DOWNLOAD_FAILED",
                        message: "The download stopped: the source could not be reached. What has arrived is kept. Try again to continue."),
                staged: received
            ))
        case .partial: return SettingsScript(models: ScriptedModelStore(staged: received))
        case .ready, .speakersready: return SettingsScript(models: ScriptedModelStore(.ready))
        case .update: return SettingsScript(models: ScriptedModelStore(.updateRequired))
        case .updatepartial: return SettingsScript(models: ScriptedModelStore(.updateRequired, staged: received))
        case .speech, .speechlanguage: return SettingsScript()
        case .transferrow:
            return SettingsScript(models: ScriptedModelStore(
                .downloading(receivedBytes: received, totalBytes: total, fraction: Double(received) / Double(total))
            ))
        case .transferwaiting: return SettingsScript(models: ScriptedModelStore(.waiting(.waitingForWiFi)))
        case .transferfailed:
            return SettingsScript(models: ScriptedModelStore(
                .failed(code: "MODEL_DOWNLOAD_FAILED", message: "The download stopped: the source could not be reached."),
                staged: received
            ))
        case .transfers:
            return SettingsScript(models: ScriptedModelStore(separate: [
                ModelCatalogue.parakeetV3: .downloading(receivedBytes: received, totalBytes: total, fraction: 0.3),
                ModelCatalogue.speakers: .waiting(.waitingForWiFi),
            ]))
        case .transferspeech:
            return SettingsScript(speech: ScriptedSpeech(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0.42)))
        case .speechprogress:
            return SettingsScript(speech: ScriptedSpeech(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0.42)))
        case .speechready: return SettingsScript(speech: ScriptedSpeech(.ready))
        case .lock:
            return SettingsScript { $0.appLockEnabled = true }
        case .lockreturn:
            return SettingsScript(authenticator: ScriptedAuthenticator(answers: [.success])) { $0.appLockEnabled = true }
        case .lockrecording:
            return SettingsScript(recorder: RecorderStatus(
                phase: .recording, sessionID: CaptureSessionID(), startedAt: .now, capturedDuration: 754, audioArriving: true
            )) { $0.appLockEnabled = true }
        }
    }
}

#Preview("Settings") { SettingsDebugHost(page: .settings) }
#Preview("Consent") { SettingsDebugHost(page: .consent) }
#Preview("Downloading") { SettingsDebugHost(page: .downloading) }
#Preview("Failed") { SettingsDebugHost(page: .failed) }
#Preview("Partly downloaded") { SettingsDebugHost(page: .partial) }
#Preview("Update required") { SettingsDebugHost(page: .update) }
#Preview("Language pack") { SettingsDebugHost(page: .speech) }

private struct SetupStepsPreview: View {
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        SetupOverview(
            assets: AssetStates(),
            models: (SpeakerModels.offered + ModelCatalogue.summaryModels).map {
                ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
            },
            facts: SetupFacts()
        )
    }
}
#endif
