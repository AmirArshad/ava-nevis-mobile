#if DEBUG
import AVCore
import SwiftUI

/// Shows the Import tab in one state, on an importer that only does what it is told.
///
/// Launch with `-ImportPreview <state>`; the states are the cases of `State`. `live` uses the
/// system's own pickers and copies a video from Photos for real, but still imports nothing.
struct ImportDebugHost: View {
    enum State: String, CaseIterable {
        // Before a file is chosen.
        case idle, needssetup, noengine, recording
        // On the way to the decision.
        case icloud, photos, photosbar, checking
        // The decision.
        case confirm, tracks, audiotracks, unknown, persian, longname, nospace, audioonly
        case confirmsetup, confirmnoengine, confirmlanguage, confirmrecording
        // The import.
        case importing, unmeasured, waiting, saving
        // What it came to.
        case saved, transcribed, silent, nospeech, savedaudio, refused, failed, unfinished, busy
        case live
    }

    let state: State
    @SwiftUI.State private var stage: ImportDebugStage
    @SwiftUI.State private var tab = 1

    /// `nil` without the launch argument.
    static var requested: ImportDebugHost? {
        UserDefaults.standard.string(forKey: "ImportPreview").flatMap(State.init).map { ImportDebugHost(state: $0) }
    }

    init(state: State) {
        self.state = state
        _stage = SwiftUI.State(initialValue: ImportDebugStage(state))
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Record", systemImage: "mic", value: 0) { Text(verbatim: "Debug host") }
            Tab("Import", systemImage: "tray.and.arrow.down", value: 1) { ImportScreen(openSettings: { tab = 3 }) }
            Tab("History", systemImage: "clock.arrow.circlepath", value: 2) { Text(verbatim: "Debug host") }
            Tab("Settings", systemImage: "gearshape", value: 3) { SettingsScreen() }
        }
        .tabViewStyle(.sidebarAdaptable)
        .environment(stage.script.services)
        .environment(stage.script.preferences)
        .environment(stage.script.dependencies)
        .environment(stage.model)
        .onOpenRecording { _ in tab = 2 }
        .task { await stage.play(state) }
    }
}

@MainActor
struct ImportDebugStage {
    let script: SettingsScript
    let importer: ScriptedImporter
    let model: ImportModel

    init(_ state: ImportDebugHost.State) {
        let isReady = ![.needssetup, .confirmsetup].contains(state)
        script = SettingsScript(
            models: ScriptedModelStore(isReady ? .ready : .notInstalled),
            recorder: [.recording, .confirmrecording].contains(state) ? RecorderStatus(phase: .recording, sessionID: CaptureSessionID()) : .idle
        ) {
            $0.transcriptionEngine = [.noengine, .confirmnoengine].contains(state) ? nil : .parakeetV3
            if state == .confirmlanguage { $0.transcriptionLanguage = "fa" }
        }
        importer = ScriptedImporter(
            Self.candidate(state), steps: Self.steps(state), result: Self.result(state),
            leftovers: state == .unfinished ? ["Interview with the neighbours"] : [],
            holdsInspect: state == .checking, holdsRun: [.importing, .unmeasured, .waiting, .saving, .busy].contains(state)
        )
        var system = ImportEnvironment.live
        if state != .live {
            system.openAccess = { _ in false }
            system.source = { _ in state == .icloud ? .iCloud : nil }
            system.fetch = { _ in if state == .icloud { try await Task.sleep(for: .seconds(86_400)) } }
        }
        model = ImportModel(importer: importer, services: script.services, preferences: script.preferences, system: system)
    }

    private static func candidate(_ state: ImportDebugHost.State) -> Result<ImportCandidate, ImportError> {
        switch state {
        case .tracks: .success(ScriptedImporter.sample(tracks: 3))
        case .audiotracks: .success(ScriptedImporter.sample(kind: .audio, tracks: 2))
        case .unknown, .unmeasured: .success(ScriptedImporter.sample(duration: nil, needed: nil))
        case .persian: .success(ScriptedImporter.sample(title: "جلسه برنامه‌ریزی پروژه"))
        case .longname: .success(ScriptedImporter.sample(
            title: "Conversation with the neighbours about the shared garden wall, the gate and who waters the pears in August"
        ))
        case .nospace: .success(ScriptedImporter.sample(needed: 1_260_000_000, free: 312_000_000))
        case .refused: .failure(.noSound)
        default: .success(ScriptedImporter.sample())
        }
    }

    private static func steps(_ state: ImportDebugHost.State) -> [ImportProgress] {
        switch state {
        case .importing, .busy: [.converting(seconds: 1_310, total: 3_125)]
        case .unmeasured: [.converting(seconds: 1_310, total: nil)]
        case .waiting: [.converting(seconds: 1_310, total: 3_125), .waitingForRecording]
        case .saving: [.converting(seconds: 3_125, total: 3_125), .saving]
        default: []
        }
    }

    private static func result(_ state: ImportDebugHost.State) -> Result<ImportedRecording, ImportError> {
        var recording = ScriptedImporter.sampleRecording
        recording.isSilent = state == .silent
        return switch state {
        case .failed, .live: .failure(.notEnoughSpace(needed: 1_260_000_000))
        default: .success(recording)
        }
    }

    func play(_ state: ImportDebugHost.State) async {
        model.follow()
        await model.settleLeftovers()
        let file = URL(filePath: "/dev/null/Planning call.mov")
        switch state {
        case .idle, .needssetup, .noengine, .recording, .unfinished, .live: return
        case .photos, .photosbar:
            return model.choose(VideoTransfer { _, progress in
                if state == .photosbar { progress(0.37) }
                try await Task.sleep(for: .seconds(86_400))
                throw CancellationError()
            })
        case .confirmrecording:
            // Chosen before the recording began.
            await waitForDecision(file, isRecording: true)
        default: await waitForDecision(file, isRecording: false)
        }
        switch state {
        case .audioonly: model.choice.audioOnly = true
        case .savedaudio:
            model.choice.audioOnly = true
            model.start()
        case .importing, .unmeasured, .waiting, .saving, .saved, .silent, .failed: model.start()
        case .transcribed, .nospeech:
            model.start()
            await until { if case .saved(let saved) = model.result { saved.transcription != nil } else { false } }
            model.show(outcome: state == .nospeech ? .noSpeech : .queued(engine: "Parakeet v3", state: .completed))
        case .busy:
            model.start()
            try? await Task.sleep(for: .seconds(1))
            model.choose(file, from: .files)
        default: break
        }
    }

    private func waitForDecision(_ file: URL, isRecording: Bool) async {
        if isRecording { model.pretendRecorder(isBusy: false) }
        model.choose(file, from: .files)
        await until { model.state.stage == .confirming || model.result != nil }
        if isRecording { model.pretendRecorder(isBusy: true) }
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

#Preview("Idle") { ImportDebugHost(state: .idle) }
#Preview("Confirm") { ImportDebugHost(state: .confirm) }
#Preview("Importing") { ImportDebugHost(state: .importing) }
#endif
