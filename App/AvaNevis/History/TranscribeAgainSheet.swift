import AVCore
import SwiftUI

/// The language a saved recording is transcribed in, and whether that can be done.
@MainActor
@Observable
final class TranscribeAgainModel {
    let recording: Recording
    private var chosen: LanguagePick?
    private(set) var engines: [EngineDescriptor] = []
    /// With what was asked: the answer about another choice says nothing.
    private var answer: (request: TranscriptionRequest, availability: EngineAvailability)?
    @ObservationIgnored private var isChosen = false
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let checking = NewestAnswer()

    init(recording: Recording, services: AppServices, preferences: AppPreferences) {
        self.recording = recording
        self.services = services
        self.preferences = preferences
    }

    /// What is shown is what is asked for, also when the languages change meanwhile.
    var pick: LanguagePick? { chosen.flatMap { preferences.languages.valid($0, preferences.table) } }

    var request: TranscriptionRequest? {
        guard let pick else { return nil }
        // Asked for now: a choice of "no engine" for new recordings does not stand in the way.
        if let request = preferences.request(for: pick), request.engine != .unassigned { return request }
        return switch pick {
        case .automatic: TranscriptionRequest(engine: .parakeetV3)
        case .language(let language): preferences.table.request(for: language)
        }
    }

    var availability: EngineAvailability? { answer.flatMap { $0.request == request ? $0.availability : nil } }

    var canStart: Bool { availability == .ready || availability == .needsSetup }

    /// What has to be downloaded first.
    var missing: SpeechAsset? { availability == .needsSetup ? request?.asset : nil }

    func choose(_ pick: LanguagePick) {
        isChosen = true
        chosen = pick
    }

    /// The language the recording was asked in or transcribed in, never the phone's. It never
    /// takes the place of one that was chosen meanwhile.
    func load() async {
        engines = await services.transcription.engines()
        await preferences.readSystemLanguages(services.transcription)
        var had = recording.transcriptionRequest?.pick
        if had == nil { had = (try? await services.library.transcript(for: recording.id))?.pick }
        guard !isChosen else { return }
        chosen = preferences.languages.valid(had, preferences.table)
    }

    /// Call for each new `request`, and when a download may have ended.
    func check() async {
        guard let request, request.engine != .unassigned else { return }
        await checking.ask {
            await services.transcription.availability(of: request.engine, language: request.language)
        } use: { answer = (request, $0) }
    }
}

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

    /// When the answer about the engine has to be asked for again.
    private struct Question: Hashable {
        var request: TranscriptionRequest?
        var isInstalled: Bool
    }

    private var recording: Recording { model.recording }
    private var hasTranscript: Bool { recording.engineRun != nil }
    private var asset: SpeechAsset? { model.request?.asset }

    var body: some View {
        Form {
            Section {
                LanguageRow(selection: model.pick, label: String(localized: "Recording language")) { model.choose($0) }
                if let request = model.request, let engine = model.engines.first(where: { $0.id == request.engine }) {
                    LabeledContent("Engine") { Text(verbatim: engine.name).foregroundStyle(AvaTheme.secondary) }
                }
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
        .task(id: Question(request: model.request, isInstalled: asset.flatMap { assets.states[$0] }?.isUsable == true)) { await model.check() }
        .task(id: asset) {
            if let asset { await assets.follow([asset], services: services, speech: dependencies?.speech) }
        }
        .sheet(isPresented: $isSettingUp, onDismiss: { Task { await model.check() } }) {
            if let settingUp { SpeechAssetSetupSheet(asset: settingUp.asset, language: settingUp.language) }
        }
    }

    private var buttons: some View {
        VStack(spacing: AvaTheme.groupGap) {
            if let missing = model.missing {
                let language = model.request?.language
                if let fraction = assets.progress(of: missing) {
                    FractionProgress(title: String(localized: "Downloading"), fraction: fraction)
                }
                SetUpButton(name: LanguageNames.asset(missing, languages: language.map { [$0] } ?? [])) {
                    settingUp = (missing, language)
                    isSettingUp = true
                }
            }
            Button(hasTranscript ? "Transcribe again" : "Transcribe") {
                if let request = model.request { actions.choose(request, for: recording) }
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
            if preferences.table.isWeak(language) { notes.append(LanguageNames.weak) }
        }
        switch model.availability {
        case .needsSetup: notes.append(String(localized: "Transcription waits for a download."))
        case .unsupportedDevice(let reason): notes.append(reason)
        default: break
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
