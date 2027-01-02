import AVCore
@testable import AVLibrary
@testable import AVTranscription
import Foundation
import Testing
@testable import AVWork

/// The real order, the real transcription and the real library together. Only the engine, the
/// sound and the speakers are made up.
@Suite(.timeLimit(.minutes(3))) struct TranscriptionInTheOrderTests {
    actor Engine: TranscriptionEngine {
        nonisolated let id = EngineID.parakeetV3, label = "Parakeet", hasWordTimings = true, hearsEvenedSound = false
        private let meter: ModelMeter
        private(set) var windows: [Double] = []
        private var isLoaded = false
        var isHeld = false, fails = false, hangs = false
        var error: (any Error)?, loadError: (any Error)?
        private(set) var loads = 0
        /// What is said in each window.
        var said = "w"
        var beforeLoad: (@Sendable () async -> Void)?
        var holdsLoad = false
        /// The files are looked at, before anything is loaded.
        var holdsCheck = false
        private(set) var checks = 0
        /// What there is to prepare. Set, it is as if a download had ended.
        var preparation: String? { didSet { ready.yield() } }
        private let signals: AsyncStream<Void>, ready: AsyncStream<Void>.Continuation
        private var hung: CheckedContinuation<Void, Never>?

        var key = "one"
        init(_ meter: ModelMeter) {
            self.meter = meter
            (signals, ready) = AsyncStream.makeStream()
        }
        func set(_ change: @Sendable (isolated Engine) -> Void) { change(self) }
        func descriptor() -> EngineDescriptor { EngineDescriptor(id: id, name: label, summary: "", languages: [], requiredModel: nil) }
        func availability(language: String?) -> EngineAvailability { .ready }
        func readySignals(language: String?) -> AsyncStream<Void> { signals }
        func preparationKey() -> String? { preparation }
        func identity(language: String?) -> EngineModelIdentity { EngineModelIdentity(model: "m", revision: "1") }
        func loadKey(language: String?) async -> String {
            await beforeLoad?()
            return key
        }
        func prepare(language: String?, mayLoad: @escaping @Sendable () async -> Bool) async throws -> EngineCompute {
            checks += 1
            while holdsCheck { try? await Task.sleep(for: .microseconds(300)) }
            guard await mayLoad() else { throw NotNow() }
            return try await prepare(language: language)
        }
        func prepare(language: String?) async throws -> EngineCompute {
            loads += 1
            if let loadError { throw loadError }
            isLoaded = true
            meter.open(.transcription)
            while holdsLoad { try? await Task.sleep(for: .microseconds(300)) }
            return EngineCompute(requested: "cpu", actual: nil)
        }
        func transcribe(_ window: AudioWindow) async throws -> EngineOutput {
            windows.append(window.offset)
            while isHeld { try await Task.sleep(for: .microseconds(300)) }
            if hangs { await withCheckedContinuation { hung = $0 } }
            if fails { throw EngineFailure.windowFailed("no") }
            if let error { throw error }
            return EngineOutput(pieces: [TimedPiece(start: 1, end: 2, text: "\(said)\(Int(window.offset))")])
        }
        func endHang() {
            hangs = false
            hung?.resume()
            hung = nil
        }
        func unload() {
            if isLoaded { meter.close(.transcription) }
            isLoaded = false
        }
    }

    struct Sound: AudioFileDecoding {
        func openReader(for url: URL) throws -> any AudioFileReader { Reader() }
        final class Reader: AudioFileReader {
            let format = PCMFormat(sampleRate: 16_000, channels: 1), frameCount: Int64 = 80 * 16_000
            private var position: Int64 = 0
            func seek(toFrame frame: Int64) { position = frame }
            func read(maxFrames: Int) -> [Int16] {
                let count = min(Int64(maxFrames), frameCount - position)
                position += count
                return (0..<Int(count)).map { $0 / 40 % 2 == 0 ? 8_000 : -8_000 }
            }
            func close() {}
        }
    }

    /// Wanted after each transcript, and never found.
    private struct Speakers: WorkPerformer {
        func readiness(of job: WorkTicket) -> WorkReadiness { .checking }
        func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) -> WorkTurn { WorkTurn(.gaveWay(losesProgress: true)) }
        func interrupt(_ id: WorkJobID, for reason: WorkInterruption) {}
        func discard(_ job: WorkTicket) -> Bool { true }
        func isWantedUnasked(for id: RecordingID) -> Bool { true }
    }

    /// One start of the app on a folder.
    private final class App: @unchecked Sendable {
        let directories: AppDirectories
        let library: FileRecordingLibrary
        let gate: HeavyWorkGate, meter = ModelMeter(), clock = HandClock(), rest = HandClock()
        let engine: Engine
        let queue: WorkQueue
        let transcription: TranscriptionQueue
        private let lock = NSLock()
        private var hot = false, full = false, refuses = false, keeps = false
        private var whenRefused: (@Sendable () -> Void)?
        /// Where the queue hears of the heat.
        let heatNotices = NotificationCenter()
        /// A change is told, as the system tells it.
        var isHot: Bool {
            get { lock.withLock { hot } }
            set {
                lock.withLock { hot = newValue }
                heatNotices.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            }
        }
        var isFull: Bool { get { lock.withLock { full } } set { lock.withLock { full = newValue } } }

        /// The library has no space for a transcript, and enough for everything that is small.
        var refusesTranscripts: Bool { get { lock.withLock { refuses } } set { lock.withLock { refuses = newValue } } }

        /// Runs right before the library says that it has no space.
        var onRefusal: (@Sendable () -> Void)? { get { lock.withLock { whenRefused } } set { lock.withLock { whenRefused = newValue } } }
        /// No order file can be removed.
        var keepsOrderFiles: Bool { get { lock.withLock { keeps } } set { lock.withLock { keeps = newValue } } }

        /// As the app does.
        func setActive(_ isActive: Bool) async {
            await queue.setAppActive(isActive)
            await transcription.setAppActive(isActive)
        }

        init(_ root: URL, isActive: Bool = true, prepared: PreparedModel? = nil, onWrite: (@Sendable () -> Void)? = nil) async throws {
            gate = HeavyWorkGate { [rest] in try await rest.sleep($0) }
            directories = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
            for folder in [directories.captures, directories.recordings] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let box = Box()
            var hooks = LibraryHooks()
            hooks.willWrite = {
                guard $0.contains(".transcript-"), let app = box.app, app.refusesTranscripts else { return }
                app.onRefusal?()
                throw POSIXError(.ENOSPC)
            }
            let library = FileRecordingLibrary(directories: directories, hooks: hooks)
            _ = try await library.start()
            self.library = library
            let engine = Engine(meter)
            self.engine = engine
            transcription = TranscriptionQueue(
                library: library, decoder: Sound(), gate: gate, directories: directories,
                environment: RunEnvironment(deviceModel: "", deviceName: "", osVersion: "", appVersion: ""),
                registrations: [.init(id: .parakeetV3) { engine }], prepared: prepared
            )
            queue = WorkQueue(
                gate: gate,
                store: WorkStore(root: directories.workQueue, writeFile: { data, url in
                    if box.app?.isFull == true { throw POSIXError(.ENOSPC) }
                    onWrite?()
                    try data.write(to: url, options: .atomic)
                    onWrite?()
                }, removeFile: { url in
                    if box.app?.keepsOrderFiles == true { throw POSIXError(.EIO) }
                    unlink(url.path)
                }),
                recording: { id in
                    guard let recording = try? await library.recording(id) else { return .gone }
                    return recording.transcription == .completed ? .withTranscript : .withoutTranscript
                },
                isTooHot: { box.app?.isHot == true }, heatNotices: heatNotices,
                sleep: { [clock] in try await clock.sleep($0) }
            )
            box.app = self
            await queue.connect(transcription, for: .transcription)
            await queue.connect(Speakers(), for: .speakers)
            await transcription.follow(queue)
            await queue.setAppActive(isActive)
            await queue.start()
            await transcription.resumePending()
        }

        private final class Box: @unchecked Sendable { weak var app: App? }

        func record(_ name: String) async throws -> RecordingID {
            let audio = directories.captures.appendingPathComponent("\(name).opus")
            try Data("audio".utf8).write(to: audio)
            return try await library.commit(FinishedCapture(
                sessionID: CaptureSessionID(rawValue: name), audioFile: audio, startedAt: Date(timeIntervalSince1970: 1_000), duration: 80,
                audioOnly: false, endReason: .stopped, gaps: [], markers: [], input: nil,
                transcription: TranscriptionRequest(engine: .parakeetV3, language: "en")
            ))
        }

        func jobs(_ kind: WorkKind) async -> [WorkJob] { await queue.snapshot().jobs.filter { $0.kind == kind } }
        var jobFolders: [String] { (try? FileManager.default.contentsOfDirectory(atPath: directories.transcriptionJobs.path)) ?? [] }
        func isTranscribed(_ id: RecordingID) async throws {
            try await eventually("there is a transcript") { try await library.recording(id)?.transcription == .completed }
            try await eventually("its job is gone") { await jobs(.transcription).isEmpty && jobFolders.isEmpty }
        }
        func isIdle() async throws {
            try await eventually("nothing is loaded") { await gate.holder == nil && meter.isEmpty }
        }
    }

    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pair-\(UUID().uuidString)") }

    enum Reason: CaseIterable { case recording, heat }

    /// The window that runs is saved, the model goes, nothing else is admitted, and then it goes on.
    @Test(arguments: Reason.allCases) func aRecordingAndGreatHeatGoFirst(_ reason: Reason) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.isHeld = true }
        let first = try await app.record("a"), second = try await app.record("b")
        await app.transcription.resumePending()
        try await eventually("a window runs") { await app.engine.windows.count == 1 }
        if reason == .recording { await app.queue.setRecording(true) } else {
            app.isHot = true
            app.clock.pass()
            try await eventually("it was looked at") { await app.jobs(.transcription).contains { $0.state == .waiting(.tooHot) } }
        }
        await app.engine.set { $0.isHeld = false }
        try await app.isIdle()
        #expect(await app.engine.windows.count == 1)
        #expect(await app.jobs(.transcription).allSatisfy { $0.state == .waiting(reason == .recording ? .recording : .tooHot) })
        try await eventually("the rows say so") { await app.transcription.jobStates().values.allSatisfy { $0 == .waiting(.deviceBusy) } }

        if reason == .recording { await app.queue.setRecording(false) } else {
            app.isHot = false
            app.clock.pass()
        }
        for id in [first, second] { try await eventually("done") { try await app.library.recording(id)?.transcription == .completed } }
        #expect(await app.engine.windows.count == 6)
        #expect(app.meter.highest == 1)
    }

    /// The recording begins while the model is about to load.
    @Test func aRecordingDuringThePreparationsLoadsNothing() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.beforeLoad = { await app.queue.setRecording(true) } }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("it waits") { await app.jobs(.transcription).first?.state == .waiting(.recording) }
        try await app.isIdle()
        #expect(app.meter.events.isEmpty)
        await app.engine.set { $0.beforeLoad = nil }
        await app.queue.setRecording(false)
        try await app.isTranscribed(id)
    }

    /// The recorder begins, and the order has not heard of it when the model is about to load.
    @Test func aRecordingThatHasJustBegunLoadsNothing() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.beforeLoad = { app.gate.recording.set(true) } }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("it waits") { await app.jobs(.transcription).first?.state == .waiting(.recording) }
        try await app.isIdle()
        #expect(app.meter.events.isEmpty)
        await app.engine.set { $0.beforeLoad = nil }
        app.gate.recording.set(false)
        try await app.isTranscribed(id)
    }

    /// The model that was kept is not the one it needs now, and memory runs short in between.
    @Test func theDeviceRestsAlsoBetweenTwoModelsOfOneTurn() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.isHeld = true }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("a window runs") { await app.engine.windows.count == 1 }
        await app.queue.setAppActive(false)
        await app.engine.set {
            $0.isHeld = false
            $0.key = "two"
            $0.beforeLoad = { await app.queue.memoryWarning() }
        }
        try await eventually("it waits") { await app.jobs(.transcription).first?.state == .waiting(.leftApp) }
        #expect(!app.meter.isEmpty)
        await app.queue.setAppActive(true)
        try await eventually("the device rests") { app.rest.sleepers == [.seconds(10)] }
        #expect(app.meter.events == ["load transcription", "close transcription"])
        await app.engine.set { $0.beforeLoad = nil }
        app.rest.pass()
        try await app.isTranscribed(id)
        #expect(await app.engine.windows.count == 3)
        #expect(app.meter.highest == 1)
    }

    /// A full disk after the transcript is saved: it is there to read, and its job stays until the
    /// speakers' job is written. It is never transcribed again.
    @Test(arguments: [false, true]) func theSpeakersAreNotLostOnAFullDisk(restarts: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try await App(root)
        await app.engine.set { $0.isHeld = true }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("a window runs") { await app.engine.windows.count == 1 }
        app.isFull = true
        await app.engine.set { $0.isHeld = false }
        try await eventually("there is a transcript") { try await app.library.recording(id)?.transcription == .completed }
        try await app.isIdle()
        #expect(app.jobFolders.count == 1)
        #expect(await app.jobs(.speakers).isEmpty)
        #expect(await app.transcription.jobState(for: id) == .completed)
        if restarts { app = try await App(root) } else {
            app.isFull = false
            await app.transcription.resumePending()
        }
        try await app.isTranscribed(id)
        #expect(await app.jobs(.speakers).map(\.recordingID) == [id])
        #expect(await app.engine.windows.count == (restarts ? 0 : 3))
    }

    /// The person comes back with some space made, and nothing else is there to do.
    @Test func theSpeakersAreAskedForAgainWhenTheAppIsOpened() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.isHeld = true }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("a window runs") { await app.engine.windows.count == 1 }
        app.isFull = true
        await app.engine.set { $0.isHeld = false }
        try await eventually("there is a transcript") { try await app.library.recording(id)?.transcription == .completed }
        try await app.isIdle()
        for isFull in [true, false] {
            app.isFull = isFull
            await app.setActive(false)
            await app.setActive(true)
            if isFull { #expect(app.jobFolders.count == 1) }
        }
        try await app.isTranscribed(id)
        #expect(await app.jobs(.speakers).map(\.recordingID) == [id])
        #expect(await app.engine.windows.count == 3)
    }

    /// Whoever asks, nothing is recovered, made or removed until the order could be read as well.
    /// Then it all goes on by itself.
    @Test func anOrderThatCannotBeReadStopsTheRecovery() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try await App(root, isActive: false)
        let waiting = try await before.record("a"), finished = try await before.record("b"), deleted = try await before.record("c")
        await before.transcription.resumePending()
        let store = JobStore(root: before.directories.transcriptionJobs)
        let job = try #require(try store.read().jobs.first { $0.record.recordingID == finished }).record
        try store.saveResult(Self.transcript, for: job.id)
        try await before.library.delete(deleted)
        // One without a job, and a folder that makes no sense.
        let new = try await before.record("d")
        try FileManager.default.createDirectory(at: store.root.appendingPathComponent(UUID().uuidString), withIntermediateDirectories: true)
        func contents() throws -> [String: Data?] {
            var all: [String: Data?] = [:]
            for folder in [before.directories.transcriptionJobs, before.directories.workQueue] {
                for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)! { all[url.path] = try? Data(contentsOf: url) }
            }
            return all
        }
        let refused = before.directories.workQueue.appendingPathComponent("\(job.id.uuidString).json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: refused)
        let was = try contents()

        let app = try await App(root)
        // As at a change of the languages, and by hand.
        await app.transcription.resumePending()
        await app.transcription.cancel(waiting)
        await app.transcription.dropJobIfDeleted(deleted)
        let request = TranscriptionRequest(engine: .parakeetV3, language: "de")
        await #expect(throws: TranscriptionError.self) { try await app.transcription.enqueue(new, request: request) }
        await #expect(throws: TranscriptionError.self) { try await app.transcription.enqueuePending(new, request: nil, origin: .person) }
        await #expect(throws: TranscriptionError.self) { try await app.transcription.change(waiting, to: request) }
        await app.setActive(false)
        await app.setActive(true)
        #expect(await app.queue.snapshot().isUnreadable)
        #expect(try contents() == was)
        for id in [waiting, finished, new] { #expect(try await app.library.recording(id)?.transcription == .pending) }
        #expect(app.meter.events.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: refused)
        await app.setActive(false)
        await app.setActive(true)
        for id in [waiting, finished, new] { try await eventually("\(id) is done") { try await app.library.recording(id)?.transcription == .completed } }
        try await eventually("no job is left") { await app.jobs(.transcription).isEmpty && app.jobFolders.isEmpty }
        // The finished one was only saved, and its speakers were not forgotten.
        #expect(await app.engine.windows.count == 6)
        #expect(await Set(app.jobs(.speakers).map(\.recordingID)) == [waiting, finished, new])
    }

    /// Also when something else reads the order first.
    @Test func theRecoveryGoesOnWhoeverReadsTheOrder() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try await App(root, isActive: false)
        let id = try await before.record("a")
        await before.transcription.resumePending()
        let new = try await before.record("b")
        let path = before.directories.workQueue.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let app = try await App(root)
        #expect(app.jobFolders.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        await app.queue.add(.summary, for: id, WorkRequest(), origin: .person)
        for id in [id, new] { try await eventually("\(id) is done") { try await app.library.recording(id)?.transcription == .completed } }
    }

    static let transcript = Transcript(
        segments: [TranscriptSegment(start: 1, end: 2, text: "Finished.")], language: "en", duration: 80,
        engineRun: EngineRun(
            engine: .parakeetV3, engineLabel: "Parakeet", model: "m", modelRevision: "1", requestedCompute: nil, actualCompute: nil,
            deviceModel: "", osVersion: "", appVersion: "", completedAt: Date(timeIntervalSince1970: 1_000)
        )
    )

    // MARK: Failures

    /// The failure is in the job file, and the app ended before the order and the library heard of it.
    @Test(arguments: [TranscriptionFailureCode.engineFailed, TranscriptionFailureCode.cancelled], [true, false])
    func aKillAfterAFailure(_ code: String, isOfBuildSeven: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try await App(root, isActive: false)
        let id = try await before.record("a")
        await before.transcription.resumePending()
        let store = JobStore(root: before.directories.transcriptionJobs)
        var record = try #require(try store.read().jobs.first).record
        record.outcome = .failed(code: code, message: "It went wrong.")
        try store.save(record)
        // That one had no order.
        if isOfBuildSeven { try FileManager.default.removeItem(at: before.directories.workQueue) }

        for _ in 0..<2 {
            let app = try await App(root)
            #expect(try await app.library.recording(id)?.transcription == .failed(code: code, message: "It went wrong."))
            #expect(app.jobFolders.isEmpty && app.meter.events.isEmpty)
            let shown = await app.jobs(.transcription)
            guard code != TranscriptionFailureCode.cancelled, !isOfBuildSeven else {
                #expect(shown.isEmpty)
                continue
            }
            #expect(shown.map(\.state) == [.failed(WorkFailure(code: code, message: "It went wrong.", remedy: .retry))])
        }
        guard code != TranscriptionFailureCode.cancelled, !isOfBuildSeven else { return }
        let app = try await App(root)
        try await app.queue.retry(try #require(await app.jobs(.transcription).first?.id))
        try await app.isTranscribed(id)
    }

    /// It is in the order before the job file goes, whenever the app ends.
    @Test func aKillWhileAFailureIsToldLater() async throws {
        let root = folder(), copies = folder()
        defer { for folder in [root, copies] { try? FileManager.default.removeItem(at: folder) } }
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let before = try await App(root, isActive: false)
        let id = try await before.record("a")
        await before.transcription.resumePending()
        let store = JobStore(root: before.directories.transcriptionJobs)
        var record = try #require(try store.read().jobs.first).record
        record.outcome = .failed(code: TranscriptionFailureCode.engineFailed, message: nil)
        try store.save(record)
        let count = Counter()
        let copy: @Sendable () -> Void = { try? FileManager.default.copyItem(at: root, to: copies.appendingPathComponent("\(count.next())")) }
        _ = try await App(root, onWrite: copy)
        let moments = try FileManager.default.contentsOfDirectory(atPath: copies.path)
        #expect(moments.count >= 2)
        for moment in moments {
            let next = try await App(copies.appendingPathComponent(moment))
            #expect(await next.jobs(.transcription).map(\.recordingID) == [id], "\(moment)")
        }
    }

    enum After: CaseIterable { case retry, restart, asked, anotherLanguage, dismissed, dismissedAfterARestart, cancelled, deleted, deletedAfterARestart }

    /// The transcript is finished and there is no space for it. The failure itself is small enough.
    @Test(arguments: After.allCases) func aFullDiskKeepsAFinishedTranscript(_ after: After) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try await App(root)
        app.refusesTranscripts = true
        let id = try await app.record("a")
        await app.transcription.resumePending()
        func failure() async -> WorkJobID? {
            let job = await app.jobs(.transcription).first
            return if case .failed(let why)? = job?.state, why.code == TranscriptionFailureCode.saveFailed { job?.id } else { nil }
        }
        try await eventually("it fails") { await failure() != nil }
        try await eventually("the library knows") { try await app.library.recording(id)?.transcription.failureCode == TranscriptionFailureCode.saveFailed }
        #expect(app.jobFolders.count == 1)
        #expect(await app.engine.windows.count == 3)

        var windows = 0
        switch after {
        case .retry, .asked, .anotherLanguage:
            // Not yet: it fails again and keeps it again.
            for _ in 0..<2 {
                let old = try #require(await failure())
                try await app.queue.retry(old)
                try await eventually("it fails again") { let new = await failure(); return new != nil && new != old }
            }
            #expect(app.jobFolders.count == 1)
            app.refusesTranscripts = false
            if after == .retry { try await app.queue.retry(try #require(await failure())) } else {
                try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: after == .asked ? "en" : "de"))
            }
            windows = after == .anotherLanguage ? 6 : 3
        case .restart:
            for _ in 0..<2 {
                app = try await App(root)
                #expect(await failure() != nil && app.jobFolders.count == 1)
                #expect(app.meter.events.isEmpty)
            }
            try await app.queue.retry(try #require(await failure()))
        case .dismissed, .dismissedAfterARestart, .cancelled:
            if after == .dismissedAfterARestart { app = try await App(root) }
            let job = try #require(await failure())
            if after == .cancelled { try await app.queue.cancel(job) } else { try await app.queue.dismiss(job) }
            #expect(app.jobFolders.isEmpty)
        case .deleted, .deletedAfterARestart:
            try await app.library.delete(id)
            if after == .deletedAfterARestart { app = try await App(root) } else {
                await app.transcription.dropJobIfDeleted(id)
                await app.queue.recordingWasDeleted(id)
            }
            #expect(app.jobFolders.isEmpty)
        }
        switch after {
        case .retry, .asked, .anotherLanguage, .restart:
            try await app.isTranscribed(id)
            #expect(await app.engine.windows.count == windows)
            #expect(try await app.library.transcriptVersions(for: id).isEmpty)
        default:
            let next = try await App(root)
            #expect(await next.jobs(.transcription).isEmpty && next.jobFolders.isEmpty)
            #expect(next.meter.events.isEmpty)
        }
    }

    /// A recording whose finished transcript the library did not take.
    private func unsaved(_ app: App) async throws -> (recording: RecordingID, job: WorkJobID) {
        app.refusesTranscripts = true
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("it failed, and the library knows") {
            guard case .failed? = await app.jobs(.transcription).first?.state else { return false }
            return try await app.library.recording(id)?.transcription.failureCode == TranscriptionFailureCode.saveFailed
        }
        return (id, try #require(await app.jobs(.transcription).first?.id))
    }

    /// The finished transcript cannot be read at the moment in which its job fails. It is there all the same.
    @Test func aFinishedTranscriptThatCannotBeReadIsNotTakenForNone() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        let jobs = app.directories.transcriptionJobs
        @Sendable func setReadable(_ isReadable: Bool) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: jobs.path)) ?? [] {
                let file = jobs.appendingPathComponent(name).appendingPathComponent("result.json").path
                try? FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0], ofItemAtPath: file)
            }
        }
        app.onRefusal = { setReadable(false) }
        let (id, job) = try await unsaved(app)
        #expect(app.jobFolders.count == 1)
        setReadable(true)
        (app.onRefusal, app.refusesTranscripts) = (nil, false)
        try await app.queue.retry(job)
        try await app.isTranscribed(id)
        #expect(await app.engine.windows.count == 3)
    }

    /// The row stays because its file could not go. Then its transcript stays too.
    @Test func aDismissalThatFailsLosesNothing() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        let (id, job) = try await unsaved(app)
        app.keepsOrderFiles = true
        await #expect(throws: WorkQueueError.notSaved) { try await app.queue.dismiss(job) }
        #expect(app.jobFolders.count == 1)
        (app.keepsOrderFiles, app.refusesTranscripts) = (false, false)
        try await app.queue.retry(job)
        try await app.isTranscribed(id)
        #expect(await app.engine.windows.count == 3)
    }

    /// The app ended between the two halves of a dismissal, or the row could never be written. The
    /// transcript is not left where nobody sees it.
    @Test func aFinishedTranscriptWithoutARowGetsOneAtTheStart() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await App(root)
        let (_, job) = try await unsaved(first)
        try FileManager.default.removeItem(at: first.directories.workQueue.appendingPathComponent("\(job.rawValue.uuidString).json"))
        for _ in 0..<2 {
            let app = try await App(root)
            #expect(await app.jobs(.transcription).map(\.id) == [job])
        }
        let app = try await App(root)
        try await app.queue.dismiss(job)
        #expect(app.jobFolders.isEmpty)
        #expect(await (try App(root)).jobs(.transcription).isEmpty)
    }

    @Test func aFailureStaysOnTheListOverARestartAndCanBeTriedAgain() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.fails = true }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("it fails") { if case .failed? = await app.jobs(.transcription).first?.state { true } else { false } }
        try await eventually("the library knows") { if case .failed? = try await app.library.recording(id)?.transcription { true } else { false } }

        let next = try await App(root)
        let row = try #require(await next.jobs(.transcription).first)
        guard case .failed(let failure) = row.state else {
            Issue.record("It is not listed")
            return
        }
        #expect(failure.code == TranscriptionFailureCode.engineFailed && failure.remedy == .retry)
        try await next.queue.retry(row.id)
        try await next.isTranscribed(id)
    }

    @Test func aCancelAndADeletionThroughTheOrder() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.isHeld = true }
        let first = try await app.record("a"), second = try await app.record("b")
        await app.transcription.resumePending()
        try await eventually("a window runs") { await app.engine.windows.count == 1 }
        let running = try #require(await app.jobs(.transcription).first)
        try await app.queue.cancel(running.id)
        #expect(try await app.library.recording(running.recordingID)?.transcription.failureCode == TranscriptionFailureCode.cancelled)
        let other = running.recordingID == first ? second : first
        try await app.library.delete(other)
        await app.queue.recordingWasDeleted(other)
        await app.transcription.dropJobIfDeleted(other)
        await app.engine.set { $0.isHeld = false }
        try await app.isIdle()
        #expect(await app.queue.snapshot().jobs.isEmpty)
        #expect(app.jobFolders.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.directories.workQueue.path).filter { $0.hasSuffix(".json") }.isEmpty)
    }

    /// The model of a call that does not come back is still in memory.
    @Test func aCallThatHangsKeepsTheGate() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.hangs = true }
        _ = try await app.record("a")
        let other = try await app.record("b")
        await app.transcription.resumePending()
        try await eventually("a call hangs") { await app.engine.windows.count == 1 }
        let running = try #require(await app.jobs(.transcription).first)
        try await app.queue.cancel(running.id)
        // It gets a minute to come back.
        try await eventually("it is given up") {
            app.clock.pass()
            return await app.queue.snapshot().jobs.allSatisfy { if case .waiting = $0.state { true } else { false } }
        }
        for _ in 0..<200 { await Task.yield() }
        #expect(await app.gate.holder != nil)
        #expect(await app.engine.windows.count == 1)
        await app.engine.endHang()
        let left = running.recordingID == other ? nil : other
        if let left { try await eventually("the other runs") { try await app.library.recording(left)?.transcription == .completed } }
        #expect(app.meter.highest == 1)
    }

    /// The app ends before or after any write of the order. Every time there
    /// is one transcript in the end, and one job for the speakers.
    @Test func aKillAtAnyMoment() async throws {
        let root = folder(), copies = folder()
        defer { for folder in [root, copies] { try? FileManager.default.removeItem(at: folder) } }
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let count = Counter()
        let copy: @Sendable () -> Void = {
            // A file can go while it is copied, as it could at a kill.
            try? FileManager.default.copyItem(at: root, to: copies.appendingPathComponent("\(count.next())"))
        }
        let app = try await App(root, onWrite: copy)
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await app.isTranscribed(id)

        let moments = try FileManager.default.contentsOfDirectory(atPath: copies.path)
        #expect(moments.count >= 4)
        for moment in moments {
            let next = try await App(copies.appendingPathComponent(moment))
            try await next.isTranscribed(id)
            #expect(await next.jobs(.speakers).count == 1, "\(moment)")
            #expect(try await next.library.transcriptVersions(for: id).isEmpty, "\(moment)")
        }
    }

    // MARK: - The model with no job

    private final class Note: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        var prepared: PreparedModel {
            PreparedModel(read: { self.lock.withLock { self.text } }, write: { note in self.lock.withLock { self.text = note } }, isCool: { true })
        }
    }

    /// After the download, once, and it leaves memory at once.
    @Test func aModelIsPreparedOnce() async throws {
        let root = folder(), note = Note()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: note.prepared)
        #expect(await app.engine.loads == 0)
        await app.engine.set { $0.preparation = "first" }
        try await eventually("it is prepared") { await app.engine.loads == 1 }
        try await app.isIdle()
        await app.setActive(false)
        await app.setActive(true)
        let next = try await App(root, prepared: note.prepared)
        await next.engine.set { $0.preparation = "first" }
        let id = try await next.record("a")
        await next.transcription.resumePending()
        try await next.isTranscribed(id)
        #expect(await app.engine.loads == 1)
        #expect(await next.engine.loads == 1)

        // Downloaded again.
        await next.engine.set { $0.preparation = "second" }
        try await eventually("the new one is prepared") { await next.engine.loads == 2 }
        try await next.isIdle()
    }

    /// The first recording is stopped while the model loads: it takes over that load.
    @Test func aJobGoesOnWithTheModelThatLoads() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        await app.engine.set { ($0.holdsLoad, $0.preparation) = (true, "p") }
        try await eventually("it loads") { await app.engine.loads == 1 }
        #expect(await app.queue.snapshot().isPreparingModel)
        #expect(await app.queue.snapshot().jobs.isEmpty)
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await eventually("its row says so") { await app.jobs(.transcription).first?.state == .preparing }
        try await eventually("the recording says so") { await app.transcription.jobState(for: id) == .preparing }
        await app.engine.set { $0.holdsLoad = false }
        try await app.isTranscribed(id)
        #expect(await app.engine.loads == 1)
        #expect(await !app.queue.snapshot().isPreparingModel)
    }

    /// A load cannot be stopped, but the model goes as soon as it is there.
    @Test func aRecordingSendsAwayTheModelThatWasPrepared() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        await app.engine.set { ($0.holdsLoad, $0.preparation) = (true, "p") }
        try await eventually("it loads") { await app.engine.loads == 1 }
        app.gate.recording.set(true)
        await app.queue.setRecording(true)
        await app.engine.set { $0.holdsLoad = false }
        try await app.isIdle()
        #expect(await app.engine.loads == 1)
    }

    /// The pause that keeps a model for a quick return is for the next job, and there is none.
    @Test func aPreparedModelIsNotKeptWhenTheAppIsLeft() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        await app.engine.set { ($0.holdsLoad, $0.preparation) = (true, "p") }
        try await eventually("it loads") { await app.engine.loads == 1 }
        await app.setActive(false)
        await app.engine.set { $0.holdsLoad = false }
        try await app.isIdle()
        #expect(app.clock.sleepers.isEmpty && app.meter.isEmpty)
    }

    /// The check of the files takes a while, and what begins meanwhile comes first.
    @Test(arguments: [true, false], [true, false]) func nothingLoadsWhenItsTimeWasOverDuringTheCheck(isJob: Bool, isLeft: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        await app.engine.set { $0.holdsCheck = true }
        var id: RecordingID?
        if isJob {
            id = try await app.record("a")
            await app.transcription.resumePending()
        } else {
            await app.engine.set { $0.preparation = "p" }
        }
        try await eventually("the files are looked at") { await app.engine.checks == 1 }
        if isLeft { await app.setActive(false) } else {
            app.gate.recording.set(true)
            await app.queue.setRecording(true)
        }
        await app.engine.set { $0.holdsCheck = false }
        try await eventually("it gives way") { await app.gate.holder == nil }
        #expect(await app.engine.loads == 0)

        if isLeft { await app.setActive(true) } else {
            app.gate.recording.set(false)
            await app.queue.setRecording(false)
        }
        try await eventually("it loads after it") { await app.engine.loads == 1 }
        if let id { try await app.isTranscribed(id) } else { try await app.isIdle() }
    }

    enum Hold: CaseIterable { case recording, justRecording, left, lowPower, heat }

    @Test(arguments: Hold.allCases) func nothingIsPreparedWhile(_ hold: Hold) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        func put(_ isOn: Bool) async {
            switch hold {
            case .recording: await app.queue.setRecording(isOn)
            case .justRecording: app.gate.recording.set(isOn)
            case .left: await app.setActive(!isOn)
            case .lowPower: await app.queue.setLowPower(isOn)
            case .heat: app.isHot = isOn
            }
        }
        await put(true)
        await app.engine.set { $0.preparation = "p" }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await app.engine.loads == 0)
        #expect(await app.gate.holder == nil)
        await put(false)
        try await eventually("it is prepared") { await app.engine.loads == 1 }
        try await app.isIdle()
    }

    /// Nobody asked for it, so nobody hears of it, and it is not tried at every opening.
    @Test func aModelThatDoesNotLoadIsLeftToTheFirstJob() async throws {
        let root = folder(), note = Note()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: note.prepared)
        await app.engine.set { ($0.loadError, $0.preparation) = (EngineFailure.loadFailed("no"), "p") }
        try await eventually("it was tried") { await app.engine.loads == 1 }
        try await app.isIdle()
        await app.setActive(false)
        await app.setActive(true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await app.engine.loads == 1)
        #expect(await app.queue.snapshot().jobs.isEmpty)
        await app.engine.set { $0.loadError = nil }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        try await app.isTranscribed(id)
        #expect(await app.engine.loads == 2)
    }

    /// The gate rests as after every model that a warning sent away.
    @Test func aMemoryWarningSendsAwayTheModelThatWasPrepared() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, prepared: Note().prepared)
        await app.engine.set { ($0.holdsLoad, $0.preparation) = (true, "p") }
        try await eventually("it loads") { await app.engine.loads == 1 }
        await app.queue.memoryWarning()
        let id = try await app.record("a")
        await app.transcription.resumePending()
        await app.engine.set { $0.holdsLoad = false }
        try await eventually("the gate rests") { !app.rest.sleepers.isEmpty }
        #expect(app.meter.isEmpty)
        app.rest.pass()
        try await app.isTranscribed(id)
        #expect(app.meter.highest == 1)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }
}

private extension TranscriptionStatus {
    var failureCode: String? { if case .failed(let code, _) = self { code } else { nil } }
}
