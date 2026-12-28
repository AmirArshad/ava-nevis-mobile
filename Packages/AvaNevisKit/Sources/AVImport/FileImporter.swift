import AVCore
import Foundation
import os

/// Takes the sound out of audio and video files: Ogg Opus with the app's own decoder,
/// everything else with the system's reader. What a file is, its content decides.
///
/// Make one per process, as for the recorder: `removeLeftovers` takes everything in the staging
/// folder for the remains of an earlier run. It never touches the audio session.
public actor FileImporter: MediaImporter {
    private static let log = Logger(subsystem: "AvaNevis", category: "import")

    private let environment: ImportEnvironment
    private var leftovers: Task<[UnfinishedImport], Never>?
    private var areLeftoversReported = false
    private var isRunning = false

    public init(
        directories: AppDirectories,
        encoders: any AudioEncoderFactory,
        decoder: any AudioFileDecoding,
        library: any FinishedImportSink,
        recorder: any Recorder,
        storage: any FreeStorageProvider = VolumeFreeStorage()
    ) {
        self.init(ImportEnvironment(
            staging: StagingFolder(url: directories.importStaging), encoders: encoders, library: library, recorder: recorder,
            storage: storage, open: { try await OpenedSound.open($0, decoder: decoder) }
        ))
    }

    init(_ environment: ImportEnvironment) {
        var environment = environment
        environment.patience.isRecording = { [recorder = environment.recorder] in await recorder.status().phase != .idle }
        self.environment = environment
    }

    // MARK: Leftovers

    public func removeLeftovers() async -> [UnfinishedImport] {
        let unfinished = await leftoversRemoved()
        // Told once, also when an import was faster than the launch.
        defer { areLeftoversReported = true }
        return areLeftoversReported ? [] : unfinished
    }

    @discardableResult
    private func leftoversRemoved() async -> [UnfinishedImport] {
        if let leftovers { return await leftovers.value }
        let task = Task { await Self.removeLeftovers(environment) }
        leftovers = task
        return await task.value
    }

    private static func removeLeftovers(_ environment: ImportEnvironment) async -> [UnfinishedImport] {
        var unfinished: [UnfinishedImport] = []
        for (name, note) in environment.staging.leftovers() {
            if let note {
                do {
                    if try await environment.library.recording(importedAs: note.id) == nil {
                        try await environment.library.forgetUnfinishedImport(note.id)
                        unfinished.append(.init(id: note.id, title: note.title))
                    }
                } catch {
                    // The library cannot be asked now. The next launch asks again.
                    continue
                }
            }
            environment.staging.remove(name)
        }
        return unfinished.sorted { $0.title < $1.title }
    }

    // MARK: Importing

    public func inspect(_ file: URL) async throws(ImportError) -> ImportCandidate {
        await leftoversRemoved()
        var identity: ImportCandidate.FileIdentity?
        do {
            let found = try ImportCandidate.FileIdentity(of: file)
            identity = found
            let sound = try await environment.restarting { [environment] in
                try await environment.patience.wait { try await environment.open(file) }
            }
            if let duration = sound.duration, duration > environment.maxDuration { throw ImportError.tooLong }
            return ImportCandidate(
                file: file, kind: sound.kind, title: file.deletingPathExtension().lastPathComponent, duration: sound.duration,
                audioTrackCount: sound.trackCount, neededBytes: sound.duration.map(ImportEnvironment.neededBytes),
                freeBytes: environment.freeBytes.map { max(0, $0 - ImportEnvironment.reserve) }, identity: found
            )
        } catch {
            // The sentence on the screen covers many reasons. Codes only, never a name.
            if !(error is CancellationError) {
                Self.log.error("Not readable when looked at: \(FailureCodes.text(error), privacy: .public)")
            }
            throw ImportFailures.importError(error, file: file, identity: identity)
        }
    }

    public func run(
        _ candidate: ImportCandidate, as id: ImportID, options: RecordingOptions, progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws(ImportError) -> ImportedRecording {
        guard !isRunning else { throw .busy }
        isRunning = true
        defer { isRunning = false }
        await leftoversRemoved()
        return try await ImportJob(environment: environment, id: id, candidate: candidate, options: options, progress: progress).run()
    }

    // MARK: Copies that the system hands over

    public func makeInbox() async throws(ImportError) -> URL {
        await leftoversRemoved()
        do { return try environment.staging.makeInbox() } catch { throw ImportFailures.writing(error) }
    }

    public func removeInbox(_ folder: URL) async {
        await leftoversRemoved()
        environment.staging.removeInbox(folder)
    }
}
