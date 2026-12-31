#if DEBUG
import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import SwiftUI

/// Runs the Record screen on the real recorder, encoder and library with a
/// synthetic sound, in a temporary directory. No microphone, no permission dialog,
/// no model.
///
/// Launch with `-RecordPreview <state>`; the states are the cases of `State`.
struct RecordDebugHost: View {
    enum State: String {
        case idle, reminder, recording, paused, interrupted, noaudio, storage, saved, recovery
        /// Goes on after an interruption.
        case gap
        /// Saved with an engine chosen, and what became of the transcription.
        case savedwaiting, savedfailed, savedtranscribed
        /// Waiting for its turn, running, done without a word, and not queued.
        case savedqueued, savedtranscribing, savednospeech, savednotqueued
        case savedearly
        /// A tag chosen before a recording, and one on a running recording.
        case tagidle, tagged
        /// The save fails, and the audio can be recovered.
        case notsaved
        /// Before a recording: no language yet, one that needs a download, one that nobody
        /// takes and one with more mistakes.
        case nolanguage, persian, unsupported, weak
        /// Before a recording, with Live Activities switched off.
        case liveoff

        var languages: [String] {
            switch self {
            case .nolanguage: []
            case .persian: ["fa", "en"]
            case .unsupported: ["zu"]
            case .weak: ["he"]
            default: ["en"]
            }
        }

        var job: TranscriptionJobState? {
            switch self {
            case .savedwaiting: .waiting(.needsModelSetup)
            case .savedfailed: .failed(code: "ENGINE_FAILED", message: "The model could not read the audio.")
            case .savedtranscribed, .savednospeech: .completed
            case .savedqueued: .waiting(.deviceBusy)
            case .savedtranscribing: .running(fraction: 0.4)
            case .savednotqueued: .waiting(.queued)
            default: nil
            }
        }
    }

    let state: State
    @SwiftUI.State private var stage: RecordDebugStage?
    @SwiftUI.State private var tab = 0

    /// `nil` without the launch argument.
    static var requested: RecordDebugHost? {
        UserDefaults.standard.string(forKey: "RecordPreview").flatMap(State.init).map { RecordDebugHost(state: $0) }
    }

    var body: some View {
        Group {
            if let stage {
                TabView(selection: $tab) {
                    Tab("Record", systemImage: "mic", value: 0) {
                        RecordScreen(model: stage.model)
                    }
                    Tab("Import", systemImage: "tray.and.arrow.down", value: 3) { Text(verbatim: "Debug host") }
                    Tab("Library", systemImage: AppTab.librarySymbol, value: 1) { Text(verbatim: "Debug host") }
                    Tab("Settings", systemImage: "gearshape", value: 2) { Text(verbatim: "Debug host") }
                }
                .recoveryOffer()
                .environment(stage.services)
                .environment(stage.preferences)
                .onOpenRecording { _ in tab = 1 }
                .environment(stage.attention)
                .environment(stage.textSetup)
                .environment(stage.dependencies)
                .task { await stage.textSetup.follow() }
            } else {
                ProgressView()
            }
        }
        .task {
            guard stage == nil else { return }
            do {
                let made = try await RecordDebugStage.make(state)
                stage = made
                await made.play(state)
            } catch {
                print("RecordDebugHost: \(error)")
            }
        }
    }
}

@MainActor
struct RecordDebugStage {
    let recorder: CaptureRecorder
    let services: AppServices
    let preferences: AppPreferences
    let model: RecordModel
    let attention: NeedsAttentionModel
    let textSetup: TextSetup
    /// For the consent sheet.
    let dependencies = SettingsScript().dependencies

    /// As an iPhone names its own, so that the pages look as they do there.
    nonisolated static let input = AudioInputDescriptor(name: "iPhone Microphone")

    static let system = RecordEnvironment(
        microphonePermission: { .granted },
        requestMicrophone: { true },
        expectedInput: { input },
        storage: { await RecordEnvironment.estimateStorage($0) },
        canAskForNotifications: { false },
        requestNotifications: { false }
    )

    static func make(_ state: RecordDebugHost.State) async throws -> RecordDebugStage {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordPreview-\(UUID().uuidString)")
        let directories = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
        if state == .recovery { try await leaveCapture(in: directories) }

        let script: [SyntheticAudioSource.Step] = switch state {
        case .interrupted: [.audio(seconds: 4), .interruption(seconds: 3600, shouldResume: false), .audio(seconds: .infinity)]
        case .gap: [.audio(seconds: 2), .interruption(seconds: 1.5, shouldResume: true), .audio(seconds: .infinity)]
        case .noaudio: [.audio(seconds: 4), .stall(seconds: 3600)]
        case .savedearly: [.audio(seconds: 3), .interruption(seconds: 3600, shouldResume: false)]
        default: [.audio(seconds: .infinity)]
        }
        let library = FileRecordingLibrary(directories: directories)
        var configuration = CaptureConfiguration()
        if state == .savedearly { configuration.interruptionLimit = 1 }
        let recorder = CaptureRecorder(
            directories: directories,
            encoders: state == .notsaved ? NoEncoder() : OpusFileEncoderFactory(),
            library: library,
            makeSource: { SyntheticAudioSource(script: script, input: Self.input) },
            storage: PreviewStorage(minutes: state == .storage ? 10 : 9_000),
            configuration: configuration
        )
        let services = AppServices(
            recorder: recorder, library: library,
            transcription: NoTranscription(
                job: state.job,
                silentLibrary: state == .savednospeech ? library : nil,
                refuses: state == .savednotqueued,
                isReady: state.job == nil && state != .persian && state != .weak
            ),
            models: NoModels(isReady: state != .persian && state != .savedwaiting),
            audioDecoder: AudioFileDecoder(), directories: directories
        )
        let suite = "RecordPreview"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: suite) ?? .standard)
        preferences.recordingReminderSeen = state != .reminder
        for language in state.languages { preferences.languages.add(language) }
        var system = system
        if state == .liveoff { system.liveActivitiesEnabled = { false } }
        let model = RecordModel(services: services, preferences: preferences, system: system)
        let attention = NeedsAttentionModel(services: services)
        attention.follow()
        return RecordDebugStage(
            recorder: recorder, services: services, preferences: preferences, model: model, attention: attention,
            textSetup: TextSetup(services: services, preferences: preferences, speech: nil)
        )
    }

    func play(_ state: RecordDebugHost.State) async {
        guard ![.idle, .recovery, .nolanguage, .persian, .unsupported, .weak, .liveoff].contains(state) else { return }
        await model.activate()
        if state == .tagidle || state == .tagged { await model.chooseTag("meeting", for: nil) }
        guard state != .tagidle else { return }
        await model.startTapped()
        guard state != .reminder else { return }
        try? await Task.sleep(for: .seconds(4))
        switch state {
        case .recording: await model.mark()
        case .paused: await model.togglePause()
        case .saved, .savedwaiting, .savedfailed, .savedtranscribed, .savedqueued, .savedtranscribing,
             .savednospeech, .savednotqueued, .notsaved:
            await model.stop()
        default: break
        }
    }

    /// What a crash leaves behind: a copy of the capture folder of a recording that
    /// is still running.
    static func leaveCapture(in directories: AppDirectories) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RecordPreviewCrash-\(UUID().uuidString)")
        let other = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
        let source = SyntheticAudioSource()
        let recorder = CaptureRecorder(
            directories: other, encoders: OpusFileEncoderFactory(),
            library: FileRecordingLibrary(directories: other), makeSource: { source }
        )
        _ = try await recorder.start(RecordingOptions())
        source.deliver(seconds: 95)
        while await recorder.status().capturedDuration < 95 { try await Task.sleep(for: .milliseconds(20)) }
        try files.createDirectory(at: directories.root, withIntermediateDirectories: true)
        try files.copyItem(at: other.captures, to: directories.captures)
        try await recorder.discard()
        try? files.removeItem(at: root)
    }
}

/// Room for about this long, as on a phone. The disk of the Mac has far more.
private struct PreviewStorage: FreeStorageProvider {
    let minutes: Int64
    func freeBytes(at url: URL) -> Int64? { 200_000_000 + 112_000 * 60 * minutes }
}

private struct NoEncoder: AudioEncoderFactory {
    let fileExtension = "opus"
    func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder {
        throw CocoaError(.fileWriteUnknown)
    }
}

/// The debug host has no engine, and says so like the app does. With `job` it takes every
/// recording and always gives that answer.
private struct NoTranscription: TranscriptionService {
    var job: TranscriptionJobState?
    /// Gets a transcript without a word for every recording it takes.
    var silentLibrary: (any RecordingLibrary)?
    var refuses = false
    var isReady = false
    func engines() async -> [EngineDescriptor] {
        job == nil ? [] : [EngineDescriptor(id: .parakeetV3, name: "Parakeet v3", summary: "", languages: [], requiredModel: nil)]
    }
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability { isReady ? .ready : .needsSetup }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        if job == nil { throw .engineUnavailable(request.engine, .needsSetup) }
        if refuses { throw .engineFailed("The engine stopped before it could start.") }
        try? await silentLibrary?.saveTranscript(Self.silence, for: id)
    }

    private static let silence = Transcript(
        segments: [], language: nil, duration: 4,
        engineRun: EngineRun(engine: .parakeetV3, engineLabel: "Parakeet v3", model: "preview",
            deviceModel: "preview", osVersion: "26", appVersion: "1", completedAt: .now)
    )
    func cancel(_ id: RecordingID) async {}
    func dropJobIfDeleted(_ id: RecordingID) async {}
    func resumePending() async {}
    func setAppActive(_ active: Bool) async {}
    func jobState(for id: RecordingID) async -> TranscriptionJobState? { job }
    func jobStates() async -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate> { AsyncStream { $0.finish() } }
}

private struct NoModels: ModelSetupService {
    /// Otherwise the pages offer the download.
    var isReady = true
    func models() async -> [ModelDescriptor] { [] }
    func state(of model: ModelID) async -> ModelSetupState { isReady ? .ready : .notInstalled }
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> {
        let state = await state(of: model)
        return AsyncStream {
            $0.yield(state)
            $0.finish()
        }
    }
    func install(_ model: ModelID) async throws(ModelSetupError) {}
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) async -> URL? { nil }
}

#Preview("Recording") { RecordDebugHost(state: .recording) }
#Preview("No audio") { RecordDebugHost(state: .noaudio) }
#Preview("Recovery") { RecordDebugHost(state: .recovery) }
#endif
