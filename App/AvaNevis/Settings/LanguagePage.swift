import AVCore
import SwiftUI

/// One chosen language: its model, the others that know it, and Delete. It works on the saved
/// languages or on the draft of first launch.
struct LanguagePage: View {
    let language: String
    @Binding var settings: LanguageSettings
    /// Called when a download the person agreed to starts.
    var onAgree: () -> Void = {}
    /// Called when a model has been taken for the language.
    var onUse: (EngineID) -> Void = { _ in }
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.dismiss) private var dismiss
    @State private var assets = AssetStates()
    @State private var deletion = LanguageDeletion()
    @State private var setUp: LanguageModels.Choice?

    private var device: String { SettingsDependencies.deviceName }
    private var name: String { LanguageNames.name(language) }
    private var models: LanguageModels { LanguageModels(language, settings: settings, table: preferences.table) }
    private var context: LanguageDeletion.Context {
        LanguageDeletion.Context(settings: $settings, services: services, dependencies: dependencies, preferences: preferences)
    }

    var body: some View {
        let table = preferences.table
        let models = models
        let listed = ([models.current].compactMap(\.self) + models.others).map(\.asset)
        SetupPage {
            if table.isUnsupported(language) {
                StatusLine(
                    text: LanguageNames.waits(language, device: device) + " " + String(localized: "Recordings are saved and wait."),
                    tone: .warning
                )
            } else {
                if let current = models.current {
                    currentModel(current)
                    // Never another model without a word.
                    if let chosen = settings.chosen[language], chosen != current.engine {
                        StatusLine(
                            text: String(localized: "\(LanguageNames.engine(chosen)) isn’t available for \(name) on this \(device), so \(LanguageNames.engine(current.engine)) is used."),
                            tone: .warning
                        )
                    }
                } else if table.apple == nil {
                    ProgressView("Checking what is installed").frame(maxWidth: .infinity)
                }
                if settings.languages.count > 1 {
                    if settings.usual == language {
                        Text("Your usual language").foregroundStyle(AvaTheme.secondary)
                    } else {
                        Button("Set as usual language") { settings.setUsual(language) }.contentButton(.secondary, maxWidth: .infinity)
                    }
                }
                if !models.others.isEmpty { others(models.others) }
            }
            if let notice = deletion.notice { StatusLine(text: notice, tone: .warning) }
            Button("Remove \(name)", role: .destructive) { Task { await deletion.delete(language, context) } }
                .contentButton(.destructive, maxWidth: .infinity)
                .deletionQuestion(deletion, for: language, context)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await preferences.readSystemLanguages(services.transcription) }
        .task(id: listed) {
            await assets.follow(listed, services: services, speech: dependencies.speech, details: dependencies.modelDetails)
        }
        .onChange(of: settings.languages.contains(language)) { _, isThere in
            if !isThere { dismiss() }
        }
        .sheet(item: $setUp) { choice in
            NavigationStack {
                SpeechAssetScreen(
                    asset: choice.asset, languages: [language],
                    note: String(localized: "\(name) will use \(LanguageNames.engine(choice.engine)) once it’s downloaded."),
                    showsModelName: true,
                    onAgree: { agreed(to: choice) }
                )
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { setUp = nil } } }
            }
        }
    }

    private func row(_ choice: LanguageModels.Choice, isChosen: Bool) -> some View {
        let state = assets.states[choice.asset]
        return ModelRow(
            name: LanguageNames.engine(choice.engine), detail: AllModels.detail(choice.engine, bytes: assets.bytes(of: choice.asset)),
            isTall: state?.needsWidth == true
        ) {
            ChoiceStatusLine(status: ChoiceStatus(state: state, isPartly: assets.partly.contains(choice.asset), isChosen: isChosen))
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap, content: content)
            .padding(AvaTheme.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .noticeShell()
    }

    /// With the choices of these settings, which in a draft are its own.
    private var weakTable: EngineTable {
        var table = preferences.table
        table.chosen = settings.chosen
        return table
    }

    /// The model, and until it can be used, its consent, progress or failure.
    @ViewBuilder private func currentModel(_ current: LanguageModels.Choice) -> some View {
        card { row(current, isChosen: true) }
        if let state = assets.states[current.asset], !state.isUsable {
            if case .appleSpeech(let code) = current.asset {
                SpeechSetup(language: code, model: SpeechLanguageModel(speech: dependencies.speech, deviceName: device, services: services, preferences: preferences)) {
                    // Remembered, so that the pack can be removed also after the language is.
                    if !preferences.speechPackLanguages.contains(code) { preferences.speechPackLanguages.append(code) }
                    onAgree()
                }
                .id(current.asset)
            } else if let model = AssetStates.model(of: current.asset) {
                DownloadSetup(
                    model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences),
                    title: current.asset == .parakeet ? nil : LanguageNames.asset(current.asset, languages: [language]),
                    languages: [language], onAgree: onAgree
                )
                .id(current.asset)
            }
        }
        if weakTable.isWeak(language) { StatusLine(text: LanguageNames.weak, tone: .warning) }
    }

    private func others(_ choices: [LanguageModels.Choice]) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text("Other models").foregroundStyle(AvaTheme.secondary).accessibilityAddTraits(.isHeader)
            ForEach(choices) { choice in
                card {
                    row(choice, isChosen: false)
                    let state = assets.states[choice.asset]
                    if state?.isUsable == true {
                        Button("Use for \(name)") { use(choice.engine) }.contentButton(.secondary, maxWidth: .infinity)
                    } else if state?.isArriving == true {
                        // Agreed to for another language. The page that opens says what happens and how far it is.
                        Button("Use for \(name) once downloaded") {
                            agreed(to: choice)
                            setUp = choice
                        }
                        .contentButton(.secondary, maxWidth: .infinity)
                    } else {
                        Button(LanguageRows.downloadButton(name, bytes: assets.bytes(of: choice.asset))) { setUp = choice }
                            .contentButton(.secondary, maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private func use(_ engine: EngineID) {
        LanguageSwitches.shared.end(language)
        settings.choose(engine, for: language, table: preferences.table)
        onUse(engine)
    }

    /// The download starts now. The model is taken when it is there.
    private func agreed(to choice: LanguageModels.Choice) {
        onAgree()
        let (language, settings, preferences, onUse) = (language, $settings, preferences, onUse)
        let services = services
        let speech = dependencies.speech
        LanguageSwitches.shared.wait(for: language) {
            await AssetStates.stream(of: choice.asset, services: services, speech: speech)
        } use: {
            settings.wrappedValue.choose(choice.engine, for: language, table: preferences.table)
            onUse(choice.engine)
        }
    }
}
