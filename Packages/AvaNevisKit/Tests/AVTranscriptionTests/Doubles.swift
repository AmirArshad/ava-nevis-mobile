import AVCore
import Foundation
import Testing
@testable import AVTranscription

// MARK: - Library

actor FakeLibrary: RecordingLibrary {
    enum SaveBehaviour {
        case normal, hangBeforeSaving, hangAfterSaving, fail
        /// The user deletes the recording just before the save.
        case deletedBeforeSaving
    }

    private(set) var records: [RecordingID: Recording] = [:]
    private(set) var transcripts: [RecordingID: Transcript] = [:]
    /// Every transcript handed over, in order.
    private(set) var saves: [Transcript] = []
    /// Calls, also those that never came to an end.
    private(set) var saveCalls = 0
    private var behaviour = SaveBehaviour.normal
    private var refusesFailures = false
    /// What is hand-made on the current transcripts.
    private(set) var handwork: [RecordingID: TranscriptHandwork] = [:]
    private var handworkIsUnreadable = false
    /// The answers handed over with `saves`.
    private(set) var answers: [ReplacementAnswer?] = []
    /// Older transcripts that a save kept.
    private(set) var kept: [Transcript] = []
    private var refusesPending = false
    private let folder: URL

    init(folder: URL) { self.folder = folder }

    nonisolated func file(_ id: RecordingID) -> URL { folder.appendingPathComponent("meeting_\(id).wav") }

    func add(_ recording: Recording, audio: Data = Data("audio".utf8)) throws {
        records[recording.id] = recording
        try audio.write(to: file(recording.id))
    }

    func setSaveBehaviour(_ behaviour: SaveBehaviour) { self.behaviour = behaviour }
    /// `markTranscriptionFailed` throws, as on a full disk.
    func setRefusesFailures(_ refuses: Bool) { refusesFailures = refuses }
    func setHandwork(_ value: TranscriptHandwork?, _ id: RecordingID = World.id) { handwork[id] = value }
    func setHandworkIsUnreadable(_ unreadable: Bool) { handworkIsUnreadable = unreadable }
    func setRefusesPending(_ refuses: Bool) { refusesPending = refuses }
    func transcriptHandwork(for id: RecordingID) async throws -> TranscriptHandwork? {
        if handworkIsUnreadable { throw LibraryError.writeFailed("unreadable") }
        return handwork[id]
    }
    func remove(_ id: RecordingID) { records[id] = nil }
    func status(_ id: RecordingID) -> TranscriptionStatus? { records[id]?.transcription }

    func recordings() async throws -> [Recording] { records.values.sorted { $0.date > $1.date } }
    func recording(_ id: RecordingID) async throws -> Recording? { records[id] }
    func changes() async -> AsyncStream<LibraryChange> { AsyncStream { $0.finish() } }
    func rename(_ id: RecordingID, to title: String) async throws {}
    func delete(_ id: RecordingID) async throws { records[id] = nil }
    func recentlyDeleted() async throws -> [DeletedRecording] { [] }
    func restore(_ id: DeletedRecordingID) async throws -> RecordingID { throw LibraryError.notInRecentlyDeleted(id) }
    func deletePermanently(_ id: DeletedRecordingID) async throws { throw LibraryError.notInRecentlyDeleted(id) }
    func deletePermanently(_ ids: [DeletedRecordingID]) async throws {}
    func recentlyDeletedUnreadableCount() async throws -> Int { 0 }
    func unreadableRecentlyDeleted() async throws -> [UnreadableDeletedEntry] { [] }
    func removeUnreadableDeleted(_ id: DeletedRecordingID) async throws { throw LibraryError.notInRecentlyDeleted(id) }
    func attention() async -> LibraryAttention { LibraryAttention() }
    func purgeExpiredRecentlyDeleted() async throws -> Int { 0 }
    func recentlyDeletedByteCount() async throws -> Int64 { 0 }
    func setTag(_ tag: String?, for id: RecordingID) async throws {}
    func audioURL(for id: RecordingID) async throws -> URL {
        guard records[id] != nil else { throw LibraryError.notFound(id) }
        return file(id)
    }
    func transcript(for id: RecordingID) async throws -> Transcript? { transcripts[id] }

    func saveTranscript(_ transcript: Transcript, for id: RecordingID) async throws {
        try await saveTranscript(transcript, for: id, replacing: nil)
    }

    func saveTranscript(_ transcript: Transcript, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws {
        saveCalls += 1
        if behaviour == .hangBeforeSaving { await hangForever() }
        if behaviour == .fail { throw LibraryError.writeFailed("full") }
        if behaviour == .deletedBeforeSaving { records[id] = nil }
        guard records[id] != nil else { throw LibraryError.notFound(id) }
        if let hand = handwork[id], !hand.isEmpty, answer?.stamp != hand.stamp { throw LibraryError.replacementNotAnswered(id) }
        saves.append(transcript)
        answers.append(answer)
        if let old = transcripts[id], answer?.choice == .keepAlongside { kept.append(old) }
        handwork[id] = nil
        transcripts[id] = transcript
        records[id]?.transcription = .completed
        records[id]?.engineRun = transcript.engineRun
        records[id]?.transcriptionRequest = nil
        if behaviour == .hangAfterSaving { await hangForever() }
    }

    func keepTranscriptionRequest(_ request: TranscriptionRequest, for id: RecordingID) async throws {
        records[id]?.transcriptionRequest = request
    }

    func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) async throws {
        guard records[id] != nil else { throw LibraryError.notFound(id) }
        if refusesPending { throw LibraryError.writeFailed("full") }
        records[id]?.transcription = .pending
        records[id]?.transcriptionRequest = request
    }

    func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) async throws {
        guard records[id] != nil else { throw LibraryError.notFound(id) }
        if refusesFailures { throw LibraryError.writeFailed("full") }
        records[id]?.transcription = .failed(code: code, message: message)
    }

    func search(_ query: String) async throws -> SearchResult { SearchResult(hits: []) }
    func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) async throws -> URL { file(id) }
    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState { .notSaved }
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws {}
    func commit(_ capture: FinishedCapture) async throws -> RecordingID { fatalError("not used") }
}

/// Stands for the app being killed here: nothing after this line ever runs.
func hangForever() async {
    await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
}

// MARK: - Audio

struct FakeDecoder: AudioFileDecoding {
    var format = PCMFormat(sampleRate: 16_000, channels: 1)
    var seconds: Double
    /// Silent stretches; a steady tone everywhere else.
    var silences: [ClosedRange<Double>] = []
    var fails = false
    /// The file ends here although its header says otherwise.
    var truncatedAt: Double?
    /// Runs in the middle of every read.
    var whileReading: (@Sendable () -> Void)?

    func openReader(for url: URL) throws -> any AudioFileReader {
        if fails { throw LibraryError.damaged("not audio") }
        return Reader(self)
    }

    final class Reader: AudioFileReader {
        let source: FakeDecoder
        let format: PCMFormat
        let frameCount: Int64
        private var position: Int64 = 0

        init(_ source: FakeDecoder) {
            self.source = source
            format = source.format
            frameCount = source.format.frames(in: source.seconds)
        }

        func seek(toFrame frame: Int64) throws { position = frame }

        func read(maxFrames: Int) throws -> [Int16] {
            source.whileReading?()
            let end = min(source.truncatedAt.map(format.frames(in:)) ?? frameCount, frameCount)
            // Short reads, as real decoders do.
            let count = max(0, min(Int64(min(maxFrames, 5_760)), end - position))
            // Whole half-waves at once: these tests read minutes of audio.
            var samples: [Int16] = []
            samples.reserveCapacity(Int(count) * format.channels)
            var frame = position
            while frame < position + count {
                let next = min((frame / 40 + 1) * 40, position + count)
                let time = format.duration(ofFrames: frame)
                let value: Int16 = source.silences.contains { $0.contains(time) } ? 0 : (frame / 40) % 2 == 0 ? 8_000 : -8_000
                samples.append(contentsOf: repeatElement(value, count: Int(next - frame) * format.channels))
                frame = next
            }
            position += count
            return samples
        }

        func close() {}
    }
}

// MARK: - Engine

/// What happened, in order, across engines.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var events: [String] { lock.withLock { stored } }
    func add(_ event: String) { lock.withLock { stored.append(event) } }
    func count(_ prefix: String) -> Int { events.count { $0.hasPrefix(prefix) } }
}

struct SpokenWord: Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// An engine that "hears" the words of a script that fall into its window.
actor ScriptedEngine: TranscriptionEngine {
    enum WindowBehaviour: Sendable { case fail, hang, hangIgnoringCancel, invalidTime, modelGone }

    nonisolated let id: EngineID
    nonisolated let label: String
    nonisolated let hasWordTimings = true
    nonisolated let hearsEvenedSound: Bool

    let log: EventLog
    let gate: HeavyWorkGate
    var words: [SpokenWord]
    var available = EngineAvailability.ready
    var revision: String? = "rev-1"
    var compute = EngineCompute(requested: "cpuAndNeuralEngine", actual: nil)
    var prepareError: EngineFailure?
    var prepareHangs = false
    var availabilityHangs = false
    private(set) var timesAsked = 0
    var unloadHangs = false
    var beforeIdentity: (@Sendable () async -> Void)?
    var beforeLoadKey: (@Sendable () async -> Void)?
    var duringPrepare: (@Sendable () async -> Void)?
    /// Keyed by the number of the `transcribe` call, from 0.
    var behaviours: [Int: WindowBehaviour] = [:]
    var failsAlways = false
    var beforeWindow: (@Sendable (Int) async -> Void)?
    /// How far from its true time a word is heard, in a window with this offset.
    var timing: (@Sendable (SpokenWord, _ offset: Double) -> Double)?
    private(set) var offsets: [Double] = []
    /// Only for a short recording: `sounds` then has all of it.
    var keepsSounds = false
    /// What it was given to hear, by the offset of the window.
    private(set) var sounds: [Double: [Float]] = [:]
    /// What was returned, by the offset of the window.
    private(set) var heard: [Double: [TimedPiece]] = [:]
    private var calls = 0
    private let ready = Broadcaster<Void>()
    private var hung: [UnsafeContinuation<Void, Never>] = []

    init(_ id: EngineID = .parakeetV3, words: [SpokenWord] = [], log: EventLog = EventLog(), gate: HeavyWorkGate, hearsEvenedSound: Bool = false) {
        self.id = id
        self.hearsEvenedSound = hearsEvenedSound
        label = id.rawValue
        self.words = words
        self.log = log
        self.gate = gate
    }

    func configure(_ change: @Sendable (isolated ScriptedEngine) -> Void) { change(self) }

    var hangingCalls: Int { hung.count }

    private func hang() async { await withUnsafeContinuation { hung.append($0) } }

    /// The calls that hung come back after all, and no later one hangs.
    func endHangs() {
        prepareHangs = false
        availabilityHangs = false
        unloadHangs = false
        behaviours = [:]
        for call in hung { call.resume() }
        hung = []
    }

    /// The streams of `readySignals` end, as when the source of the signals goes away.
    func endSignals() { ready.finish() }

    func becomeReady() {
        available = .ready
        ready.send(())
    }

    func descriptor() -> EngineDescriptor {
        EngineDescriptor(id: id, name: label, summary: "", languages: [], requiredModel: nil)
    }

    func availability(language: String?) async -> EngineAvailability {
        timesAsked += 1
        if availabilityHangs { await hang() }
        return available
    }
    func readySignals(language: String?) -> AsyncStream<Void> { ready.stream(initial: available == .ready ? () : nil) }
    func identity(language: String?) async -> EngineModelIdentity {
        await beforeIdentity?()
        return EngineModelIdentity(model: "model-\(id)", revision: revision)
    }
    func loadKey(language: String?) async -> String {
        await beforeLoadKey?()
        return "one"
    }

    func prepare(language: String?) async throws -> EngineCompute {
        log.add("prepare \(id) gate:\(await gate.holder ?? "free")")
        await duringPrepare?()
        if prepareHangs { await hang() }
        if let prepareError {
            if prepareError == .modelNotInstalled { available = .needsSetup }
            throw prepareError
        }
        return compute
    }

    func transcribe(_ window: AudioWindow) async throws -> EngineOutput {
        let call = calls
        calls += 1
        offsets.append(window.offset)
        if keepsSounds { sounds[window.offset] = window.samples }
        log.add("window \(id) gate:\(await gate.holder ?? "free")")
        await beforeWindow?(call)
        switch failsAlways ? .fail : behaviours[call] {
        case .fail: throw EngineFailure.windowFailed("scripted")
        case .hang: try await Task.sleep(for: .seconds(3600))
        case .hangIgnoringCancel: await hang()
        case .invalidTime: return EngineOutput(pieces: [TimedPiece(start: .nan, end: 1, text: "x")])
        case .modelGone:
            available = .needsSetup
            throw EngineFailure.modelNotInstalled
        case nil: break
        }
        var words = words
        if let timing {
            words = words.map {
                let shift = timing($0, window.offset)
                return SpokenWord(start: $0.start + shift, end: $0.end + shift, text: $0.text)
            }
        }
        let pieces = words.filter { $0.start >= window.offset && $0.start < window.offset + window.duration }.map {
            TimedPiece(start: $0.start - window.offset, end: min($0.end - window.offset, window.duration), text: $0.text)
        }
        heard[window.offset] = pieces
        return EngineOutput(pieces: pieces)
    }

    func unload() async {
        log.add("unload \(id) gate:\(await gate.holder ?? "free")")
        if unloadHangs { await hang() }
    }
}

/// The real Parakeet adapter for everything known without the model, and a
/// scripted engine in place of the model files.
struct ParakeetWithScriptedModel: TranscriptionEngine {
    let adapter: ParakeetEngine
    let scripted: ScriptedEngine

    var id: EngineID { adapter.id }
    var label: String { adapter.label }
    var hasWordTimings: Bool { adapter.hasWordTimings }
    var hearsEvenedSound: Bool { adapter.hearsEvenedSound }
    func descriptor() async -> EngineDescriptor { await adapter.descriptor() }
    func availability(language: String?) async -> EngineAvailability { await adapter.availability(language: language) }
    func readySignals(language: String?) async -> AsyncStream<Void> { await adapter.readySignals(language: language) }
    func identity(language: String?) async -> EngineModelIdentity { await adapter.identity(language: language) }
    func loadKey(language: String?) async -> String { await adapter.loadKey(language: language) }
    func prepare(language: String?) async throws -> EngineCompute { try await scripted.prepare(language: language) }
    func transcribe(_ window: AudioWindow) async throws -> EngineOutput { try await scripted.transcribe(window) }
    func unload() async { await scripted.unload() }
}

// MARK: - Time

/// Time for the queue: it either stands still or runs as fast as it can.
final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    var isRunning: Bool {
        get { lock.withLock { running } }
        set { lock.withLock { running = newValue } }
    }
    private var through: Duration?
    /// Sleeps of this length end also while time stands still.
    var letsThrough: Duration? {
        get { lock.withLock { through } }
        set { lock.withLock { through = newValue } }
    }

    private var waiting = 0
    /// How many wait for time to go on.
    var sleepers: Int { lock.withLock { waiting } }

    func sleep(_ duration: Duration) async throws {
        lock.withLock { waiting += 1 }
        defer { lock.withLock { waiting -= 1 } }
        while !isRunning, letsThrough != duration { try await Task.sleep(for: .milliseconds(1)) }
        try Task.checkCancellation()
        await Task.yield()
    }
}

/// Work that is done once, by whoever asks first.
final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () async -> Void)?
    private var taken = false
    var isTaken: Bool { lock.withLock { taken } }
    func set(_ work: @escaping @Sendable () async -> Void) { lock.withLock { self.work = work } }
    func take() -> (@Sendable () async -> Void)? {
        lock.withLock {
            defer { if work != nil { taken = true }; work = nil }
            return work
        }
    }
}

actor OutstandingDouble: OutstandingRequests {
    private var requests: [RecordingID: TranscriptionRequest] = [:]
    private(set) var taken: [TranscriptionRequest] = []

    func set(_ request: TranscriptionRequest?, for id: RecordingID = World.id) { requests[id] = request }
    func request(for recording: Recording) -> TranscriptionRequest? { requests[recording.id] }
    func took(_ request: TranscriptionRequest, for id: RecordingID) {
        taken.append(request)
        if requests[id] == request { requests[id] = nil }
    }
}

// MARK: - A whole set

/// One simulated installation: disk, library and engines. `launch()` makes a new
/// queue on it, as a new start of the app does.
final class World: @unchecked Sendable {
    /// What the app knows and the library does not yet.
    let outstanding = OutstandingDouble()
    let root: URL
    let library: FakeLibrary
    let log = EventLog()
    let time = FakeTime()
    /// Of the newest launch.
    private(set) var gate = HeavyWorkGate()
    private(set) var desk: Desk!
    private(set) var engine: ScriptedEngine
    private(set) var other: ScriptedEngine
    var decoder: FakeDecoder
    var words: [SpokenWord]

    static let id = RecordingID("20260101_120000")
    static let request = TranscriptionRequest(engine: .parakeetV3, language: "en")
    static let environment = RunEnvironment(deviceModel: "iPhone18,2", deviceName: "iPhone", osVersion: "26.1", appVersion: "0.1 (1)")

    var directories: AppDirectories { AppDirectories(root: root, exports: root.appendingPathComponent("Exports")) }

    init(seconds: Double = 80, silences: [ClosedRange<Double>] = [27.5...28.5, 55.5...56.5], words: [SpokenWord]? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = FakeLibrary(folder: root)
        decoder = FakeDecoder(seconds: seconds, silences: silences)
        self.words = words ?? World.everySecond(seconds)
        engine = ScriptedEngine(gate: gate)
        other = ScriptedEngine(.appleSpeech, gate: gate)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// "w0" at 0.2 s, "w1" at 1.2 s and so on.
    static func everySecond(_ seconds: Double) -> [SpokenWord] {
        (0..<Int(seconds)).map { SpokenWord(start: Double($0) + 0.2, end: Double($0) + 0.6, text: "w\($0)") }
    }

    func add(_ id: RecordingID = World.id, _ change: (inout Recording) -> Void = { _ in }) async throws {
        var recording = Recording(id: id, title: "Test", date: Date(timeIntervalSince1970: 1_000), duration: decoder.seconds)
        recording.transcription = .failed(code: "NONE", message: nil)
        change(&recording)
        try await library.add(recording)
    }

    func launch(
        active: Bool = true,
        parakeet: ParakeetEngine? = nil,
        scriptsModel: Bool = true,
        hearsEvenedSound: Bool = false,
        prepare: @Sendable (isolated ScriptedEngine) -> Void = { _ in }
    ) async -> TranscriptionQueue {
        gate = HeavyWorkGate()
        let engine = ScriptedEngine(words: words, log: log, gate: gate, hearsEvenedSound: hearsEvenedSound)
        let other = ScriptedEngine(.appleSpeech, words: words, log: log, gate: gate)
        self.engine = engine
        self.other = other
        await engine.configure(prepare)
        let first: any TranscriptionEngine = if let parakeet, scriptsModel {
            ParakeetWithScriptedModel(adapter: parakeet, scripted: engine)
        } else {
            parakeet ?? engine
        }
        let queue = TranscriptionQueue(
            library: library,
            decoder: decoder,
            gate: gate,
            directories: directories,
            environment: Self.environment,
            registrations: [
                .init(id: .parakeetV3) { first },
                .init(id: .appleSpeech) { other },
            ],
            outstanding: outstanding,
            sleep: { [time] in try await time.sleep($0) },
            now: { Date(timeIntervalSince1970: 1_700_000_000.75) }
        )
        desk = Desk(gate: gate, service: queue, isActive: active) { [time] in try await time.sleep($0) }
        await queue.follow(desk)
        await desk.start()
        return queue
    }

    var jobFolders: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directories.transcriptionJobs, includingPropertiesForKeys: nil)) ?? []
    }

    var windowFiles: Int {
        jobFolders.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.count { $0.hasPrefix("window-") }
    }
}

struct TimedOut: Error { var what: String }

func eventually(_ what: String, isolation: isolated (any Actor)? = #isolation, _ condition: () async throws -> Bool) async throws {
    for _ in 0..<10_000 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    Issue.record("Never happened: \(what)")
    throw TimedOut(what: what)
}

extension TranscriptionQueue {
    func wait(for state: TranscriptionJobState, _ id: RecordingID = World.id) async throws {
        try await eventually("\(id) reaches \(state)") { await jobState(for: id) == state }
    }

    func waitForFailure(_ code: String, _ id: RecordingID = World.id) async throws {
        try await eventually("\(id) fails with \(code)") {
            if case .failed(code, _)? = await jobState(for: id) { true } else { false }
        }
    }

}

extension Transcript {
    var wordTexts: [String] { segments.flatMap { $0.words ?? [] }.map(\.text) }
}

extension JobStore {
    /// The jobs on disk now.
    func loadAll() throws -> [JobRecord] { try read().jobs.map(\.record) }
}
