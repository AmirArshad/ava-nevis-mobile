import AVCore
import AVEncoding
@testable import AVImport
@testable import AVLibrary
import Foundation
import Testing

/// A recorder that does what the test says.
actor TestRecorder: Recorder {
    private var current = RecorderStatus.idle
    private let statuses = Broadcaster<RecorderStatus>()

    func set(_ phase: RecorderPhase) {
        current.phase = phase
        statuses.send(current)
    }

    func status() -> RecorderStatus { current }
    func statusStream() -> AsyncStream<RecorderStatus> { statuses.stream(initial: current) }
    func levelStream() -> AsyncStream<AudioLevel> { AsyncStream { $0.finish() } }
    func eventStream() -> AsyncStream<RecorderEvent> { AsyncStream { $0.finish() } }
    func start(_ options: RecordingOptions) throws(RecorderError) -> CaptureSessionID { throw .noAudio }
    func pause() {}
    func resume() {}
    func addMarker() {}
    func markIfRecording() -> MarkResult { .notMarked(.idle) }
    func stop() throws(RecorderError) -> StoppedRecording { throw .noAudio }
    func discard() {}
    func recoverableCaptures() -> [RecoverableCapture] { [] }
    func recover(_ id: CaptureSessionID) throws(RecorderError) -> StoppedRecording { throw .noAudio }
    func discardRecoverable(_ id: CaptureSessionID) {}
    func keptCaptures() -> KeptCaptures { KeptCaptures() }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) throws(RawAudioExportError) -> RawAudioExport { throw .notFound }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

struct TestStorage: FreeStorageProvider {
    let free = Locked<Int64?>(100_000_000_000)
    func freeBytes(at url: URL) -> Int64? { free.value }
}

/// Sound that was never in a file.
final class MadeSource: SoundSource, @unchecked Sendable {
    let read: @Sendable (Int) throws -> [Int16]?
    private var count = 0
    private let closed: @Sendable () -> Void
    init(_ read: @escaping @Sendable (Int) throws -> [Int16]?, closed: @escaping @Sendable () -> Void = {}) {
        self.read = read
        self.closed = closed
    }
    func next() throws -> [Int16]? {
        count += 1
        return try read(count)
    }
    func close() { closed() }
}

extension OpenedSound {
    /// `pieces` seconds of a tone, with what happens at the start and at each read, and with
    /// the closes counted.
    static func watched(
        pieces: Int = 3, closes: Locked<Int> = Locked(0),
        starting: @escaping @Sendable () -> Void = {}, reading: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> OpenedSound {
        let tone = Made.tone(seconds: 1).map { Int16($0 * 32_767) }
        return OpenedSound(kind: .audio, claimed: Double(pieces), expected: nil, longest: 1e6) {
            starting()
            return MadeSource({ reading($0); return $0 <= pieces ? tone : nil }, closed: { closes.change { $0 += 1 } })
        }
    }

    /// `pieces` seconds of a tone, one after the other.
    static func made(pieces: Int, duration: TimeInterval? = nil, longest: TimeInterval = 1e6, read: (@Sendable (Int) throws -> [Int16]?)? = nil) -> OpenedSound {
        let tone = Made.tone(seconds: 1).map { Int16($0 * 32_767) }
        return OpenedSound(kind: .audio, claimed: duration ?? Double(pieces), expected: nil, longest: longest) {
            MadeSource(read ?? { $0 <= pieces ? tone : nil })
        }
    }
}

/// The ticks of `Patience`, given by hand, so that no test depends on the clock.
final class Ticker: @unchecked Sendable {
    private static let tick = Duration.seconds(3_600)
    private let condition = NSCondition()
    private var sleepers: [(number: Int, wake: AsyncStream<Void>.Continuation)] = []
    private var number = 0

    func use(in environment: inout ImportEnvironment, limit: Int) {
        environment.patience.tick = Self.tick
        environment.patience.limit = limit
        environment.patience.sleep = { [self] in
            if $0 == Self.tick { try await sleep() } else { try await Task.sleep(for: $0) }
        }
    }

    private func sleep() async throws {
        try Task.checkCancellation()
        let (woken, wake) = AsyncStream.makeStream(of: Void.self)
        let mine = condition.withLock {
            number += 1
            sleepers.append((number, wake))
            condition.broadcast()
            return number
        }
        wake.onTermination = { [self] _ in condition.withLock { sleepers.removeAll { $0.number == mine } } }
        for await _ in woken { return }
        throw CancellationError()
    }

    /// One tick. Blocks until it has been dealt with, which shows by the next sleep.
    /// - Parameter isLast: the tick that ends the watching, after which nobody sleeps again.
    func tick(isLast: Bool = false) {
        let deadline = Date(timeIntervalSinceNow: 30)
        condition.lock()
        while sleepers.isEmpty {
            guard condition.wait(until: deadline) else {
                condition.unlock()
                Issue.record("Nobody waits for a tick")
                return
            }
        }
        let wake = sleepers.removeFirst().wake
        let seen = number
        condition.unlock()
        wake.yield()
        wake.finish()
        guard !isLast else { return }
        condition.lock()
        defer { condition.unlock() }
        while number == seen {
            guard condition.wait(until: deadline) else {
                Issue.record("The tick was not dealt with")
                return
            }
        }
    }

    func ticks(_ count: Int) { for _ in 0..<count { tick() } }
}

/// The app's folders in a place of their own, with the real library, encoder and decoder.
final class TestApp: Sendable {
    let base: URL
    let directories: AppDirectories
    let recorder = TestRecorder()
    let storage = TestStorage()
    let progress = Locked<[ImportProgress]>([])

    /// - Parameter copying: the folders of another app as they are at this moment.
    init(copying other: TestApp? = nil) throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("AVImportTests-\(UUID().uuidString)", isDirectory: true)
        directories = AppDirectories(root: base.appendingPathComponent("AvaNevis"), exports: base.appendingPathComponent("Exports"))
        try FileManager.default.createDirectory(at: base.appendingPathComponent("picked"), withIntermediateDirectories: true)
        if let other {
            try FileManager.default.copyItem(at: other.directories.root, to: directories.root)
        } else {
            try FileManager.default.createDirectory(at: directories.root, withIntermediateDirectories: true)
        }
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func library(hooks: LibraryHooks = LibraryHooks()) -> FileRecordingLibrary { FileRecordingLibrary(directories: directories, hooks: hooks) }

    func importer(library: (any FinishedImportSink)? = nil, encoders: any AudioEncoderFactory = OpusFileEncoderFactory(), _ change: (inout ImportEnvironment) -> Void = { _ in }) -> FileImporter {
        let library = library ?? self.library()
        var environment = ImportEnvironment(
            staging: StagingFolder(url: directories.importStaging), encoders: encoders, library: library, recorder: recorder,
            storage: storage, open: { try await OpenedSound.open($0, decoder: AudioFileDecoder()) }
        )
        change(&environment)
        return FileImporter(environment)
    }

    func picked(_ name: String) -> URL { base.appendingPathComponent("picked/\(name)") }

    @discardableResult
    func pick(_ data: Data, as name: String) throws -> URL {
        try data.write(to: picked(name))
        return picked(name)
    }

    /// One of the committed files, under any name.
    func pick(fixture: String, as name: String? = nil) throws -> URL {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(fixture)", withExtension: nil))
        return try pick(Data(contentsOf: url), as: name ?? fixture)
    }

    func run(_ file: URL, with importer: FileImporter? = nil, _ options: RecordingOptions = RecordingOptions()) async throws -> ImportedRecording {
        let importer = importer ?? self.importer()
        let candidate = try await importer.inspect(file)
        return try await importer.run(candidate, as: ImportID(), options: options) { step in self.progress.change { $0.append(step) } }
    }

    /// The error of an import that must fail, with nothing left of it anywhere.
    func failure(_ file: URL, with importer: FileImporter? = nil) async -> ImportError? {
        do {
            _ = try await run(file, with: importer)
            Issue.record("The import went through")
            return nil
        } catch {
            #expect(staged == [])
            #expect(audio == [])
            return error as? ImportError
        }
    }

    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    var staged: [String] { names(directories.importStaging) }
    var saved: [String] { names(directories.recordings) }
    var audio: [String] { saved.filter { $0.contains(".opus") || $0.hasPrefix(".meeting-commit-") } }

    /// What was saved, as raw audio.
    func sound(_ id: RecordingID) async throws -> [Int16] {
        let reader = try AudioFileDecoder().openReader(for: await library().audioURL(for: id))
        #expect(reader.format == .capture)
        var all: [Int16] = []
        while true {
            let samples = try reader.read(maxFrames: 1 << 20)
            if samples.isEmpty { return all }
            all += samples
        }
    }
}

/// The root mean square of a stretch in seconds, 1 for full scale.
func level(_ samples: [Int16], _ range: Range<Double>) -> Double {
    let part = samples[Int(range.lowerBound * 48_000)..<min(samples.count, Int(range.upperBound * 48_000))]
    return (part.reduce(0.0) { $0 + pow(Double($1) / 32_768, 2) } / Double(max(1, part.count))).squareRoot()
}

/// How much of a frequency is in it: the amplitude of that tone.
func amplitude(of frequency: Double, in samples: [Int16], _ range: Range<Double>) -> Double {
    let part = samples[Int(range.lowerBound * 48_000)..<Int(range.upperBound * 48_000)]
    var (real, imaginary) = (0.0, 0.0)
    for (index, sample) in part.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(index) / 48_000
        real += Double(sample) / 32_768 * cos(angle)
        imaginary += Double(sample) / 32_768 * sin(angle)
    }
    return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(part.count)
}

func until(_ condition: @Sendable () async -> Bool) async throws {
    // Long, for a Mac that is busy: it ends as soon as the condition holds.
    for _ in 0..<20_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("It never happened")
}
