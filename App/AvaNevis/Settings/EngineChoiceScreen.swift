import AVCore
import SwiftUI

struct EngineChoiceScreen: View {
    /// Chooses for one file. `nil` chooses for new recordings, in Settings.
    var file: (any EngineChoices)?
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let choices = file ?? preferences
        EngineChoiceForm(model: EngineChoiceModel(
            transcription: services.transcription, preferences: choices, deviceName: SettingsDependencies.deviceName
        ), choices: choices, isForFile: file != nil)
        .navigationTitle("Engine")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct EngineChoiceForm: View {
    @State var model: EngineChoiceModel
    let choices: any EngineChoices
    /// An engine is set up in Settings, never from the choice for one file.
    let isForFile: Bool
    /// Where a choice leads when the engine cannot work yet.
    @State private var setup: Route?
    @State private var needsLanguage = false

    private struct Route: Hashable, Identifiable {
        var engine: EngineID
        var id: EngineID { engine }
    }

    var body: some View {
        Form {
            Group {
                Section {
                    if let message = model.unsupportedLanguageMessage { StatusLine(text: message, tone: .warning) }
                    choiceRow(isChosen: choices.transcriptionEngine == nil, action: { model.chooseNone() }) {
                        Text("No engine for now").font(.headline)
                        Text(isForFile ? "The recording is saved and waits until you choose one." : "Recordings are saved and wait until you choose one.")
                            .foregroundStyle(AvaTheme.secondary)
                    }
                } footer: {
                    if !isForFile, choices.transcriptionEngine != nil { Text(model.summary) }
                }
                ForEach(model.engines) { engine in
                    Section { engineRows(engine) } footer: {
                        VStack(alignment: .leading, spacing: AvaTheme.gap) {
                            Text(engine.summary)
                            // An engine that detects the language says so in its summary.
                            if !engine.languages.isEmpty { Text("\(engine.languages.count) languages and regions") }
                        }
                        .foregroundStyle(AvaTheme.secondary)
                    }
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .task { await model.load() }
        .navigationDestination(item: $setup) { route in
            if route.engine == .appleSpeech {
                SpeechSetupScreen(choosesEngine: true)
            } else {
                ModelSetupScreen(engine: route.engine)
            }
        }
        .navigationDestination(isPresented: $needsLanguage) {
            LanguageScreen(engine: .appleSpeech, file: choices) { choices.transcriptionEngine = .appleSpeech }
        }
    }

    @ViewBuilder private func engineRows(_ engine: EngineDescriptor) -> some View {
        let wording = model.wording(for: engine.id)
        let details = VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text(engine.name).font(.headline)
            StatusLine(text: wording.text, tone: wording.tone, symbol: wording.symbol).font(AvaTheme.metadata)
        }
        switch model.availability[engine.id] {
        case .unsupportedDevice?:
            // Not a button, and not greyed out: the row says why.
            details.accessibilityElement(children: .combine)
        default:
            choiceRow(isChosen: choices.transcriptionEngine == engine.id, action: { choose(engine.id) }) { details }
            if !isForFile {
                Button { setup = Route(engine: engine.id) } label: {
                    LabeledContent("Setup") { Image(systemName: "chevron.forward").font(.footnote.bold()).accessibilityHidden(true) }
                }
                .foregroundStyle(AvaTheme.ink)
                .accessibilityLabel("Set up \(engine.name)")
            }
        }
    }

    private func choiceRow(
        isChosen: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: AvaTheme.gap) { label() }
                Spacer(minLength: AvaTheme.gap)
                if isChosen { Image(systemName: "checkmark").foregroundStyle(AvaTheme.accent).accessibilityHidden(true) }
            }
            .contentShape(.rect)
        }
        .foregroundStyle(AvaTheme.ink)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func choose(_ engine: EngineID) {
        Task {
            switch await model.choose(engine) {
            case .needsLanguage where isForFile: needsLanguage = true
            case .needsSetup where isForFile: break
            case .needsSetup, .needsLanguage: setup = Route(engine: engine)
            case .chosen, .unavailable: break
            }
        }
    }
}

/// Searchable list of languages. Those no engine has can be picked too, and are
/// answered plainly.
struct LanguageScreen: View {
    /// Lists this engine's languages. `nil` lists every engine's.
    var engine: EngineID?
    /// Chooses for one file. `nil` chooses for new recordings, in Settings.
    var file: (any EngineChoices)?
    /// A language that the engine has was chosen.
    var onChoose: () -> Void = {}
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let choices = file ?? preferences
        LanguageList(engine: engine, model: EngineChoiceModel(
            transcription: services.transcription, preferences: choices, deviceName: SettingsDependencies.deviceName
        ), choices: choices, onChoose: onChoose)
        .navigationTitle("Language")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LanguageList: View {
    let engine: EngineID?
    @State var model: EngineChoiceModel
    let choices: any EngineChoices
    let onChoose: () -> Void
    @State private var lists: EngineChoiceModel.LanguageLists?
    @State private var search = ""
    @State private var unsupported: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Group {
                if engine != .appleSpeech, choices.transcriptionEngine != .appleSpeech, search.isEmpty {
                    Section {
                        row(String(localized: "Detect automatically"), isChosen: choices.transcriptionLanguage == nil) {
                            await model.chooseLanguage(nil)
                            dismiss()
                        }
                    } footer: {
                        Text("Parakeet v3 detects the language automatically. Choosing one only labels it.")
                    }
                }
                if let lists {
                    section("Available on this \(model.deviceName)", lists.supported, isSupported: true)
                    section("Not available on this \(model.deviceName) yet", lists.others, isSupported: false)
                } else {
                    ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading languages")
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .searchable(text: $search, prompt: "Search languages")
        .task {
            await model.load()
            lists = await model.languages(for: engine)
        }
        .alert(
            "This language isn’t available yet",
            isPresented: Binding { unsupported != nil } set: { if !$0 { unsupported = nil } },
            presenting: unsupported
        ) { _ in
            Button("OK") { dismiss() }
        } message: { Text($0) }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ codes: [String], isSupported: Bool) -> some View {
        let shown = codes.filter { search.isEmpty || LanguageNames.name($0).localizedStandardContains(search) }
        if !shown.isEmpty {
            Section(title) {
                ForEach(shown, id: \.self) { code in
                    row(LanguageNames.name(code), isChosen: choices.transcriptionLanguage == code) {
                        await model.chooseLanguage(code)
                        if isSupported {
                            onChoose()
                            dismiss()
                        } else {
                            unsupported = message(code)
                        }
                    }
                }
            }
        }
    }

    private func message(_ code: String) -> String {
        model.unsupportedLanguageMessage
            ?? String(localized: "This engine doesn’t support \(LanguageNames.name(code)). Choose another engine or language.")
    }

    private func row(_ name: String, isChosen: Bool, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            HStack {
                Text(name)
                Spacer()
                if isChosen { Image(systemName: "checkmark").foregroundStyle(AvaTheme.accent).accessibilityHidden(true) }
            }.contentShape(.rect)
        }
        .foregroundStyle(AvaTheme.ink)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
