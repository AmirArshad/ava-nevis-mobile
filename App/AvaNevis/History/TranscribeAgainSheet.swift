import AVCore
import SwiftUI

/// Transcribes a saved recording, in the language it had or in another one. Leaving it
/// changes nothing.
struct TranscribeAgainSheet: View {
    let recording: Recording
    let actions: RecordingActions
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @State private var model: TranscribeAgainModel?

    var body: some View {
        NavigationStack {
            if let model { TranscribeAgainForm(model: model, actions: actions) }
        }
        .onAppear {
            if model == nil { model = TranscribeAgainModel(recording: recording, services: services, preferences: preferences) }
        }
        .modifier(TranscribeAgainDetents())
    }
}

/// Large text would leave the language out of sight in half a screen.
private struct TranscribeAgainDetents: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }
}

private struct TranscribeAgainForm: View {
    let model: TranscribeAgainModel
    let actions: RecordingActions
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @Environment(\.dismiss) private var dismiss
    @State private var assets = AssetStates()
    @State private var isSettingUp = false
    /// Kept while its sheet is open, where the download can end.
    @State private var settingUp: (asset: SpeechAsset, language: String?)?

    /// When the answers about the models have to be asked for again.
    private struct Question: Hashable {
        var requests: [TranscriptionRequest]
        var installed: [Bool]
    }

    private var recording: Recording { model.recording }
    private var hasTranscript: Bool { recording.engineRun != nil }
    private var listed: [SpeechAsset] { model.engines.compactMap(model.asset(of:)) }

    var body: some View {
        Form {
            Section {
                LanguageRow(selection: model.pick, label: String(localized: "Recording language")) { model.choose($0) }
            }
            .listRowBackground(AvaTheme.surface)
            Section {
                ForEach(model.engines, id: \.self) { row($0) }
            } footer: {
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    ForEach(notes, id: \.self) { Text(verbatim: $0) }
                }
                .foregroundStyle(AvaTheme.secondary)
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .safeAreaInset(edge: .bottom, spacing: 0) { buttons }
        .navigationTitle(hasTranscript ? "Transcribe again" : "Transcribe")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task { await model.load() }
        .task(id: Question(requests: model.requests, installed: listed.map { assets.states[$0]?.isUsable == true })) {
            await model.check()
        }
        .task(id: listed) { await assets.follow(listed, services: services, speech: dependencies?.speech) }
        .onChange(of: model.offeredAsset.flatMap { assets.states[$0] }) { _, state in model.heard(state) }
        .sheet(isPresented: $isSettingUp, onDismiss: {
            model.consentClosed(model.offeredAsset.flatMap { assets.states[$0] })
            Task { await model.check() }
        }) {
            if let settingUp { SpeechAssetSetupSheet(asset: settingUp.asset, language: settingUp.language) }
        }
    }

    /// Nothing downloads here: a missing model opens its consent.
    private func setUp(_ engine: EngineID) {
        guard let asset = model.asset(of: engine) else { return }
        model.offer(engine)
        settingUp = (asset, model.pick?.language)
        isSettingUp = true
    }

    private func row(_ engine: EngineID) -> some View {
        let asset = model.asset(of: engine)
        let state = asset.flatMap { assets.states[$0] }
        let isSelected = model.selected == engine
        let row = TranscribeAgainRow(availability: model.availability(of: engine), state: state, isSelected: isSelected)
        return Button {
            switch row {
            case .inUse, .onDevice: model.choose(engine)
            case .download, .setup: setUp(engine)
            case .checking, .unavailable: break
            }
        } label: {
            ModelRow(name: LanguageNames.engine(engine), detail: detail(engine, row: row), isTall: isTall(row)) {
                status(row, bytes: asset.flatMap(assets.bytes(of:))).font(AvaTheme.metadata)
            }
            .contentShape(.rect)
        }
        .disabled(row == .checking || isUnavailable(row))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func isTall(_ row: TranscribeAgainRow) -> Bool {
        switch row {
        case .setup(let state): state.needsWidth
        case .unavailable: true
        default: false
        }
    }

    private func isUnavailable(_ row: TranscribeAgainRow) -> Bool {
        if case .unavailable = row { true } else { false }
    }

    /// The size once: here for a model that is there, on the right for one that is not.
    private func detail(_ engine: EngineID, row: TranscribeAgainRow) -> String? {
        let reason: String
        switch engine {
        case .parakeetV3: reason = String(localized: "One download covers 25 languages")
        case .tinyASR: reason = String(localized: "Small download for the languages shown")
        case .appleSpeech:
            if case .download = row { return String(localized: "Apple doesn’t report the download size.") }
            reason = String(localized: "The system keeps this pack up to date")
            return String(localized: "Size unavailable") + " · " + reason
        default: return nil
        }
        if case .download = row { return reason }
        return ModelChoices.line(model.asset(of: engine).flatMap(assets.bytes(of:)), reason)
    }

    @ViewBuilder private func status(_ row: TranscribeAgainRow, bytes: Int64?) -> some View {
        switch row {
        case .checking: ChoiceStatusLine(status: .checking)
        case .inUse: ChoiceStatusLine(status: .chosen)
        case .onDevice: ChoiceStatusLine(status: .ready)
        case .download(let isNeeded):
            let words = isNeeded ? String(localized: "Download needed") : String(localized: "Download")
            let text = bytes.map { words + " · " + ModelSetupPresentation.bytes($0) } ?? words
            if isNeeded {
                MarkLine(symbol: "arrow.down", text: text)
            } else {
                MarkLine(symbol: "arrow.down.circle", text: text, symbolColor: AvaTheme.accent, textColor: AvaTheme.accent)
            }
        case .setup(let state): ModelStatus(state: state)
        case .unavailable(let reason):
            StatusLine(text: reason ?? String(localized: "Not available on this \(HistoryText.device)"), tone: .warning)
        }
    }

    private var buttons: some View {
        VStack(spacing: AvaTheme.groupGap) {
            if let engine = model.onlyMissing, let asset = model.asset(of: engine) {
                SetUpButton(name: LanguageNames.asset(asset, languages: model.pick?.language.map { [$0] } ?? [])) {
                    setUp(engine)
                }
            }
            Button(hasTranscript ? "Transcribe again" : "Transcribe") {
                Task { await model.start(actions) }
            }
            .contentButton(.primary, maxWidth: .infinity)
            .disabled(!model.canStart)
        }
        .frame(maxWidth: AvaTheme.columnWidth)
        .padding(AvaTheme.inset)
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
    }

    private var notes: [String] {
        let device = HistoryText.device
        var notes: [String] = []
        if let language = model.pick?.language {
            if preferences.table.isUnsupported(language) { notes.append(LanguageNames.waits(language, device: device)) }
            if model.selected == .tinyASR, TinyASRLanguage.entry(for: language, in: preferences.table.tiny)?.isWeak == true {
                notes.append(LanguageNames.weak)
            }
        }
        if hasTranscript {
            // True with and without hand-made changes: with them, the next question offers to keep the old one.
            notes.append(String(localized: "Replaces the current transcript once saved. Audio is transcribed on this \(device) and stays here."))
        } else if recording.audioOnly {
            notes.append(String(localized: "Saved as audio only. Audio is transcribed on this \(device) and stays here."))
        } else {
            notes.append(String(localized: "Audio is transcribed on this \(device) and stays here."))
        }
        return notes
    }
}
