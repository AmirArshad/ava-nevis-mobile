import AVCore
import AVLibrary
import Foundation
import Synchronization
import Testing
@testable import AVTranscription
@testable import TinyASRKit

/// The engine with a scripted model. `RealTinyASRTrial` has the real one.
@Suite(.timeLimit(.minutes(1))) struct TinyASREngineTests {
    /// Several models, each with its own state, as the real store has them.
    private actor Setup: ModelSetupService {
        private var states: [ModelID: ModelSetupState] = [:]
        private var broadcasters: [ModelID: Broadcaster<ModelSetupState>] = [:]
        private(set) var calls: [String] = []
        let folder: URL

        init(_ folder: URL) { self.folder = folder }

        private func broadcaster(_ model: ModelID) -> Broadcaster<ModelSetupState> {
            if let found = broadcasters[model] { return found }
            let made = Broadcaster<ModelSetupState>()
            broadcasters[model] = made
            return made
        }
        func set(_ state: ModelSetupState, _ model: ModelID) {
            states[model] = state
            broadcaster(model).send(state)
        }
        func models() -> [ModelDescriptor] {
            ["tinyasr-fa", "tinyasr-uz"].map {
                ModelDescriptor(
                    id: ModelID(rawValue: $0), name: "", purpose: "", kind: .pinnedDownload, downloadSize: 1,
                    source: nil, revision: "rev of \($0)", variant: nil, license: nil, attribution: nil
                )
            }
        }
        func state(of model: ModelID) -> ModelSetupState { states[model] ?? .notInstalled }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { broadcaster(model).stream(initial: state(of: model)) }
        func install(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never install") }
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never remove") }
        func installedLocation(of model: ModelID) -> URL? { states[model] == .ready ? folder : nil }
        func reserve(_ model: ModelID) -> ModelReservation? {
            calls.append("reserve \(model)")
            return states[model] == .ready ? ModelReservation(model: model, folder: folder) : nil
        }
        func finishedLoading(_ reservation: ModelReservation) { calls.append("loaded \(reservation.model)") }
        func release(_ reservation: ModelReservation) { calls.append("release \(reservation.model)") }
    }

    private final class Model: LoadedTinyASR {
        let languages: [String]
        let answer: [TinyASRWord]
        let asked = Mutex<[String]>([])
        /// The sound of every call.
        let heard = Mutex<[[Float]]>([])

        init(_ languages: [String], _ answer: [TinyASRWord] = []) { (self.languages, self.answer) = (languages, answer) }
        func words(in samples: [Float], language: String) async throws -> [TinyASRWord] {
            asked.withLock { $0.append(language) }
            heard.withLock { $0.append(samples) }
            return answer
        }
    }

    private static let persian = ModelID(rawValue: "tinyasr-fa"), uzbek = ModelID(rawValue: "tinyasr-uz")
    private static let offered = [
        TinyASRLanguage("fa", model: "fa"), TinyASRLanguage("uz-Latn", model: "uz"), TinyASRLanguage("uz-Cyrl", model: "uz"),
    ]

    private static func files() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tinyasr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["fa.tzf", "uz.tzf", "silero_vad.onnx"] { try Data("no model".utf8).write(to: folder.appendingPathComponent(name)) }
        return folder
    }

    // MARK: What it says about a language

    @Test func everyAnswerIsAboutTheLanguageAskedFor() async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        let engine = TinyASREngine(setup: setup, offered: Self.offered)
        await setup.set(.ready, Self.persian)
        #expect(await engine.availability(language: "fa-IR") == .ready)
        #expect(await engine.availability(language: "uz") == .needsSetup)
        #expect(await engine.requiredModel(language: "fa_IR") == Self.persian)
        #expect(await engine.requiredModel(language: "uz-Cyrl-UZ") == Self.uzbek)
        #expect(await engine.identity(language: "fa-IR") == EngineModelIdentity(model: "tinyasr-fa", revision: "rev of tinyasr-fa", variant: "fa, beam 1"))
        #expect(await engine.identity(language: "uz-Cyrl") == EngineModelIdentity(model: "tinyasr-uz", revision: "rev of tinyasr-uz", variant: "uz-Cyrl, beam 1"))
        #expect(await engine.loadKey(language: "fa") == engine.loadKey(language: "fa-IR"))
        #expect(await engine.loadKey(language: "uz-Latn") != engine.loadKey(language: "uz-Cyrl"))
        #expect(await engine.descriptor().languages == ["fa", "uz-Latn", "uz-Cyrl"])

        // The Persian model being there is no news for somebody who waits for Uzbek.
        var signals = await engine.readySignals(language: "uz").makeAsyncIterator()
        await setup.set(.ready, Self.uzbek)
        #expect(await signals.next() != nil)
        #expect(await engine.availability(language: "uz") == .ready)
    }

    @Test(arguments: [nil, "", "auto", "en", "fa-Latn"] as [String?])
    func withoutItsLanguageThereIsNoAnswerAndNothingLoads(language: String?) async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        await setup.set(.ready, Self.persian)
        let engine = TinyASREngine(setup: setup, offered: Self.offered) { _, _ in
            Issue.record("Nothing may be loaded")
            return Model([])
        }
        #expect(await engine.availability(language: language) == .unsupportedLanguage)
        #expect(await engine.requiredModel(language: language) == nil)
        await #expect(throws: EngineFailure.self) { _ = try await engine.prepare(language: language) }
        for await _ in await engine.readySignals(language: language) { Issue.record("There is nothing to wait for") }
        #expect(await setup.calls.isEmpty)
    }

    // MARK: Loading

    @Test func theModelOfTheLanguageIsLoadedAndItsFilesAreHeld() async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        await setup.set(.ready, Self.uzbek)
        let model = Model(["en", "uz-Latn", "uz-Cyrl"], [TinyASRWord(text: "салом", start: 0.1, end: 0.4)])
        let engine = TinyASREngine(setup: setup, offered: Self.offered) { file, voices in
            #expect(file.lastPathComponent == "uz.tzf" && voices.lastPathComponent == "silero_vad.onnx")
            return model
        }
        #expect(try await engine.prepare(language: "uz-Cyrl") == EngineCompute(requested: "cpuOnly", actual: "cpuOnly"))
        #expect(try await engine.transcribe(AudioWindow(offset: 30, samples: [0])).pieces == [TimedPiece(start: 0.1, end: 0.4, text: "салом")])
        #expect(model.asked.withLock { $0 } == ["uz-Cyrl"])
        #expect(await setup.calls == ["reserve tinyasr-uz", "loaded tinyasr-uz"])
        await engine.unload()
        await engine.unload()
        #expect(await setup.calls.last == "release tinyasr-uz")
        #expect(await setup.calls.count == 3)
        await #expect(throws: EngineFailure.self) { _ = try await engine.transcribe(AudioWindow(offset: 0, samples: [0])) }
    }

    /// The store has checked only the files it pinned. Others in the folder are never opened.
    @Test func onlyThePinnedFilesAreOpened() async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        await setup.set(.ready, Self.persian)
        for index in 0..<20 { for end in ["tzf", "onnx"] { try Data("other".utf8).write(to: folder.appendingPathComponent("\(index).\(end)")) } }
        let engine = TinyASREngine(setup: setup) { file, voices in
            #expect(file.lastPathComponent == "fa.tzf" && voices.lastPathComponent == "silero_vad.onnx")
            return Model(["fa"])
        }
        _ = try await engine.prepare(language: "fa")
        await engine.unload()
        try FileManager.default.removeItem(at: folder.appendingPathComponent("silero_vad.onnx"))
        await #expect(throws: EngineFailure.loadFailed("Missing model file: silero_vad.onnx")) { _ = try await engine.prepare(language: "fa") }
    }

    @Test func aLoadThatFailsHoldsNothing() async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        await #expect(throws: EngineFailure.modelNotInstalled) { _ = try await TinyASREngine(setup: setup).prepare(language: "fa") }
        await setup.set(.ready, Self.persian)
        // The library itself refuses a file that is no model.
        await #expect(throws: EngineFailure.self) { _ = try await TinyASREngine(setup: setup).prepare(language: "fa") }
        let other = TinyASREngine(setup: setup) { _, _ in Model(["en"]) }
        await #expect(throws: EngineFailure.loadFailed("The model does not have the language fa")) { _ = try await other.prepare(language: "fa") }
        #expect(await setup.calls.map { $0.prefix(7) } == ["reserve", "reserve", "release", "reserve", "release"])
    }

    // MARK: Words

    @Test func wordsKeepTheirHalfSpacesAndPunctuation() {
        let pieces = TinyASREngine.pieces(from: [
            TinyASRWord(text: "می\u{200C}خواهم", start: 0, end: 0.4), TinyASRWord(text: "کتاب\u{200C}ها،", start: 0.5, end: 0.8),
            TinyASRWord(text: "\n", start: 0.8, end: 0.8), TinyASRWord(text: "چی", start: 0.9, end: 1), TinyASRWord(text: "؟", start: 1, end: 1, isJoined: true),
            TinyASRWord(text: "ادامه...", start: 1.2, end: 1.5),
        ], endsRecording: false)
        #expect(pieces.map(\.text) == ["می\u{200C}خواهم", "کتاب\u{200C}ها،", "چی", "؟", "ادامه"])
        #expect(pieces.map(\.spaceBefore) == [true, true, true, false, true])
        // A line break after the mark does not hide it.
        let broken = [TinyASRWord(text: "ادامه...", start: 0, end: 1), TinyASRWord(text: "\n", start: 1, end: 1)]
        #expect(TinyASREngine.pieces(from: broken, endsRecording: false).map(\.text) == ["ادامه"])
        #expect(TinyASREngine.pieces(from: broken, endsRecording: true).map(\.text) == ["ادامه..."])
        // In the middle it is what the library heard; alone at the edge of a window it is nothing.
        let other = [TinyASRWord(text: "خب...", start: 0, end: 1), TinyASRWord(text: "...", start: 1, end: 2)]
        #expect(TinyASREngine.pieces(from: other, endsRecording: false).map(\.text) == ["خب..."])
        #expect(TinyASREngine.pieces(from: other, endsRecording: true).map(\.text) == ["خب...", "..."])
    }

    @Test func aPersianQuestionEndsItsLine() {
        let lines = PieceAssembly.segments(from: [
            TimedPiece(start: 0, end: 0.3, text: "می\u{200C}آیی؟"), TimedPiece(start: 0.4, end: 0.7, text: "بله،"), TimedPiece(start: 0.8, end: 1, text: "حتماً."),
        ], withWords: true)
        #expect(lines.map(\.text) == ["می\u{200C}آیی؟", "بله، حتماً."])
    }

    /// Through the app's own queue and library, to what is searched and exported.
    @Test func aPersianTranscriptIsStoredFoundAndExportedAsItWasHeard() async throws {
        let folder = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = Setup(folder)
        let directories = AppDirectories(root: folder.appendingPathComponent("app"), exports: folder.appendingPathComponent("exports"))
        try FileManager.default.createDirectory(at: directories.root, withIntermediateDirectories: true)
        let library = FileRecordingLibrary(directories: directories)
        let audio = directories.root.appendingPathComponent("import.wav")
        try Data("audio".utf8).write(to: audio)
        let id = try await library.commit(FinishedImport(
            id: ImportID(rawValue: "persian"), audioFile: audio, importedAt: Date(), duration: 10, kind: .audio, title: "Persian", audioOnly: false,
            transcription: nil
        )).id
        let model = Model(["fa"], [
            TinyASRWord(text: "می\u{200C}آیی؟", start: 1, end: 1.4), TinyASRWord(text: "کتاب\u{200C}ها", start: 2, end: 2.4), TinyASRWord(text: "اینجاست...", start: 2.5, end: 3),
        ])
        let gate = HeavyWorkGate()
        let queue = TranscriptionQueue(
            library: library, decoder: FakeDecoder(seconds: 10), gate: gate, directories: directories, environment: World.environment,
            registrations: [.init(id: .tinyASR) { TinyASREngine(setup: setup) { _, _ in model } }]
        )
        let desk = await Desk.started(gate, queue)
        defer { withExtendedLifetime(desk) {} }
        await #expect(throws: TranscriptionError.engineUnavailable(.tinyASR, .unsupportedLanguage)) {
            try await queue.enqueue(id, request: TranscriptionRequest(engine: .tinyASR))
        }
        try await queue.enqueue(id, request: TranscriptionRequest(engine: .tinyASR, language: "fa-IR"))
        try await queue.wait(for: .waiting(.needsModelSetup), id)
        #expect(await queue.requiredModel(of: .tinyASR, language: "fa-IR") == Self.persian)
        await setup.set(.ready, Self.persian)
        try await queue.wait(for: .completed, id)

        let transcript = try #require(await library.transcript(for: id))
        #expect(transcript.segments.map(\.text) == ["می\u{200C}آیی؟", "کتاب\u{200C}ها اینجاست..."])
        #expect(transcript.wordTexts == ["می\u{200C}آیی؟", "کتاب\u{200C}ها", "اینجاست..."])
        let run = transcript.engineRun
        #expect(run.engine == .tinyASR && run.engineLabel == "TinyASR" && run.model == "tinyasr-fa" && run.modelRevision == "rev of tinyasr-fa")
        #expect(run.requestedCompute == "cpuOnly" && run.actualCompute == "cpuOnly")
        for query in ["کتاب\u{200C}ها", "کتاب"] { #expect(try await library.search(query).hits.map(\.recordingID) == [id], "\(query)") }
        for format in TranscriptExportFormat.allCases {
            let text = try String(contentsOf: await library.exportTranscript(id, as: format), encoding: .utf8)
            #expect(text.contains("می\u{200C}آیی؟") && text.contains("کتاب\u{200C}ها اینجاست"), "\(format)")
        }
    }

    // MARK: What it hears

    /// Through the queue: this engine hears the recording evened out, one that does not ask for it hears it as it is.
    @Test func itHearsTheSoundEvenedOut() async throws {
        let world = try World()
        try await world.add()
        let setup = Setup(try Self.files())
        defer { try? FileManager.default.removeItem(at: setup.folder) }
        await setup.set(.ready, Self.persian)
        let model = Model(["fa"], [TinyASRWord(text: "سلام", start: 1.5, end: 2)])
        let other = ScriptedEngine(words: world.words, gate: world.gate)
        await other.configure { $0.keepsSounds = true }
        let queue = TranscriptionQueue(
            library: world.library, decoder: world.decoder, gate: world.gate, directories: world.directories, environment: World.environment,
            registrations: [.init(id: .tinyASR) { TinyASREngine(setup: setup) { _, _ in model } }, .init(id: .parakeetV3) { other }]
        )
        let desk = await Desk.started(world.gate, queue)
        defer { withExtendedLifetime(desk) {} }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        try await queue.enqueue(World.id, request: TranscriptionRequest(engine: .tinyASR, language: "fa-IR"))
        try await queue.wait(for: .completed)

        let sound = try world.decoder.openReader(for: URL(filePath: "/dev/null"))
        var plain: [Float] = []
        while case let part = try sound.read(maxFrames: 48_000), !part.isEmpty { plain += part.map { Float($0) / 32_768 } }
        let evened = EvenedSound.evened(plain, startingAt: 0, giving: 0..<Int64(plain.count))
        let offsets = await other.offsets, heard = model.heard.withLock { $0 }
        #expect(offsets.count == 3 && heard.count == 3)
        for (offset, samples) in zip(offsets, heard) {
            let first = Int(offset * 16_000)
            #expect(samples == Array(evened[first..<first + samples.count]))
            #expect(await other.sounds[offset] == Array(plain[first..<first + samples.count]))
        }
    }

    // MARK: Where it works

    /// The queue asks at a low priority. The work must not take that over.
    @Test func theLibraryWorksAtAHighPriorityOutsideSwiftConcurrency() async throws {
        let queue = DispatchQueue(label: "test", qos: .userInitiated)
        let (quality, thread) = try await Task.detached(priority: .utility) {
            try await TinyASR.run(on: queue) { _ in (qos_class_self().rawValue, String(cString: __dispatch_queue_get_label(nil))) }
        }.value
        #expect(quality == QOS_CLASS_USER_INITIATED.rawValue && thread == "test")
        #expect((1...4).contains(TinyASR.fastCores))
    }

    @Test func aCancelledCallEnds() async throws {
        let queue = DispatchQueue(label: "test"), started = AsyncStream<Void>.makeStream()
        let call = Task {
            try await TinyASR.run(on: queue) { isCancelled in
                started.continuation.yield()
                while !isCancelled() { usleep(1000) }
                throw CancellationError()
            }
        }
        for await _ in started.stream { break }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    /// The library works through the end in one piece: a call that was cancelled does not begin it.
    @Test(arguments: [false, true]) func theEndIsWorkedThroughUnlessTheCallWasCancelled(isCancelled: Bool) {
        var pushed: [Int] = [], cancelled = false, isFinished = false
        let result = Result {
            try TinyASR.feed(40_000, isCancelled: { cancelled }) { _, count in
                pushed.append(count)
                // With the last piece of sound: too late for the look before a piece.
                if pushed.count == 3 { cancelled = isCancelled }
            } finish: {
                isFinished = true
            }
        }
        #expect(pushed == [16_000, 16_000, 8_000])
        #expect(isFinished != isCancelled)
        if isCancelled { #expect(throws: CancellationError.self) { try result.get() } } else { #expect(throws: Never.self) { try result.get() } }
    }
}
