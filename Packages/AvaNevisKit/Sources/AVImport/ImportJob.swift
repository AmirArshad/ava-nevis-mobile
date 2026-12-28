import AVCore
import Foundation

/// Points at which a test looks at the disk, as a relaunch after a crash would find it.
enum ImportStep: Hashable, Sendable {
    case folderMade, encoderMade
    /// Counted from 1, in each attempt.
    case pieceEncoded(Int)
    case encoded, saved
}

/// What an import works with. Tests replace the parts that take time or cannot be provoked.
struct ImportEnvironment: Sendable {
    var staging: StagingFolder
    var encoders: any AudioEncoderFactory
    var library: any FinishedImportSink
    var recorder: any Recorder
    var storage: any FreeStorageProvider
    var open: @Sendable (URL) async throws -> OpenedSound
    var patience = Patience()
    var maxDuration = ImportLimits.maxDuration
    var now: @Sendable () -> Date = { Date() }
    var reached: @Sendable (ImportStep) async -> Void = { _ in }

    /// Kept free, as the recorder does (`CaptureConfiguration.storageReserve`): an import must
    /// not take the room that the next recording needs.
    static let reserve: Int64 = 200_000_000
    /// The encoder is set to 64 kbit/s and may use a little more. The library's copy is not
    /// counted: on APFS it is a clone of the staged file and takes no room.
    static let encodedBytesPerSecond = 9_000.0
    /// How often one import begins anew when the system stops the reading.
    static let restarts = 5

    static func neededBytes(_ duration: TimeInterval) -> Int64 { Int64(duration * encodedBytesPerSecond) }

    var freeBytes: Int64? {
        // The folder is made only by the first import.
        var folder = staging.url
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder.deleteLastPathComponent() }
        return storage.freeBytes(at: folder)
    }

    func isRecording() async -> Bool { await recorder.status().phase != .idle }

    /// Begins again when the system took the reading away. It can do so several times while the
    /// app is not on the screen, so each wait is longer than the last.
    func restarting<Value>(_ work: () async throws -> Value) async throws -> Value {
        var count = 0
        while true {
            do { return try await work() } catch where ImportFailures.isInterruption(error) && count < Self.restarts {
                count += 1
                try await patience.sleep(.seconds(count))
            }
        }
    }
}

/// The source of one attempt. Used only on the reading queue, which runs the start before the
/// close that is queued after it.
private final class OpenedSource: @unchecked Sendable {
    private var source: (any SoundSource)?

    func start(_ opened: OpenedSound) throws { source = try opened.start() }
    func next() throws -> [Int16]? { try source?.next() }

    func close() {
        source?.close()
        source = nil
    }
}

/// One import from the first byte to the saved recording.
struct ImportJob: Sendable {
    let environment: ImportEnvironment
    let id: ImportID
    let candidate: ImportCandidate
    let options: RecordingOptions
    let progress: @Sendable (ImportProgress) -> Void

    @concurrent func run() async throws(ImportError) -> ImportedRecording {
        do {
            let importedAt = environment.now()
            try checkIdentity()
            try await waitForRecording()
            let folder = try writing { try environment.staging.make(.init(id: id, title: candidate.title)) }
            await environment.reached(.folderMade)
            let sound = try await environment.restarting { try await convert(into: folder) }
            try checkIdentity()
            await environment.reached(.encoded)
            try await waitForRecording()
            try Task.checkCancellation()
            progress(.saving)
            let recording = try await save(FinishedImport(
                id: id, audioFile: sound.file.url, importedAt: importedAt, duration: sound.file.duration, kind: sound.kind,
                title: candidate.title, audioOnly: options.audioOnly, transcription: options.transcription
            ))
            await environment.reached(.saved)
            environment.staging.remove(id)
            return ImportedRecording(
                recordingID: recording.id, title: recording.title, duration: recording.duration, isSilent: sound.peak < Self.audiblePeak
            )
        } catch {
            environment.staging.remove(id)
            throw ImportFailures.importError(error, file: candidate.file, identity: candidate.identity)
        }
    }

    private func checkIdentity() throws {
        guard try ImportCandidate.FileIdentity(of: candidate.file) == candidate.identity else { throw ImportError.changed }
    }

    private func writing<Value>(_ work: () throws -> Value) throws -> Value {
        do { return try work() } catch { throw WriteFailure(reason: error) }
    }

    /// Returns at once while nothing is recorded. - Returns: whether it had to wait.
    @discardableResult
    private func waitForRecording() async throws -> Bool {
        guard await environment.isRecording() else { return false }
        progress(.waitingForRecording)
        repeat {
            for await status in await environment.recorder.statusStream() where status.phase == .idle { break }
            try Task.checkCancellation()
            // Only after a stream that ended early. Asking again at once would never stop.
            guard await environment.isRecording() else { break }
            try await environment.patience.sleep(.seconds(1))
        } while true
        return true
    }

    // MARK: - Converting

    private struct Sound {
        var file: EncodedAudioFile
        var kind: ImportSourceKind
        var peak: Int
    }

    /// The least a sample must reach for the file to have something audible in it: 0.001 of
    /// full scale, -60 dBFS. The level is that of the mono mix, which is what gets saved.
    static let audiblePeak = 33

    /// The free storage is asked for after this many pieces, half a minute of sound or about
    /// 0.3 MB. When something else fills it faster, a write fails.
    private static let piecesPerStorageCheck = 30
    private static let progressInterval: Duration = .milliseconds(250)

    /// One attempt. Leaves no audio file behind when it throws.
    private func convert(into folder: URL) async throws -> Sound {
        let patience = environment.patience
        let queue = DispatchQueue(label: "import.reading", qos: .utility)
        let opened = try await patience.wait { [environment, candidate] in try await environment.open(candidate.file) }
        if let duration = opened.duration, duration > environment.maxDuration { throw ImportError.tooLong }
        let needed = opened.duration.map { ImportEnvironment.neededBytes($0) + ImportEnvironment.reserve }
        try checkStorage(needed: needed ?? ImportEnvironment.reserve, known: needed)
        progress(.converting(seconds: 0, total: opened.duration))

        // Before the first wait, so that a source is closed also when nobody took the answer of
        // its start. On its queue: a call that never came back still uses it.
        let source = OpenedSource()
        defer { queue.async { source.close() } }
        let watch = Patience.Watch()
        let watchdog = patience.watchdog(over: watch)
        defer { watchdog.cancel() }
        try await watch.run(on: queue) { try source.start(opened) }
        let audio = folder.appendingPathComponent("audio.\(environment.encoders.fileExtension)", isDirectory: false)
        let encoder = try writing { try environment.encoders.makeEncoder(at: audio, format: .capture) }
        var isFinished = false
        defer { if !isFinished { encoder.abandon() } }
        StagingFolder.protect(audio)
        await environment.reached(.encoderMade)

        var frames: Int64 = 0
        var peak = 0
        var pieces = 0
        var lastProgress = ContinuousClock.now
        while true {
            let waited = try await waitForRecording()
            guard let samples = try await watch.run(on: queue, { try source.next() }) else { break }
            frames += Int64(samples.count)
            let seconds = PCMFormat.capture.duration(ofFrames: frames)
            guard seconds <= environment.maxDuration else { throw ImportError.tooLong }
            guard seconds <= opened.longest else { throw ImportError.damaged }
            try writing { try samples.withUnsafeBufferPointer { try encoder.append($0) } }
            for sample in samples { peak = max(peak, abs(Int(sample))) }
            pieces += 1
            await environment.reached(.pieceEncoded(pieces))
            if pieces.isMultiple(of: Self.piecesPerStorageCheck) { try checkStorage(needed: ImportEnvironment.reserve, known: needed) }
            if waited || lastProgress.duration(to: .now) >= Self.progressInterval {
                lastProgress = .now
                // A total that turns out to be too short is no use to anybody.
                progress(.converting(seconds: seconds, total: opened.duration.map { max($0, seconds) }))
            }
        }
        guard frames > 0 else { throw opened.kind == .video ? ImportError.noSound : .damaged }
        let seconds = PCMFormat.capture.duration(ofFrames: frames)
        if let expected = opened.expected, expected - seconds > RecognizedFile.tolerance { throw ImportError.damaged }
        try await waitForRecording()
        try Task.checkCancellation()
        let file = try writing { try encoder.finish() }
        isFinished = true
        return Sound(file: file, kind: opened.kind, peak: peak)
    }

    private func checkStorage(needed: Int64, known: Int64?) throws {
        if let free = environment.freeBytes, free < needed { throw ImportError.notEnoughSpace(needed: known) }
    }

    // MARK: - Saving

    /// Goes on when the calling task is cancelled: the library's save is all or nothing.
    private func save(_ finished: FinishedImport) async throws -> Recording {
        let library = environment.library
        @Sendable func commit() async throws -> Recording { try await library.commit(finished) }
        return try await Task {
            do { return try await commit() } catch {
                // The new list can be in place although the save failed after that. The
                // recording is there then, and a second call completes what is left to do.
                if let listed = try? await library.recording(importedAs: finished.id) { return (try? await commit()) ?? listed }
                try? await library.forgetUnfinishedImport(finished.id)
                // The library's errors are sentences and do not say that the storage is full.
                if let free = environment.freeBytes, free < 1_000_000 { throw ImportError.notEnoughSpace(needed: nil) }
                throw WriteFailure(reason: error)
            }
        }.value
    }
}
