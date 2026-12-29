import AVCore
import Foundation
import Testing
@testable import AvaNevis

/// The system around an import, with everything it was asked.
@MainActor
final class ImportSystem {
    var opened: [URL] = []
    var closed: [URL] = []
    var needsAccess = true
    var timesHeld = 0
    var timesGivenBack = 0
    let source = Value<ImportState.Source?>(nil)
    /// `nil` waits until it is cancelled.
    let fetch = Value<Result<Void, any Error>?>(.success(()))

    final class Value<Content>: @unchecked Sendable {
        private let lock = NSLock()
        private var content: Content
        init(_ content: Content) { self.content = content }
        var value: Content {
            get { lock.withLock { content } }
            set { lock.withLock { content = newValue } }
        }
    }

    var environment: ImportEnvironment {
        ImportEnvironment(
            openAccess: { url in
                self.opened.append(url)
                return self.needsAccess
            },
            closeAccess: { self.closed.append($0) },
            source: { [source] _ in source.value },
            fetch: { [fetch] _ in
                guard let result = fetch.value else { return try await Task.sleep(for: .seconds(600)) }
                try result.get()
            },
            holdTime: {
                self.timesHeld += 1
                return { self.timesGivenBack += 1 }
            },
            pauseBeforeSecondTry: .zero
        )
    }
}

/// An import model on doubles.
@MainActor
struct ImportBench {
    static let file = URL(filePath: "/tmp/Other app/Planning call.mov")

    let importer: ScriptedImporter
    let system = ImportSystem()
    let recorder = ScriptedRecorder()
    let queue = RecordingQueue()
    let library: LibraryDouble
    let preferences: AppPreferences
    let model: ImportModel
    let spoken = RecordBench.Spoken()
    let suite = "ImportTests-\(UUID().uuidString)"

    init(_ importer: ScriptedImporter = ScriptedImporter(.success(ScriptedImporter.sample())), engine: EngineID? = .parakeetV3) {
        self.importer = importer
        let id = ScriptedImporter.sampleRecording.recordingID.rawValue
        library = LibraryDouble([sample(id, request: engine.map { TranscriptionRequest(engine: $0) })])
        preferences = AppPreferences(defaults: UserDefaults(suiteName: suite)!)
        if let engine { preferences.keep(engine: engine) }
        let directories = AppDirectories.temporary()
        let services = AppServices(
            recorder: recorder, library: library, transcription: queue, models: UnusedModels(),
            audioDecoder: NoAudioDecoder(), directories: directories
        )
        model = ImportModel(
            importer: importer, services: services, preferences: preferences, system: system.environment,
            device: "iPhone", announce: { [spoken] in spoken.texts.append($0) }
        )
    }

    func follow() async {
        model.follow()
        _ = await eventually { await recorder.statusStreams > 0 }
    }

    /// A file from Files, up to the decision.
    func choose(_ url: URL = ImportBench.file) async {
        model.choose(url, from: .files)
        #expect(await eventually { model.state.stage == .confirming })
    }

    /// A video from Photos whose copy lies in the inbox, up to the decision.
    func chooseVideo() async {
        model.choose(.copying)
        #expect(await eventually { model.state.stage == .confirming })
    }

    func record() async {
        await recorder.set(RecorderStatus(phase: .recording, sessionID: CaptureSessionID()))
        #expect(await eventually { model.state.recorderIsBusy })
    }

    func stopRecording() async {
        await recorder.set(.idle)
        #expect(await eventually { !model.state.recorderIsBusy })
    }

    var saved: ImportResult.Saved? {
        if case .saved(let saved) = model.result { saved } else { nil }
    }

    var refusal: String? {
        if case .refused(let sentence) = model.result { sentence } else { nil }
    }

    /// Everything that was taken for the import was given back, each once.
    func expectEverythingGivenBack(opened: Int = 1, _ location: SourceLocation = #_sourceLocation) async {
        #expect(await eventually {
            let made = await importer.inboxes, removed = await importer.removedInboxes
            return system.closed == system.opened && made == removed && system.timesHeld == system.timesGivenBack
        }, sourceLocation: location)
        #expect(system.opened.count == opened, sourceLocation: location)
        for inbox in await importer.inboxes {
            #expect(!FileManager.default.fileExists(atPath: inbox.path), sourceLocation: location)
        }
    }

    func removeDefaults() { UserDefaults.standard.removePersistentDomain(forName: suite) }
}

extension VideoTransfer {
    /// Puts a file into the inbox, as the copy of Photos.
    static let copying = VideoTransfer { inbox, _ in
        let file = inbox.appending(path: "IMG_0042.MOV")
        try Data([1]).write(to: file)
        return file
    }

    /// Goes on until it is cancelled.
    static func endless(reporting fraction: Double? = nil) -> VideoTransfer {
        VideoTransfer { inbox, progress in
            if let fraction { progress(fraction) }
            try await Task.sleep(for: .seconds(600))
            return inbox
        }
    }
}
