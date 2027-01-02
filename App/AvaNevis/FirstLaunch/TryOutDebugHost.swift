#if DEBUG
import AVCore
import AVModels
import SwiftUI

/// The try-out in one state, on the real recorder and library with a synthetic sound, as in
/// `RecordDebugHost`. No microphone, no permission dialog and no model.
struct TryOutDebugHost: View {
    enum State: String, CaseIterable {
        /// Before a recording: a download on its way, failed download, audio only, no language, one nobody takes, too little room and no microphone.
        case tryout, tryoutarriving, tryoutidledownloadfailed, tryoutidleaudioonly
        case tryoutnolanguage, tryoutunsupported, tryoutstorage, tryoutdenied, tryoutreminder
        case tryoutrecording, tryoutpaused, tryoutinterrupted, tryoutnoaudio
        /// Not saved, and saved but cut short.
        case tryoutnotsaved, tryoutearly
        /// Saved, and the text needs a download: not agreed to, agreed to, waiting for Wi-Fi, failed.
        case tryoutsetup, tryoutdownload, tryoutwaitingwifi, tryoutdownloadfailed
        /// Saved without a language, and as audio only.
        case tryoutsavednolanguage, tryoutaudioonly
        case tryoutqueued, tryoutsavedpaused, tryouttranscribing, tryoutready, tryoutpersian, tryoutnospeech, tryoutfailed
        /// Notifications were refused.
        case tryoutrefused
        /// From Settings: never tried, and with a result.
        case alonetryout, alonetryoutready
        /// The next page, with the way back to the result.
        case summariestryout, summariestryoutdownload

        var isAlone: Bool { rawValue.hasPrefix("alone") }
        var step: SetupStep { rawValue.hasPrefix("summaries") ? .summaries : .tryOut }

        /// What the recorder does.
        fileprivate var recorder: RecordDebugHost.State {
            switch self {
            case .tryout, .tryoutarriving, .tryoutidledownloadfailed, .tryoutidleaudioonly,
                 .tryoutnolanguage, .tryoutunsupported, .tryoutstorage, .tryoutdenied, .alonetryout: .idle
            case .tryoutreminder: .reminder
            case .tryoutrecording: .recording
            case .tryoutpaused: .paused
            case .tryoutinterrupted: .interrupted
            case .tryoutnoaudio: .noaudio
            case .tryoutnotsaved: .notsaved
            case .tryoutearly: .savedearly
            default: .saved
            }
        }

        fileprivate var language: String? {
            switch self {
            case .tryoutnolanguage, .tryoutsavednolanguage: nil
            case .tryoutunsupported: "zu"
            case .tryoutpersian: "fa"
            default: "en-GB"
            }
        }

        fileprivate var parakeet: ModelSetupState {
            switch self {
            case .tryoutarriving, .tryoutdownload, .summariestryoutdownload:
                .downloading(receivedBytes: 187_400_000, totalBytes: 632_169_729, fraction: 0.3)
            case .tryoutwaitingwifi:
                .waiting(.waitingForWiFi)
            case .tryoutsetup: .notInstalled
            case .tryoutdownloadfailed, .tryoutidledownloadfailed:
                .failed(code: "MODEL_DOWNLOAD_FAILED", message: "The download stopped.")
            default: .ready
            }
        }

        fileprivate var job: TranscriptionJobState? {
            switch self {
            case .tryoutsetup, .tryoutdownload, .tryoutwaitingwifi, .tryoutdownloadfailed, .summariestryoutdownload: .waiting(.needsModelSetup)
            case .tryoutqueued, .tryoutrefused: .waiting(.queued)
            case .tryoutsavedpaused: .waiting(.appNotActive)
            case .tryouttranscribing, .tryoutearly: .running(fraction: 0.38)
            case .tryoutfailed: .failed(code: "ENGINE_FAILED", message: "The model could not read the audio.")
            default: nil
            }
        }

        fileprivate var transcript: Transcript? {
            let text: [TranscriptSegment]
            switch self {
            case .tryoutready, .alonetryoutready, .summariestryout:
                text = [TranscriptSegment(start: 0, end: 1, text: "This is my first recording with AvaNevis.")]
            case .tryoutpersian: text = [TranscriptSegment(start: 0, end: 1, text: "این اولین ضبط من با AvaNevis است.")]
            case .tryoutnospeech: text = []
            default: return nil
            }
            return Transcript(segments: text, language: language, duration: 1, engineRun: EngineRun(
                engine: .parakeetV3, engineLabel: "Parakeet v3", model: "preview", deviceModel: "preview", osVersion: "26",
                appVersion: "1", completedAt: .now
            ))
        }
    }

    let state: State
    @SwiftUI.State private var stage: TryOutDebugStage?
    @SwiftUI.State private var isFinished = false
    @SwiftUI.State private var finishedDestination: SetupDestination?

    /// `nil` without the launch argument, which it shares with `SetupDebugHost`.
    static var requested: TryOutDebugHost? {
        UserDefaults.standard.string(forKey: "SetupPreview").flatMap(State.init).map { TryOutDebugHost(state: $0) }
    }

    var body: some View {
        if let stage {
            Group {
                if state.isAlone {
                    NavigationStack { SetupStepPage(step: .tryOut) }.environment(stage.record)
                } else if isFinished {
                    switch finishedDestination {
                    case .library(let selection):
                        HistoryScreen(selection: selection)
                    case .importTab:
                        ImportScreen()
                    case nil:
                        RecordScreen(model: stage.record)
                    }
                } else {
                    SetupScreen(record: stage.record) { _, destination in
                        finishedDestination = destination
                        isFinished = true
                    }
                }
            }
            .environment(stage.services)
            .environment(stage.stage.preferences)
            .environment(stage.stage.attention)
            .environment(stage.texts)
            .environment(stage.script.dependencies)
            .environment(\.setupSystem, stage.system)
            .environment(\.summaryProbe, SummaryProbe(fit: .fits, apple: { .ready }))
            .tint(AvaTheme.accent)
            .task { await stage.texts.follow() }
            .task { await stage.link.follow() }
        } else {
            ProgressView().task {
                do {
                    let made = try await TryOutDebugStage.make(state)
                    stage = made
                    // This view, and its task, end as soon as the page is there.
                    Task {
                        do { try await made.play(state) } catch { print("TryOutDebugHost: \(error)") }
                    }
                } catch {
                    print("TryOutDebugHost: \(error)")
                }
            }
        }
    }
}

@MainActor
private struct TryOutDebugStage {
    let stage: RecordDebugStage
    let script: SettingsScript
    let services: AppServices
    let texts: TextSetup
    let record: RecordModel
    let system: RecordEnvironment
    let work: ScriptedWorkQueue

    var link: TryOutLink { TryOutLink(preferences: stage.preferences, library: services.library, directories: services.directories) }

    static func make(_ state: TryOutDebugHost.State) async throws -> TryOutDebugStage {
        let stage = try await RecordDebugStage.make(state.recorder)
        let preferences = stage.preferences
        preferences.systemLanguages = ScriptedSpeech.languages
        var languages = LanguageSettings()
        if let language = state.language { languages.add(language) }
        preferences.languages = languages
        preferences.recordAudioOnly = state == .tryoutaudioonly || state == .tryoutidleaudioonly
        if !state.isAlone { preferences.setupStep = state.step }

        let script = SettingsScript(models: ScriptedModelStore(separate: [ModelCatalogue.parakeetV3: state.parakeet]))
        let work = ScriptedWorkQueue()
        let services = AppServices(
            recorder: stage.recorder, library: stage.services.library,
            transcription: ScriptedJob(job: state.job), models: script.models,
            audioDecoder: stage.services.audioDecoder, directories: stage.services.directories,
            work: work
        )
        var system = RecordDebugStage.system
        if state == .tryoutdenied { system.microphonePermission = { .denied } }
        if state == .tryoutstorage { system.storage = { _ in StorageEstimate(freeBytes: 200_000_000, remainingRecordingTime: 0) } }
        if state != .tryoutrefused { system.canAskForNotifications = { true } }
        return TryOutDebugStage(
            stage: stage, script: script, services: services,
            texts: TextSetup(services: services, preferences: preferences, speech: script.speech),
            record: RecordModel(services: services, preferences: preferences, system: system), system: system,
            work: work
        )
    }

    func play(_ state: TryOutDebugHost.State) async throws {
        guard state.recorder != .idle else { return }
        await record.activate()
        await record.startTapped()
        guard state != .tryoutreminder, let session = record.shownStatus.sessionID else { return }
        link.started(session)
        // Enough to save, and soon enough for a picture.
        try await Task.sleep(for: .seconds(1))
        switch state.recorder {
        case .paused: await record.togglePause()
        case .saved, .notsaved: await record.stop()
        default: break
        }
        if state == .tryoutsavedpaused, case .saved(let saved)? = record.notice {
            let job = WorkJob(
                id: WorkJobID(), recordingID: saved.id, kind: .transcription,
                state: .waiting(.paused), canPause: false
            )
            await work.show(WorkSnapshot(jobs: [job]))
        }
        if let transcript = state.transcript, case .saved(let saved)? = record.notice {
            try await services.library.saveTranscript(transcript, for: saved.id)
        }
    }
}

/// Takes every recording and always gives the same answer.
private struct ScriptedJob: TranscriptionService {
    var job: TranscriptionJobState?
    func engines() async -> [EngineDescriptor] {
        [
            EngineDescriptor(id: .parakeetV3, name: "Parakeet v3", summary: "", languages: [], requiredModel: ModelCatalogue.parakeetV3),
            EngineDescriptor(id: .appleSpeech, name: "Apple Speech", summary: "", languages: ScriptedSpeech.languages, requiredModel: nil),
        ]
    }
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability { .ready }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {}
    func cancel(_ id: RecordingID) async {}
    func dropJobIfDeleted(_ id: RecordingID) async {}
    func resumePending() async {}
    func setAppActive(_ active: Bool) async {}
    func jobState(for id: RecordingID) async -> TranscriptionJobState? { job }
    func jobStates() async -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate> { AsyncStream { $0.finish() } }
}

#Preview("Try recording") { TryOutDebugHost(state: .tryout) }
#Preview("Transcript") { TryOutDebugHost(state: .tryoutready) }
#endif
