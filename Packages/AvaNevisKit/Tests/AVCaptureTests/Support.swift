import AVCore
import Foundation
import Testing
@testable import AVCapture

/// Time that moves only when a test moves it. `sleep` ends only by cancellation or
/// when the time has been reached.
final class ManualClock: CaptureClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var sleepers: [UUID: TimeInterval] = [:]
    static let start = Date(timeIntervalSince1970: 1_790_000_000)

    func date() -> Date { Self.start.addingTimeInterval(seconds()) }
    func seconds() -> TimeInterval { lock.withLock { now } }
    func advance(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
    /// How far ahead each of those who sleep wakes, the nearest first.
    var wakes: [TimeInterval] { lock.withLock { sleepers.values.map { $0 - now }.sorted() } }
    func sleep(for seconds: TimeInterval) async throws {
        let id = UUID()
        let end = lock.withLock {
            sleepers[id] = now + seconds
            return now + seconds
        }
        let remove = { @Sendable [self] in lock.withLock { sleepers[id] = nil } }
        defer { remove() }
        // A cancelled sleep is gone at once, not when its task gets to run.
        try await withTaskCancellationHandler {
            while self.seconds() < end { try await Task.sleep(for: .milliseconds(2)) }
        } onCancel: {
            remove()
        }
    }
}

struct TestFailure: Error {}

/// Waits for something another task does. Gives up with an error, so that a failure
/// fails one test and does not hang the whole run.
func until(_ what: Comment, _ location: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(30)
    while !(await condition()) {
        guard ContinuousClock.now < end else {
            Issue.record("Did not happen in time: \(what)", sourceLocation: location)
            throw TestFailure()
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Holds whoever passes until it is opened.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var isReached: Bool { lock.withLock { arrivals > 0 } }

    func pass() async {
        await withCheckedContinuation { continuation in
            let passes = lock.withLock {
                arrivals += 1
                if !isOpen { waiting.append(continuation) }
                return isOpen
            }
            if passes { continuation.resume() }
        }
    }

    func open() {
        let released = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        for continuation in released { continuation.resume() }
    }
}

/// A microphone that hangs in `open` or `close` until the test lets it go on.
final class GatedSource: AudioSource, @unchecked Sendable {
    let inner: SyntheticAudioSource
    private let lock = NSLock()
    private var opening: Gate?
    private var closing: Gate?
    private var afterOpening: @Sendable () -> Void = {}

    init(_ inner: SyntheticAudioSource) { self.inner = inner }

    /// The next `open` hangs. `then` runs once it has gone through, before it returns.
    func holdNextOpen(then: @escaping @Sendable () -> Void = {}) -> Gate {
        let gate = Gate()
        lock.withLock { opening = gate; afterOpening = then }
        return gate
    }

    func holdNextClose() -> Gate {
        let gate = Gate()
        lock.withLock { closing = gate }
        return gate
    }

    func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor? {
        let (gate, then) = lock.withLock {
            defer { opening = nil; afterOpening = {} }
            return (opening, afterOpening)
        }
        await gate?.pass()
        let input = try await inner.open(deliver: deliver)
        then()
        return input
    }

    func close() async {
        let gate = lock.withLock { defer { closing = nil }; return closing }
        await gate?.pass()
        await inner.close()
    }

    func shutDown() async { await inner.shutDown() }
}

/// "Encodes" by writing the raw bytes, so tests can compare every sample.
final class RawEncoderFactory: AudioEncoderFactory, @unchecked Sendable {
    let fileExtension = "raw"
    private let lock = NSLock()
    private var made = 0
    private var appendsLeft: Int?
    private var finishFails = false
    private var dropsFrames = false

    var encodersMade: Int { lock.withLock { made } }
    /// The encoder made next fails after this many appends. Later ones work.
    func failOnce(afterAppends count: Int) { lock.withLock { appendsLeft = count } }
    func failNextFinish() { lock.withLock { finishFails = true } }
    /// The next encoder claims success for a file that misses audio.
    func loseAudioOnce() { lock.withLock { dropsFrames = true } }

    func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder {
        try lock.withLock {
            made += 1
            defer { appendsLeft = nil; finishFails = false; dropsFrames = false }
            return try RawEncoder(url, format, appendsLeft: appendsLeft, finishFails: finishFails, dropsFrames: dropsFrames)
        }
    }
}

final class RawEncoder: IncrementalAudioEncoder {
    let url: URL, format: PCMFormat, finishFails: Bool, dropsFrames: Bool
    var appendsLeft: Int?
    var fd: Int32
    var frames: Int64 = 0

    init(_ url: URL, _ format: PCMFormat, appendsLeft: Int?, finishFails: Bool, dropsFrames: Bool) throws {
        self.url = url
        self.format = format
        self.appendsLeft = appendsLeft
        self.finishFails = finishFails
        self.dropsFrames = dropsFrames
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw TestFailure() }
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        if let left = appendsLeft {
            if left == 0 { throw TestFailure() }
            appendsLeft = left - 1
        }
        let bytes = UnsafeRawBufferPointer(samples)
        guard write(fd, bytes.baseAddress, bytes.count) == bytes.count else { throw TestFailure() }
        frames += Int64(samples.count)
    }

    func finish() throws -> EncodedAudioFile {
        if finishFails { throw TestFailure() }
        try DurableFile.sync(fileDescriptor: fd)
        close(fd)
        fd = -1
        let count = dropsFrames ? frames - 1 : frames
        return EncodedAudioFile(url: url, frameCount: count, duration: format.duration(ofFrames: count), byteCount: frames * 2)
    }

    func abandon() {
        if fd >= 0 { close(fd); fd = -1 }
        unlink(url.path)
    }

    deinit { if fd >= 0 { close(fd) } }
}

/// The library's side: copies the audio, idempotent by session ID.
final class TestLibrary: FinishedCaptureSink, @unchecked Sendable {
    struct Entry { var id: RecordingID; var capture: FinishedCapture; var samples: [Int16] }
    private let lock = NSLock()
    private var entries: [CaptureSessionID: Entry] = [:]
    private var callCount = 0
    private var failuresLeft = 0
    private var folderExisted = true
    private var deleted: Set<CaptureSessionID> = []
    private var cannotAnswer = false
    private var forgetFails = false
    private var forgotten: [CaptureSessionID] = []

    var calls: Int { lock.withLock { callCount } }
    var saved: [Entry] { lock.withLock { Array(entries.values) } }
    /// Whether the capture folder still had its raw audio at every commit.
    var rawAudioWasThere: Bool { lock.withLock { folderExisted } }
    func failNext(_ count: Int = 1) { lock.withLock { failuresLeft = count } }
    func refuseToAnswer(_ refuse: Bool) { lock.withLock { cannotAnswer = refuse } }
    func refuseToForget(_ refuse: Bool) { lock.withLock { forgetFails = refuse } }
    var forgottenCaptures: [CaptureSessionID] { lock.withLock { forgotten } }
    /// The user deletes the recording.
    func delete(_ id: CaptureSessionID) { lock.withLock { entries[id] = nil; _ = deleted.insert(id) } }
    /// The recording's audio is gone, and nobody deleted it.
    func lose(_ id: CaptureSessionID) { lock.withLock { entries[id] = nil } }

    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState {
        try lock.withLock {
            if cannotAnswer { throw TestFailure() }
            if let known = entries[sessionID] { return .saved(known.id) }
            return deleted.contains(sessionID) ? .deleted : .notSaved
        }
    }

    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws {
        try lock.withLock {
            if forgetFails { throw TestFailure() }
            forgotten.append(sessionID)
        }
    }

    func commit(_ capture: FinishedCapture) async throws -> RecordingID {
        try lock.withLock {
            callCount += 1
            if failuresLeft > 0 { failuresLeft -= 1; throw TestFailure() }
            if let known = entries[capture.sessionID] { return known.id }
            let folder = capture.audioFile.deletingLastPathComponent()
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            folderExisted = folderExisted && names.contains { $0.hasSuffix(".pcm") }
            let data = try Data(contentsOf: capture.audioFile)
            let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let id = RecordingID("20261225_00000\(entries.count)")
            entries[capture.sessionID] = Entry(id: id, capture: capture, samples: samples)
            return id
        }
    }
}

final class TestStorage: FreeStorageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64? = 100_000_000_000
    func set(_ value: Int64?) { lock.withLock { bytes = value } }
    func freeBytes(at url: URL) -> Int64? { lock.withLock { bytes } }
}

/// A disk that can be told to fail.
final class TestDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var writeErrors: [Int32] = []
    private var manifestErrors: [Int32] = []
    private var writeAlwaysFails: Int32?
    private var badReads: Set<Int> = []
    private var truncateFails = false
    private var truncatesWaitForSync = false
    private var waitingTruncates: [Int32: Int64] = [:]
    private var removeAllowed = true
    private var attempts = 0

    var writeAttempts: Int { lock.withLock { attempts } }
    func failWrites(_ errors: [Int32]) { lock.withLock { writeErrors = errors } }
    func failAllWrites(_ error: Int32?) { lock.withLock { writeAlwaysFails = error } }
    /// 0 lets one write through.
    func failManifests(_ errors: [Int32]) { lock.withLock { manifestErrors = errors } }
    /// This read, counted from 1, fails with EIO.
    func failRead(call: Int) { _ = lock.withLock { badReads.insert(call) } }
    func failTruncates(_ fail: Bool) { lock.withLock { truncateFails = fail } }
    /// A shorter length reaches the drive only when the file is synced, and a power
    /// cut comes before the system writes it by itself.
    func loseUnsyncedTruncates() { lock.withLock { truncatesWaitForSync = true } }
    func forbidRemoving(_ forbid: Bool) { lock.withLock { removeAllowed = !forbid } }
    private var reads = 0
    private var armed = false
    /// True the first time only.
    func armOnce() -> Bool { lock.withLock { defer { armed = true }; return !armed } }

    var operations: CaptureFileOperations {
        var files = CaptureFileOperations.live
        files.write = { [self] fd, bytes in
            let error: Int32? = lock.withLock {
                attempts += 1
                return writeAlwaysFails ?? (writeErrors.isEmpty ? nil : writeErrors.removeFirst())
            }
            if let error {
                // A failing disk may take part of the data first.
                _ = Darwin.write(fd, bytes.baseAddress, min(1001, bytes.count))
                throw CaptureFileOperations.posixError(error)
            }
            // Short writes are legal and must be continued.
            return try CaptureFileOperations.live.write(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(60_001)))
        }
        // Forcing to the drive is slow and shows nothing in a test; the test in real
        // time uses the live operations.
        files.sync = { [self] fd in
            if let length = lock.withLock({ waitingTruncates.removeValue(forKey: fd) }) {
                try CaptureFileOperations.live.truncate(fd, length)
            }
        }
        files.truncate = { [self] fd, length in
            let waits = try lock.withLock {
                if truncateFails { throw CaptureFileOperations.posixError(EIO) }
                if truncatesWaitForSync { waitingTruncates[fd] = length }
                return truncatesWaitForSync
            }
            if !waits { try CaptureFileOperations.live.truncate(fd, length) }
        }
        files.writeManifest = { [self] data, url in
            let error: Int32? = lock.withLock { manifestErrors.isEmpty ? nil : manifestErrors.removeFirst() }
            if let error, error != 0 { throw CaptureFileOperations.posixError(error) }
            try data.write(to: url, options: .atomic)
        }
        files.read = { [self] fd, bytes in
            let fails = lock.withLock { reads += 1; return badReads.contains(reads) }
            if fails { throw CaptureFileOperations.posixError(EIO) }
            return try CaptureFileOperations.live.read(fd, bytes)
        }
        files.remove = { [self] url in
            guard lock.withLock({ removeAllowed }) else { throw TestFailure() }
            try CaptureFileOperations.live.remove(url)
        }
        return files
    }
}

/// Stops a recorder for good at one step, like a crash: it never gets further.
final class CrashPoint: @unchecked Sendable {
    private let step: CaptureStep
    private let reached: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation

    init(_ step: CaptureStep) {
        self.step = step
        (reached, signal) = AsyncStream.makeStream()
    }

    var hook: @Sendable (CaptureStep) async -> Void {
        { [self] step in
            guard step == self.step else { return }
            signal.finish()
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
    }

    func wait() async { for await _ in reached {} }
}

/// The recorders made so far on one set of folders. Making the next one stands for
/// the next launch, so the ones before it die first, also when a test still holds
/// them: their locks go, and nothing is cleaned up.
final class Launches: @unchecked Sendable {
    private struct Entry { weak var recorder: CaptureRecorder? }
    private let lock = NSLock()
    private var made: [Entry] = []

    func add(whileOthersLive: Bool, _ make: () -> CaptureRecorder) -> CaptureRecorder {
        lock.withLock {
            if !whileOthersLive {
                for entry in made { entry.recorder?.simulateProcessDeath() }
                made = []
            }
            let recorder = make()
            made.append(Entry(recorder: recorder))
            return recorder
        }
    }
}

/// Where the tests make their folders: scripts/test.sh names a folder on a RAM disk
/// in `AVANEVIS_TEST_FOLDER`, as they mostly wait for a real disk.
let scratchFolder = ProcessInfo.processInfo.environment["AVANEVIS_TEST_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default.temporaryDirectory

/// One set of folders and doubles; several recorders can live on it in turn.
final class Bench: Sendable {
    let root: URL
    let clock = ManualClock()
    let encoders = RawEncoderFactory()
    let library = TestLibrary()
    let storage = TestStorage()
    let disk = TestDisk()
    let source: SyntheticAudioSource
    let launches = Launches()

    init(source: SyntheticAudioSource = SyntheticAudioSource()) {
        self.source = source
        root = scratchFolder.appendingPathComponent("capture-tests-\(UUID().uuidString)")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var directories: AppDirectories { AppDirectories(root: root, exports: root.appendingPathComponent("exports")) }

    /// A recorder after a launch; see `Launches`. With `whileOthersLive` it is a second
    /// one beside those that run.
    func recorder(
        source: (any AudioSource)? = nil, whileOthersLive: Bool = false, flag: RecordingFlag? = nil, files: CaptureFileOperations? = nil,
        configure: (inout CaptureConfiguration) -> Void = { _ in },
        hook: (@Sendable (CaptureStep) async -> Void)? = nil
    ) -> CaptureRecorder {
        var configuration = CaptureConfiguration()
        // Tests call `tick` themselves.
        configuration.tickInterval = 1_000_000_000
        configure(&configuration)
        let source = source ?? self.source
        return launches.add(whileOthersLive: whileOthersLive) {
            CaptureRecorder(
                directories: directories, encoders: encoders, library: library, makeSource: { source },
                clock: clock, storage: storage, configuration: configuration, files: files ?? disk.operations, hook: hook, flag: flag
            )
        }
    }

    /// Lets time pass with audio arriving, 100 ms at a time.
    func record(_ recorder: CaptureRecorder, seconds: TimeInterval) async {
        for _ in 0..<Int((seconds * 10).rounded()) {
            clock.advance(0.1)
            source.deliver(seconds: 0.1)
            await recorder.tick()
        }
        await recorder.settle()
    }

    /// Lets time pass without audio.
    func pass(_ recorder: CaptureRecorder, seconds: TimeInterval) async {
        clock.advance(seconds)
        await recorder.tick()
        await recorder.settle()
    }

    func folder(_ id: CaptureSessionID) -> URL { directories.captures.appendingPathComponent("\(id).capture") }
    func files(_ id: CaptureSessionID) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder(id).path)) ?? []).sorted()
    }
    func exists(_ id: CaptureSessionID) -> Bool { FileManager.default.fileExists(atPath: folder(id).path) }
    func manifest(_ id: CaptureSessionID) throws -> CaptureManifest {
        guard case .valid(let manifest) = ManifestReading(try Data(contentsOf: folder(id).appendingPathComponent("manifest.json")))
        else { throw TestFailure() }
        return manifest
    }
    func pieceURL(_ id: CaptureSessionID, _ index: Int) -> URL {
        folder(id).appendingPathComponent(CaptureManifest.Piece.fileName(index))
    }
}

func pattern(seconds: TimeInterval) -> [Int16] { SyntheticAudioSource.samples(0..<PCMFormat.capture.frames(in: seconds)) }

/// Compares without printing a million numbers.
func isPattern(_ samples: [Int16]?, seconds: TimeInterval) -> Bool { samples == pattern(seconds: seconds) }

func near(_ a: TimeInterval?, _ b: TimeInterval) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }

func failure<T>(_ work: () async throws(RecorderError) -> T) async -> RecorderError? {
    do { _ = try await work(); return nil } catch { return error }
}
