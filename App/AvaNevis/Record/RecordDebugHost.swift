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
                    Tab("History", systemImage: "clock.arrow.circlepath", value: 1) { Text(verbatim: "Debug host") }
                    Tab("Settings", systemImage: "gearshape", value: 2) { Text(verbatim: "Debug host") }
                }
                .recoveryOffer()
                .environment(stage.services)
                .environment(stage.preferences)
                .onOpenRecording { _ in tab = 1 }
                .environment(stage.attention)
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

    static let system = RecordEnvironment(
        microphonePermission: { .granted },
        requestMicrophone: { true },
        expectedInput: { SyntheticAudioSource.defaultInput },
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
        case .noaudio: [.audio(seconds: 4), .stall(seconds: 3600)]
        default: [.audio(seconds: .infinity)]
        }
        let library = FileRecordingLibrary(directories: directories)
        let recorder = CaptureRecorder(
            directories: directories,
            encoders: OpusFileEncoderFactory(),
            library: library,
            makeSource: { SyntheticAudioSource(script: script) },
            storage: state == .storage ? NearlyFullStorage() : VolumeFreeStorage()
        )
        let services = AppServices(
            recorder: recorder, library: library, transcription: NoTranscription(), models: NoModels(),
            audioDecoder: AudioFileDecoder(), directories: directories
        )
        let suite = "RecordPreview"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: suite) ?? .standard)
        preferences.recordingReminderSeen = state != .reminder
        let model = RecordModel(services: services, preferences: preferences, system: system)
        let attention = NeedsAttentionModel(services: services)
        attention.follow()
        return RecordDebugStage(
            recorder: recorder, services: services, preferences: preferences, model: model, attention: attention
        )
    }

    func play(_ state: RecordDebugHost.State) async {
        guard state != .idle, state != .recovery else { return }
        await model.activate()
        await model.startTapped()
        guard state != .reminder else { return }
        try? await Task.sleep(for: .seconds(4))
        switch state {
        case .recording: await model.mark()
        case .paused: await model.togglePause()
        case .saved: await model.stop()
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

/// Room for about ten minutes.
private struct NearlyFullStorage: FreeStorageProvider {
    func freeBytes(at url: URL) -> Int64? { 200_000_000 + 112_000 * 600 }
}

/// The debug host has no engine, and says so like the app does.
private struct NoTranscription: TranscriptionService {
    func engines() async -> [EngineDescriptor] { [] }
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability { .needsSetup }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        throw .engineUnavailable(request.engine, .needsSetup)
    }
    func cancel(_ id: RecordingID) async {}
    func dropJobIfDeleted(_ id: RecordingID) async {}
    func resumePending() async {}
    func setAppActive(_ active: Bool) async {}
    func jobState(for id: RecordingID) async -> TranscriptionJobState? { nil }
    func jobStates() async -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() async -> AsyncStream<TranscriptionJobUpdate> { AsyncStream { $0.finish() } }
}

private struct NoModels: ModelSetupService {
    func models() async -> [ModelDescriptor] { [] }
    func state(of model: ModelID) async -> ModelSetupState { .notInstalled }
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
    func install(_ model: ModelID) async throws(ModelSetupError) {}
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) async -> URL? { nil }
}

#Preview("Recording") { RecordDebugHost(state: .recording) }
#Preview("No audio") { RecordDebugHost(state: .noaudio) }
#Preview("Recovery") { RecordDebugHost(state: .recovery) }
#endif
