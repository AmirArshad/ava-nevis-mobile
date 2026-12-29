import AVCore
import SwiftUI

/// Transcribes a saved recording, in the language it had or in another one. Leaving it
/// changes nothing.
struct TranscribeAgainSheet: View {
    let recording: Recording
    let actions: RecordingActions
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var pick: LanguagePick?
    @State private var engines: [EngineDescriptor] = []
    @State private var availability: EngineAvailability?

    private var hasTranscript: Bool { recording.engineRun != nil }

    private var request: TranscriptionRequest? {
        guard let pick else { return nil }
        // Asked for now: a choice of "no engine" for new recordings does not stand in the way.
        if let request = preferences.request(for: pick), request.engine != .unassigned { return request }
        return switch pick {
        case .automatic: TranscriptionRequest(engine: .parakeetV3)
        case .language(let language): preferences.table.request(for: language)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LanguageRow(selection: pick, label: String(localized: "Recording language")) { pick = $0 }
                    if let request, let engine = engines.first(where: { $0.id == request.engine }) {
                        LabeledContent("Engine", value: engine.name)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: AvaTheme.small) {
                        ForEach(notes, id: \.self) { Text(verbatim: $0) }
                    }
                    .foregroundStyle(AvaTheme.secondary)
                }
                .listRowBackground(AvaTheme.surface)
                Section {
                    Button(hasTranscript ? "Transcribe again" : "Transcribe") {
                        if let request { actions.choose(request, for: recording) }
                    }
                    .contentButton(.primary, maxWidth: .infinity)
                    .disabled(availability != .ready && availability != .needsSetup)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .settingsForm()
            .navigationTitle(hasTranscript ? "Transcribe again" : "Transcribe")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
        .task(id: request) {
            availability = nil
            guard let request, request.engine != .unassigned else { return }
            availability = await services.transcription.availability(of: request.engine, language: request.language)
        }
    }

    private var notes: [String] {
        let device = HistoryText.device
        var notes: [String] = []
        if let language = pick?.language {
            if preferences.table.engine(for: language) == nil { notes.append(LanguageNames.waits(language, device: device)) }
            if preferences.table.isWeak(language) { notes.append(LanguageNames.weak) }
        }
        switch availability {
        case .needsSetup: notes.append(String(localized: "Waits for a download, then transcribes."))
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

    /// The language the recording was asked in or transcribed in, never the phone's.
    private func load() async {
        engines = await services.transcription.engines()
        await preferences.readSystemLanguages(services.transcription)
        if let stored = recording.transcriptionRequest?.pick {
            pick = stored
        } else if let transcript = try? await services.library.transcript(for: recording.id) {
            pick = transcript.language.map(LanguagePick.language)
                ?? (recording.engineRun?.engine == .parakeetV3 ? .automatic : preferences.startPick)
        } else {
            pick = preferences.startPick
        }
    }
}
