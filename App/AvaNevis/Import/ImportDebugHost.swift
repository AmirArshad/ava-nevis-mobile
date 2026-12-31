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
        case confirmsetup, confirmnoengine, confirmlanguage, confirmrecording, confirmdownload, confirmweak
        // The import.
        case importing, unmeasured, waiting, saving
        // What it came to.
        case saved, transcribed, silent, nospeech, savedaudio, refused, failed, unfinished, busy
        // Files shared from other apps.
        case waitingone, waitingmany, waitingrecording, waitingunreadable, waitingremovefailed, waitingsaved, waitingnolibrary, confirmwaiting
        // Share sheet states.
        case sharecopying, sharecopyingunknown, sharewaiting, sharewaitingquiet, sharefailed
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
        if let shareStatus = Self.shareStatus(for: state) {
            ShareView(status: shareStatus, cancel: {}, done: {})
        } else {
            TabView(selection: $tab) {
                Tab("Record", systemImage: "mic", value: 0) { Text(verbatim: "Debug host") }
                Tab("Import", systemImage: "tray.and.arrow.down", value: 1) { ImportScreen() }
                    .badge(stage.waitingBadgeCount)
                Tab("Library", systemImage: AppTab.librarySymbol, value: 2) { Text(verbatim: "Debug host") }
                Tab("Settings", systemImage: "gearshape", value: 3) { SettingsScreen() }
            }
            .tabViewStyle(.sidebarAdaptable)
            .environment(stage.script.services)
            .environment(stage.script.preferences)
            .environment(stage.script.dependencies)
            .environment(stage.model)
            .environment(stage.waiting)
            .environment(stage.textSetup)
            .task { await stage.textSetup.follow() }
            .onOpenRecording { _ in tab = 2 }
            .task { await stage.play(state) }
        }
    }

    private static func shareStatus(for state: State) -> ShareStatus? {
        switch state {
        case .sharecopying: .copying(fraction: 0.42)
        case .sharecopyingunknown: .copying(fraction: nil)
        case .sharewaiting: .waiting(title: "Planning call.m4a", hasBanner: true)
        case .sharewaitingquiet: .waiting(title: "Planning call.m4a", hasBanner: false)
        case .sharefailed: .failed(.notEnoughSpace(needed: 1_260_000_000))
        default: nil
        }
    }
}

@MainActor
struct ImportDebugStage {
    let script: SettingsScript
    let importer: ScriptedImporter
    let model: ImportModel
    let shelf: ScriptedShelf
    let waiting: WaitingFilesModel
    let textSetup: TextSetup

    var waitingBadgeCount: Int {
        WaitingFilesDisplay(
            files: waiting.files,
            isUnreadable: waiting.isUnreadable,
            alreadySaved: waiting.alreadySaved,
            isLocked: script.dependencies.appLock.isLocked,
            excluding: model.currentSharedID
        ).badgeCount
    }

    init(_ state: ImportDebugHost.State) {
        let isReady = ![.needssetup, .confirmsetup].contains(state)
        script = SettingsScript(
            models: ScriptedModelStore(isReady ? .ready : .notInstalled),
            recorder: [.recording, .confirmrecording, .waitingrecording].contains(state) ? RecorderStatus(phase: .recording, sessionID: CaptureSessionID()) : .idle
        ) {
            $0.keep(engine: [.noengine, .confirmnoengine].contains(state) ? nil : .parakeetV3)
            // A language nobody takes, one that needs a download and one with more mistakes.
            if let language = [.confirmlanguage: "zu", .confirmdownload: "el", .confirmweak: "he"][state] {
                $0.languages.add(language)
            }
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
        textSetup = TextSetup(services: script.services, preferences: script.preferences, speech: nil)
        shelf = ScriptedShelf(
            Self.waitingFiles(for: state),
            isReadable: true,
            canRemove: ![.waitingremovefailed, .waitingsaved].contains(state)
        )
        waiting = WaitingFilesModel(shelf: shelf, isAlreadyImported: { _ in
            if state == .waitingnolibrary { throw ScriptedShelf.Unreadable() }
            return state == .waitingsaved
        })
    }

    private static func waitingFiles(for state: ImportDebugHost.State) -> [SharedFile] {
        let now = Date.now
        let hour: TimeInterval = 3_600
        let day: TimeInterval = 86_400
        switch state {
        case .waitingone, .waitingsaved:
            return [
                ScriptedShelf.sample("Planning call.m4a", id: "10000000-0000-0000-0000-000000000001", byteCount: 41_200_000, receivedAt: now.addingTimeInterval(-hour)),
            ]
        case .waitingmany:
            return [
                ScriptedShelf.sample("گفت‌وگوی باغ ۲.m4a", id: "20000000-0000-0000-0000-000000000001", byteCount: 28_400_000, receivedAt: now.addingTimeInterval(-600)),
                ScriptedShelf.sample("Conversation with the neighbours about the shared garden wall, the gate and who waters the pears in August.m4a", id: "20000000-0000-0000-0000-000000000002", byteCount: 184_000_000, receivedAt: now.addingTimeInterval(-2 * hour)),
                ScriptedShelf.sample("Design critique.m4a", id: "20000000-0000-0000-0000-000000000003", byteCount: 64_500_000, receivedAt: now.addingTimeInterval(-day)),
                ScriptedShelf.sample("Field recording.wav", id: "20000000-0000-0000-0000-000000000004", byteCount: 312_000_000, receivedAt: now.addingTimeInterval(-3 * day)),
                ScriptedShelf.sample("Voice memo.mp3", id: "20000000-0000-0000-0000-000000000005", byteCount: 12_800_000, receivedAt: now.addingTimeInterval(-7 * day)),
            ]
        case .waitingrecording, .waitingnolibrary:
            return [
                ScriptedShelf.sample("Planning call.m4a", id: "30000000-0000-0000-0000-000000000001", byteCount: 41_200_000, receivedAt: now.addingTimeInterval(-1_800)),
                ScriptedShelf.sample("گفت‌وگوی باغ ۲.m4a", id: "30000000-0000-0000-0000-000000000002", byteCount: 28_400_000, receivedAt: now.addingTimeInterval(-day)),
            ]
        case .waitingunreadable:
            return [
                ScriptedShelf.sample("Design critique.m4a", id: "40000000-0000-0000-0000-000000000001", byteCount: 64_500_000, receivedAt: now.addingTimeInterval(-hour)),
                ScriptedShelf.sample("گفت‌وگوی باغ ۲.m4a", id: "40000000-0000-0000-0000-000000000002", byteCount: 28_400_000, receivedAt: now.addingTimeInterval(-2 * day)),
            ]
        case .waitingremovefailed:
            return [
                ScriptedShelf.sample("Planning call.m4a", id: "50000000-0000-0000-0000-000000000001", byteCount: 41_200_000, receivedAt: now.addingTimeInterval(-hour)),
                ScriptedShelf.sample("Field recording.wav", id: "50000000-0000-0000-0000-000000000002", byteCount: 312_000_000, receivedAt: now.addingTimeInterval(-day)),
            ]
        case .confirmwaiting:
            return [
                ScriptedShelf.sample("Design critique.m4a", id: "60000000-0000-0000-0000-000000000001", byteCount: 64_500_000, receivedAt: now.addingTimeInterval(-hour)),
                ScriptedShelf.sample("گفت‌وگوی باغ ۲.m4a", id: "60000000-0000-0000-0000-000000000002", byteCount: 28_400_000, receivedAt: now.addingTimeInterval(-day)),
            ]
        default:
            return []
        }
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
        await waiting.load()
        let file = URL(filePath: "/dev/null/Planning call.mov")
        switch state {
        case .idle, .needssetup, .noengine, .recording, .unfinished, .live,
             .waitingone, .waitingmany, .waitingrecording, .waitingsaved, .waitingnolibrary,
             .sharecopying, .sharecopyingunknown, .sharewaiting, .sharewaitingquiet, .sharefailed:
            return
        case .waitingunreadable:
            await shelf.set(isReadable: false)
            await waiting.load()
            return
        case .waitingremovefailed:
            if let first = waiting.files.first { await waiting.remove(first.id) }
            return
        case .photos, .photosbar:
            return model.choose(VideoTransfer { _, progress in
                if state == .photosbar { progress(0.37) }
                try await Task.sleep(for: .seconds(86_400))
                throw CancellationError()
            })
        case .confirmwaiting:
            if let first = waiting.files.first { model.choose(first) }
            return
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
#Preview("Waiting (one)") { ImportDebugHost(state: .waitingone) }
#Preview("Waiting (many)") { ImportDebugHost(state: .waitingmany) }
#Preview("Waiting (recording)") { ImportDebugHost(state: .waitingrecording) }
#Preview("Waiting (unreadable)") { ImportDebugHost(state: .waitingunreadable) }
#Preview("Waiting (remove failed)") { ImportDebugHost(state: .waitingremovefailed) }
#Preview("Waiting (already saved)") { ImportDebugHost(state: .waitingsaved) }
#Preview("Waiting (library unknown)") { ImportDebugHost(state: .waitingnolibrary) }
#Preview("Confirm (other waiting)") { ImportDebugHost(state: .confirmwaiting) }
#Preview("Share copying") { ImportDebugHost(state: .sharecopying) }
#Preview("Share copying unknown") { ImportDebugHost(state: .sharecopyingunknown) }
#Preview("Share waiting") { ImportDebugHost(state: .sharewaiting) }
#Preview("Share failed") { ImportDebugHost(state: .sharefailed) }
#endif
