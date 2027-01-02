import AVCore
import AVModels
@testable import AVSpeakers
import Foundation
import Synchronization
import Testing

/// Only what needs no real model: how the engine treats the files it loads.
@Suite struct DownloadedEngineTests {
    private actor FakeSetup: ModelSetupService {
        var current = ModelSetupState.ready
        /// Where something else is the case than for the rest.
        private var states: [ModelID: ModelSetupState] = [:]
        private var gone: Set<ModelID> = []
        let folder: URL?
        private(set) var calls: [String] = []
        private(set) var held: Set<ModelReservation> = []
        private var isHeld = false

        init(folder: URL?) { self.folder = folder }
        /// `reserve` does not answer until let go, also when cancelled.
        func hold(_ held: Bool) { isHeld = held }

        func set(_ state: ModelSetupState) { current = state }
        func set(_ state: ModelSetupState, for model: ModelID) {
            states[model] = state
            for stream in streams[model] ?? [] { stream.yield(state) }
        }
        /// Its files are not handed out any more.
        func lose(_ model: ModelID) { gone.insert(model) }
        func models() -> [ModelDescriptor] { [] }
        func state(of model: ModelID) -> ModelSetupState { states[model] ?? current }
        private var streams: [ModelID: [AsyncStream<ModelSetupState>.Continuation]] = [:]
        func followers(of model: ModelID) -> Int { streams[model]?.count ?? 0 }
        /// Nothing more is told.
        func finish() { for sender in streams.values.joined() { sender.finish() } }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> {
            let (stream, sender) = AsyncStream.makeStream(of: ModelSetupState.self)
            sender.yield(state(of: model))
            streams[model, default: []].append(sender)
            return stream
        }
        func install(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never install") }
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never remove") }
        func installedLocation(of model: ModelID) -> URL? { folder }
        func reserve(_ model: ModelID) async -> ModelReservation? {
            calls.append("reserve")
            while isHeld { await Task.yield() }
            guard let folder, !gone.contains(model) else { return nil }
            let reservation = ModelReservation(model: model, folder: folder)
            held.insert(reservation)
            return reservation
        }
        func finishedLoading(_ reservation: ModelReservation) { calls.append("loaded") }
        func release(_ reservation: ModelReservation) {
            calls.append("release")
            #expect(held.remove(reservation) != nil)
        }
    }

    /// Finds nobody, and does not stop when it is told to.
    private actor StubbornModel: LoadedSpeakerModel {
        private(set) var hasBegun = false
        private var hung: UnsafeContinuation<Void, Never>?
        func turns(
            in audio: SpeechSamples, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
        ) async throws -> [SpeakerTurn] {
            await withUnsafeContinuation {
                hung = $0
                hasBegun = true
            }
            return []
        }
        func end() { hung?.resume() }
    }

    private final class Silence: AudioFileReader {
        let format = PCMFormat(sampleRate: 16_000, channels: 1)
        let frameCount: Int64 = 16_000
        func seek(toFrame frame: Int64) {}
        func read(maxFrames: Int) -> [Int16] { [Int16](repeating: 0, count: min(maxFrames, 16_000)) }
        func close() {}
    }

    private struct Decoder: AudioFileDecoding {
        func openReader(for url: URL) -> any AudioFileReader { Silence() }
    }

    private func turns(_ setup: FakeSetup) async throws {
        _ = try await DownloadedEngine.communityOne(setup: setup, decoder: Decoder()).turns(in: URL(filePath: "/nowhere"), speakers: nil, phrases: []) { _ in }
    }

    @Test func modelsBeingLoadedAreStillReady() async {
        let setup = FakeSetup(folder: nil)
        let engine = DownloadedEngine.communityOne(setup: setup, decoder: Decoder())
        await setup.set(.preparing)
        #expect(await engine.readiness() == .ready)
        for state in [ModelSetupState.updateRequired, .notInstalled] {
            await setup.set(state)
            #expect(await engine.readiness() == .missing(ModelCatalogue.speakers))
        }
        await setup.set(.verifying)
        #expect(await engine.readiness() == .checking)
    }

    /// Files that are checked again are there a moment later. A download that failed is not.
    @Test(arguments: [ModelSetupState.ready, .notInstalled]) func theEndOfACheckIsTold(_ outcome: ModelSetupState) async {
        let setup = FakeSetup(folder: nil), engine = DownloadedEngine.nemotron(setup: setup, decoder: Decoder())
        await setup.set(.verifying, for: ModelCatalogue.speakers)
        let answer = Task { await engine.changes().first { $0 != .checking } }
        while await setup.followers(of: ModelCatalogue.speakers) == 0 { await Task.yield() }
        await setup.set(outcome, for: ModelCatalogue.speakers)
        #expect(await answer.value == (outcome == .ready ? .ready : .missing(ModelCatalogue.speakersNemotron)))
    }

    /// A download tells ten times a second how far it is, which changes nothing for a job that waits.
    @Test(.timeLimit(.minutes(1)), arguments: [ModelSetupState.ready, .failed(code: "x", message: "No.")]) func aRunningDownloadIsToldOnce(_ end: ModelSetupState) async {
        let setup = FakeSetup(folder: nil), engine = DownloadedEngine.nemotron(setup: setup, decoder: Decoder())
        for model in Self.both { await setup.set(.notInstalled, for: model) }
        let changes = await engine.changes()
        for model in Self.both { while await setup.followers(of: model) == 0 { await Task.yield() } }
        for bytes in 1...50 {
            for model in Self.both {
                await setup.set(.downloading(receivedBytes: Int64(bytes), totalBytes: 50, fraction: Double(bytes) / 50), for: model)
            }
        }
        for model in Self.both { await setup.set(end, for: model) }
        await setup.finish()
        var answers: [WorkReadiness] = []
        for await answer in changes { answers.append(answer) }
        // For each of the two: as it was, that the download began, and how it ended.
        #expect(answers.count == 6)
        #expect(answers.last == (end == .ready ? .ready : .missing(ModelCatalogue.speakersNemotron)))
    }

    @Test func aLoadThatFailsHoldsNothing() async {
        let empty = FakeSetup(folder: URL(filePath: "/nowhere"))
        await #expect(throws: SpeakerEngineError.missingFile(SpeakerRuntime.segmentation)) { try await turns(empty) }
        #expect(await empty.calls == ["reserve", "release"])

        let gone = FakeSetup(folder: nil)
        await #expect(throws: SpeakerEngineError.notInstalled) { try await turns(gone) }
        #expect(await gone.calls == ["reserve"])
    }

    @Test(arguments: [false, true]) func theFilesAreHeldUntilTheSearchHasReallyEnded(isCancelled: Bool) async throws {
        let setup = FakeSetup(folder: URL(filePath: "/nowhere")), model = StubbornModel()
        let engine = DownloadedEngine.communityOne(setup: setup, decoder: Decoder()) { _ in model }
        let search = Task { try await engine.turns(in: URL(filePath: "/nowhere"), speakers: nil, phrases: []) { _ in } }
        while await !model.hasBegun { await Task.yield() }
        if isCancelled { search.cancel() }
        for _ in 0..<100 { await Task.yield() }
        #expect(await setup.calls == ["reserve", "loaded"])
        #expect(await setup.held.count == 1)
        await model.end()
        #expect(try await search.value.isEmpty)
        #expect(await setup.held.isEmpty)
    }

    @Test func aSearchCancelledWhileTheFilesAreCheckedLoadsNothing() async {
        let setup = FakeSetup(folder: URL(filePath: "/nowhere"))
        await setup.hold(true)
        let engine = DownloadedEngine.communityOne(setup: setup, decoder: Decoder()) { _ in
            Issue.record("It was loaded")
            return StubbornModel()
        }
        let search = Task { try await engine.turns(in: URL(filePath: "/nowhere"), speakers: nil, phrases: []) { _ in } }
        while await setup.calls.isEmpty { await Task.yield() }
        search.cancel()
        await setup.hold(false)
        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(await setup.calls == ["reserve", "release"])
    }

    // MARK: Nemotron 3, which also reads files of the other download

    private static let both = [ModelCatalogue.speakersNemotron, ModelCatalogue.speakers]

    @Test func theEnginesReadThePinnedDownloadsAndAreToldApart() async throws {
        let setup = FakeSetup(folder: nil), pinned = try ModelCatalogue.bundled()
        let old = DownloadedEngine.communityOne(setup: setup, decoder: Decoder()), new = DownloadedEngine.nemotron(setup: setup, decoder: Decoder())
        #expect(old.downloads == [ModelCatalogue.speakers] && new.downloads == Self.both)
        #expect(old.model != new.model && [old.model, new.model].allSatisfy(SpeakerEngineName.isOwn))
        #expect(SpeakerEngineName.label(old.model) != SpeakerEngineName.label(new.model))
        #expect([old.model, new.model, "speakrs-community1-vbx"].map(SpeakerEngineName.mostSpeakers) == [nil, 8, nil])
        for (model, files) in [(ModelCatalogue.speakersNemotron, NemotronRuntime.requiredFiles), (ModelCatalogue.speakers, SpeakerRuntime.requiredFiles)] {
            let paths = try #require(pinned[model]).files.map(\.path)
            for file in files { #expect(paths.contains { $0 == file || $0.hasPrefix(file + "/") }, "\(file)") }
        }
    }

    @Test(arguments: both) func nemotronIsReadyOnlyWithBothDownloads(_ missing: ModelID) async {
        let setup = FakeSetup(folder: nil), engine = DownloadedEngine.nemotron(setup: setup, decoder: Decoder())
        #expect(await engine.readiness() == .ready)
        await setup.set(.notInstalled, for: missing)
        #expect(await engine.readiness() == .missing(ModelCatalogue.speakersNemotron))
    }

    private func nemotronTurns(_ setup: FakeSetup, _ open: @escaping @Sendable ([URL]) throws -> any LoadedSpeakerModel) async throws -> [SpeakerTurn] {
        try await DownloadedEngine.nemotron(setup: setup, decoder: Decoder(), open: open)
            .turns(in: URL(filePath: "/nowhere"), speakers: nil, phrases: []) { _ in }
    }

    @Test func bothDownloadsAreHeldForTheRunAndGivenBack() async throws {
        let setup = FakeSetup(folder: URL(filePath: "/nowhere")), model = StubbornModel()
        let search = Task { try await nemotronTurns(setup) { _ in model } }
        while await !model.hasBegun { await Task.yield() }
        #expect(await Set(setup.held.map(\.model)) == Set(Self.both))
        #expect(await setup.calls == ["reserve", "reserve", "loaded", "loaded"])
        search.cancel()
        for _ in 0..<100 { await Task.yield() }
        #expect(await setup.held.count == 2)
        await model.end()
        #expect(try await search.value.isEmpty)
        #expect(await setup.held.isEmpty)
    }

    @Test func aLoadThatFailsGivesBothBack() async {
        let setup = FakeSetup(folder: URL(filePath: "/nowhere"))
        await #expect(throws: SpeakerEngineError.damagedParameters) { try await nemotronTurns(setup) { _ in throw SpeakerEngineError.damagedParameters } }
        #expect(await setup.calls == ["reserve", "reserve", "release", "release"])
        #expect(await setup.held.isEmpty)
    }

    // MARK: Nemotron 3 and the second look by community-1

    /// Stands for Nemotron in memory, and tells when it has left.
    private final class Loaded: Sendable {
        private let gone: @Sendable () -> Void
        init(_ gone: @escaping @Sendable () -> Void) { self.gone = gone }
        deinit { gone() }
    }

    /// Runs Nemotron's turns over one second of audio with stand-ins for both models.
    /// - Returns: how often community-1 was opened.
    private func openings(
        voices: [Int], phrases: [Range<TimeInterval>], failure: SpeakerEngineError? = nil
    ) async throws -> Int {
        let isInMemory = Mutex(true), opened = Mutex(0)
        let runtime = NemotronRuntime(
            hearing: { [nemotron = Loaded { isInMemory.withLock { $0 = false } }] _ in
                _ = nemotron
                return voices.enumerated().map { SpeakerTurn(start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.4, voice: $1) }
            },
            openSecondLook: {
                opened.withLock { $0 += 1 }
                let isNemotronStillThere = isInMemory.withLock { $0 }
                #expect(!isNemotronStillThere, "Both models are in memory")
                if let failure { throw failure }
                return { _, phrases in phrases.map { _ in [1, 0] } }
            }
        )
        let audio = try SpeechSamples(Silence())
        let turns = try await runtime.turns(in: audio, speakers: nil, phrases: phrases) { _ in }
        #expect(Set(turns.map(\.voice)) == Set(voices))
        return opened.withLock { $0 }
    }

    @Test func communityOneIsOpenedOnlyForASecondLookAndAfterNemotronHasLeft() async throws {
        #expect(try await openings(voices: [0, 1], phrases: [0..<0.6]) == 1)
        #expect(try await openings(voices: [0, 0], phrases: [0..<0.6]) == 0)
        #expect(try await openings(voices: [0, 1], phrases: []) == 0)
        // Too short to tell anything.
        #expect(try await openings(voices: [0, 1], phrases: [0..<0.2]) == 0)
    }

    @Test func aSecondLookThatCannotBeOpenedEndsTheSearch() async {
        await #expect(throws: SpeakerEngineError.stopped) { try await openings(voices: [0, 1], phrases: [0..<0.6], failure: .stopped) }
    }

    /// Community-1 is opened late, and what it lacks is said before anything is loaded all the same.
    @Test func missingFilesOfTheSecondLookAreSaidAtTheLoad() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nemotron-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for file in NemotronRuntime.requiredFiles {
            try FileManager.default.createDirectory(at: folder.appending(path: file), withIntermediateDirectories: true)
        }
        #expect(throws: SpeakerEngineError.missingFile(SpeakerRuntime.filterbank)) {
            try NemotronRuntime(folder: folder, voices: folder.appending(path: "voices"))
        }
    }

    @Test(arguments: both) func withoutOneOfTheTwoNothingIsLoadedOrHeld(_ missing: ModelID) async {
        let setup = FakeSetup(folder: URL(filePath: "/nowhere"))
        await setup.lose(missing)
        await #expect(throws: SpeakerEngineError.notInstalled) {
            try await nemotronTurns(setup) { _ in
                Issue.record("It was loaded")
                return StubbornModel()
            }
        }
        #expect(await setup.held.isEmpty)
    }
}
