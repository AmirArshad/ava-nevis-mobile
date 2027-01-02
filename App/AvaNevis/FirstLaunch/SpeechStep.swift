import AVCore
import SwiftUI

/// What the chosen language needs, and what the page about it shows. Pure.
struct SetupSpeech: Equatable {
    enum Content: Equatable {
        case chooseLanguage
        /// The system has not said yet what it offers, or the files have not been looked at.
        case checking
        case unsupported(String)
        /// Its download, not agreed to or on its way.
        case download(SpeechAsset, isArriving: Bool)
        case ready(isApple: Bool)
    }

    /// `nil`: none is chosen, or an earlier version chose a model without one.
    var language: String?
    /// The files it needs. `nil` where nobody takes it.
    var asset: SpeechAsset?

    init(_ settings: LanguageSettings, table: EngineTable) {
        let request = settings.request(for: settings.usual.map(LanguagePick.language), table: table)
        language = request?.language
        asset = request?.asset
    }

    /// - Parameter state: of its files. `nil`: not known yet.
    func content(_ state: ModelSetupState?, table: EngineTable) -> Content {
        guard let asset else {
            guard let language else { return .chooseLanguage }
            if table.isUnsupported(language) { return .unsupported(language) }
            // An earlier version could be told to use no model. Choosing the language again ends that.
            return table.apple == nil ? .checking : .chooseLanguage
        }
        guard let state else { return .checking }
        if state.isUsable {
            if case .appleSpeech = asset { return .ready(isApple: true) }
            return .ready(isApple: false)
        }
        return .download(asset, isArriving: state.isArriving)
    }

    var title: String { ConsentWords.heading(languages: language.map { [$0] } ?? []) }

    var readyLine: String {
        name.map { String(localized: "\($0) is ready") } ?? String(localized: "Transcription is ready")
    }

    /// Without its country, as in the status line of a recording.
    private var name: String? { language.map { LanguageNames.name(LanguageNames.base($0)) } }
}

/// The download that turns the chosen language into text.
struct SpeechStep: View {
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @State private var assets = AssetStates()
    @State private var isChoosing = false
    /// What the card of the download shows, read before the card is shown.
    @State private var prepared: Prepared?
    /// Another model for the language, with a size, in place of Apple's pack.
    @State private var alternative: Alternative?

    /// With the language it was offered for: the usual one can be changed in another window
    /// before the download is agreed to.
    private struct Alternative: Identifiable {
        let choice: LanguageModels.Choice
        let language: String
        var id: String { language }
    }

    private enum Prepared {
        case pack(SpeechAsset, SpeechLanguageModel)
        case model(SpeechAsset, ModelSetupModel)

        var asset: SpeechAsset {
            switch self {
            case .pack(let asset, _), .model(let asset, _): asset
            }
        }
    }

    private var device: String { SettingsDependencies.deviceName }
    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }
    private var speech: SetupSpeech { SetupSpeech(preferences.languages, table: preferences.table) }

    private var alternatives: [LanguageModels.Choice] {
        guard case .appleSpeech? = speech.asset, let language = speech.language else { return [] }
        return LanguageModels(language, settings: preferences.languages, table: preferences.table).others
    }

    var body: some View {
        let speech = speech
        let content = speech.content(speech.asset.flatMap { assets.states[$0] }, table: preferences.table)
        SetupFrame(
            .speech,
            title: flow != nil ? String(localized: "Transcription") : speech.title,
            action: action(content),
            secondaryAction: secondaryAction(content)
        ) {
            switch content {
            case .chooseLanguage:
                Text(flow != nil ? "Choose a language for transcription." : "Choose the language you record to see what it needs.")
                    .foregroundStyle(AvaTheme.secondary)
            case .checking:
                ProgressView("Checking what is installed").frame(maxWidth: .infinity)
            case .unsupported(let language):
                LanguageLimits(language: language)
                Text("You can still record audio.").foregroundStyle(AvaTheme.secondary)
            case .download(let asset, let isArriving):
                if let prepared, prepared.asset == asset {
                    if flow == nil {
                        Text("You can record while it downloads.").foregroundStyle(AvaTheme.secondary)
                    }
                    if let language = speech.language { LanguageLimits(language: language) }
                    consent(prepared, speech).consentInFooter().id(asset)
                    if flow != nil, !isArriving {
                        Text("You can record while it downloads.")
                            .font(.subheadline)
                            .foregroundStyle(AvaTheme.secondary)
                    }
                    if !isArriving, !alternatives.isEmpty, let language = speech.language {
                        if flow != nil {
                            DisclosureGroup("Other transcription options") {
                                VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                                    ForEach(alternatives) { offer($0, for: language) }
                                }
                                .padding(.top, AvaTheme.gap)
                            }
                            .tint(AvaTheme.accent)
                            .frame(minHeight: AvaTheme.target)
                        } else {
                            ForEach(alternatives) { offer($0, for: language) }
                        }
                    }
                } else {
                    // The same wait as for the files: one, and then the whole page.
                    ProgressView("Checking what is installed").frame(maxWidth: .infinity)
                }
            case .ready(let isApple):
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    StatusLine(text: speech.readyLine, tone: .success)
                    Group {
                        if isApple { Text("Apple Speech · On device") }
                        Text("Works offline.")
                    }
                    .foregroundStyle(AvaTheme.secondary)
                    .besideRowSymbol()
                }
                if let language = speech.language { LanguageLimits(language: language) }
            }
        }
        .languageSheet(isPresented: $isChoosing, selection: speech.language) { language in
            SetupLanguages.save(language, in: preferences)
            flow?.pickedLanguage = language
        }
        .sheet(item: $alternative) { offered in
            SpeechAssetSetupSheet(asset: offered.choice.asset, language: offered.language) {
                use(offered.choice, for: offered.language, isAgreed: true)
            }
        }
        .task { await preferences.readSystemLanguages(services.transcription) }
        // Beside the look at the files below, not after it.
        .task(id: speech.asset) { await prepare(speech.asset) }
        .task(id: [speech.asset].compactMap(\.self) + alternatives.map(\.asset)) {
            await assets.follow(
                [speech.asset].compactMap(\.self) + alternatives.map(\.asset), services: services, speech: dependencies.speech
            )
        }
    }

    private func action(_ content: SetupSpeech.Content) -> SetupAction? {
        switch content {
        case .chooseLanguage: SetupAction(title: String(localized: "Choose language")) { isChoosing = true }
        case .unsupported: SetupAction(title: String(localized: "Choose another language")) { isChoosing = true }
        case .ready, .download(_, isArriving: true):
            SetupAction(
                title: flow == nil || SetupStep.speech.nextFirstLaunch == nil ? String(localized: "Done") : String(localized: "Continue")
            ) {
                if let flow {
                    flow.next(from: .speech, withoutTranscription: false)
                } else {
                    dismiss()
                }
            }
        case .checking, .download: nil
        }
    }

    private func secondaryAction(_ content: SetupSpeech.Content) -> SetupAction? {
        guard let flow else { return nil }
        switch content {
        case .ready, .download(_, isArriving: true):
            return nil
        case .chooseLanguage, .checking, .unsupported, .download(_, isArriving: false):
            return SetupAction(title: String(localized: "Record without transcription")) {
                flow.next(from: .speech, withoutTranscription: true)
            }
        }
    }

    /// The page goes on once a download is agreed to. Opened alone, it stays and shows it.
    private func agreed() {
        flow?.next(from: .speech, withoutTranscription: false)
    }

    private func prepare(_ asset: SpeechAsset?) async {
        guard let asset, prepared?.asset != asset else { return }
        let found: Prepared
        if case .appleSpeech(let code) = asset {
            let model = SpeechLanguageModel(speech: dependencies.speech, deviceName: device, services: services, preferences: preferences)
            await model.load(code)
            found = .pack(asset, model)
        } else if let id = AssetStates.model(of: asset) {
            let model = ModelSetupModel(model: id, services: services, dependencies: dependencies, preferences: preferences)
            await model.load()
            found = .model(asset, model)
        } else {
            return
        }
        if !Task.isCancelled { prepared = found }
    }

    @ViewBuilder private func consent(_ prepared: Prepared, _ speech: SetupSpeech) -> some View {
        let consentStyle: ConsentCardStyle = flow != nil ? .onboarding : .standard
        switch prepared {
        case .pack(let asset, let model):
            if case .appleSpeech(let code) = asset {
                SpeechSetup(language: code, model: model, consentStyle: consentStyle) {
                    // Remembered, so that the pack can be removed also after the language is.
                    if !preferences.speechPackLanguages.contains(code) { preferences.speechPackLanguages.append(code) }
                    agreed()
                }
            }
        case .model(_, let model):
            DownloadSetup(
                model: model, languages: speech.language.map { [$0] } ?? [],
                showsHeading: false, consentStyle: consentStyle, onAgree: agreed
            )
        }
    }

    /// Never taken by itself: the person sees both and chooses.
    private func offer(_ choice: LanguageModels.Choice, for language: String) -> some View {
        let state = assets.states[choice.asset]
        let name = LanguageNames.name(language)
        return SetupCard {
            ModelRow(
                name: LanguageNames.engine(choice.engine), detail: AllModels.detail(choice.engine, bytes: assets.bytes(of: choice.asset)),
                isTall: state?.needsWidth == true
            ) {
                ChoiceStatusLine(status: ChoiceStatus(state: state, isPartly: false, isChosen: false))
            }
            if state?.isUsable == true {
                Button("Use for \(name)") { use(choice, for: language, isAgreed: false) }.contentButton(.secondary, maxWidth: .infinity)
            } else {
                Button(LanguageRows.downloadButton(name, bytes: assets.bytes(of: choice.asset))) { alternative = Alternative(choice: choice, language: language) }
                    .contentButton(.secondary, maxWidth: .infinity)
                    .disabled(state == nil)
            }
        }
    }

    /// Taken at once, not when it has arrived: Apple's pack is not here either, and the choice
    /// holds when the app is closed meanwhile.
    private func use(_ choice: LanguageModels.Choice, for language: String, isAgreed: Bool) {
        alternative = nil
        LanguageSwitches.shared.end(language)
        preferences.languages.choose(choice.engine, for: language, table: preferences.table)
        if isAgreed { agreed() }
    }
}
