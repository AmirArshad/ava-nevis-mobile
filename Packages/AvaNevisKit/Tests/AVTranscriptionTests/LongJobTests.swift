import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// Jobs of many windows, whose engine times a word a little differently in each window,
/// as real models do. The transcript must be the one the joining rule gives when it sees
/// all of the transcript so far, however the job got to its end.
@Suite(.timeLimit(.minutes(1))) struct LongJobTests {
    private static let seconds = 420.0

    /// Two words a second with sentences and repeated words, and nobody speaking for a
    /// while in the middle: windows without a single word.
    private static let speech: [SpokenWord] = (0..<840).compactMap { index in
        let start = Double(index) * 0.5 + 0.1
        guard !(130..<215).contains(start) else { return nil }
        let text = index % 11 == 0 ? "end." : index % 7 < 2 ? "very" : "w\(index)"
        return SpokenWord(start: start, end: start + 0.35, text: text)
    }

    /// Up to 0.2 s early or late, the same whenever the same window is heard.
    @Sendable private static func timing(_ word: SpokenWord, _ offset: Double) -> Double {
        0.2 * sin(word.start * 12.9898 + offset * 78.233)
    }

    private func world(seconds: Double = seconds) async throws -> World {
        // No silence to cut in: the edges fall where somebody is talking.
        let world = try World(seconds: seconds, silences: [], words: Self.speech.filter { $0.start < seconds })
        try await world.add()
        return world
    }

    private func launch(_ world: World, _ prepare: @Sendable (isolated ScriptedEngine) -> Void = { _ in }) async -> TranscriptionQueue {
        await world.launch(hearsEvenedSound: true) {
            $0.timing = Self.timing
            prepare($0)
        }
    }

    // MARK: The rule, written out

    private struct Window: Equatable {
        var start: Int64
        var end: Int64
        var pieces: [TimedPiece]
        var lookahead: [TimedPiece]
    }

    /// What each window adds, joined with everything before it. `offsets` are those of the
    /// windows asked for; the last of them ends the recording unless `open`.
    private func windows(_ heard: [Double: [TimedPiece]], offsets: [Double], seconds: Double, open: Bool = false) -> [Window] {
        let offsets = Set(offsets).sorted()
        let rate = Double(AudioWindow.sampleRate)
        // A window hears one second before the range it owns.
        let starts = offsets.map { $0 == 0 ? 0 : Int64(($0 * rate).rounded()) + Int64(AudioWindow.sampleRate) }
        var result: [Window] = []
        for (index, offset) in offsets.enumerated() {
            let isLast = index == offsets.count - 1
            if isLast, open { break }
            let end = isLast ? Int64(seconds * rate) : starts[index + 1]
            let edge = Double(end) / rate
            let all = (heard[offset] ?? []).map {
                TimedPiece(start: offset + $0.start, end: offset + $0.end, text: $0.text, spaceBefore: $0.spaceBefore)
            }
            result.append(Window(
                start: starts[index],
                end: end,
                pieces: PieceAssembly.join(
                    previous: result.flatMap(\.pieces),
                    lookahead: result.last?.lookahead ?? [],
                    following: all.filter { isLast || $0.start < edge },
                    seam: Double(starts[index]) / rate
                ),
                lookahead: isLast ? [] : all.filter { $0.start >= edge }
            ))
        }
        return result
    }

    private func expect(_ world: World, engines: [ScriptedEngine], seconds: Double = seconds) async throws {
        var heard: [Double: [TimedPiece]] = [:]
        for engine in engines { heard.merge(await engine.heard) { $1 } }
        let windows = windows(heard, offsets: Array(heard.keys), seconds: seconds)
        let transcript = try #require(try await world.library.transcript(for: World.id))
        #expect(transcript.segments == PieceAssembly.segments(from: windows.flatMap(\.pieces), withWords: true))
        #expect(transcript.duration == seconds)
        #expect(world.jobFolders.isEmpty)
        guard seconds == Self.seconds else { return }
        #expect(windows.count >= 14)
        #expect(windows.contains { $0.pieces.isEmpty })
        // Words around the edges did need the rule.
        let own = windows.map { window in
            heard.first { $0.key == max(0, Double(window.start) / 16_000 - 1) }!.value.count {
                let start = $0.start + max(0, Double(window.start) / 16_000 - 1)
                return start >= Double(window.start) / 16_000 && start < Double(window.end) / 16_000
            }
        }
        #expect(zip(windows, own).contains { $0.pieces.count < $1 })
        #expect(zip(windows, own).contains { $0.pieces.count > $1 })
    }

    // MARK: Ways to the end

    /// No window, one, two, and many.
    @Test(arguments: [0, 12, 45, seconds]) func straightThrough(seconds: Double) async throws {
        let world = try await world(seconds: seconds)
        let queue = await launch(world)
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        try await expect(world, engines: [world.engine], seconds: seconds)
    }

    /// Killed in a window after speech, in one of the silent stretch, and right after it.
    @Test(arguments: [3, 6, 8]) func resumedFromItsCheckpoint(killedIn window: Int) async throws {
        let world = try await world()
        let first = await launch(world) { $0.behaviours = [window: .hangIgnoringCancel] }
        try await first.enqueue(World.id, request: World.request)
        let before = world.engine
        try await eventually("window \(window) runs") { await before.offsets.count == window + 1 }

        // What is on disk is what the next launch goes on from.
        let folder = try #require(world.jobFolders.first)
        let saved = try (0..<window).map { index in
            let file = folder.appendingPathComponent(String(format: "window-%06d.json", index))
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(contentsOf: file))
            #expect(record.index == index)
            return Window(start: record.start, end: record.end, pieces: record.pieces, lookahead: record.lookahead)
        }
        #expect(world.windowFiles == window)
        #expect(await saved == windows(before.heard, offsets: before.offsets, seconds: Self.seconds, open: true))

        let second = await launch(world)
        await second.resumePending()
        try await second.wait(for: .completed)
        #expect(Set(await world.engine.heard.keys).isDisjoint(with: await before.heard.keys))
        try await expect(world, engines: [before, world.engine])
    }

    @Test func afterMemoryWarnings() async throws {
        let world = try await world()
        // The rest after a warning passes. The seconds of the time limit do not.
        world.time.letsThrough = .seconds(10)
        let queue = await launch(world)
        await world.engine.configure { $0.beforeWindow = { if [2, 6].contains($0) { await world.desk.memoryWarning() } } }
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(world.log.count("prepare") == 3)
        #expect(await world.engine.offsets.count == Set(world.engine.offsets).count)
        try await expect(world, engines: [world.engine])
    }

    @Test func cancelledAndAskedForAgain() async throws {
        let world = try await world()
        let queue = await launch(world) { $0.behaviours = [9: .hang] }
        try await queue.enqueue(World.id, request: World.request)
        try await eventually("the tenth window runs") { await world.engine.offsets.count == 10 }
        await queue.cancel(World.id)
        #expect(world.jobFolders.isEmpty)
        #expect(await world.library.saves.isEmpty)

        // Nothing of the cancelled job is left: every window runs again.
        try await queue.enqueue(World.id, request: World.request)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count(where: { $0 == 0 }) == 2)
        try await expect(world, engines: [world.engine])
    }

    /// Read back after a kill, it has everything that was found, and of what windows heard beyond their
    /// ends only what the next one is joined to.
    @Test func aCheckpointHoldsWhatIsStillAskedFor() throws {
        let store = JobStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), id = UUID()
        defer { try? FileManager.default.removeItem(at: store.root) }
        try FileManager.default.createDirectory(at: store.root.appendingPathComponent(id.uuidString), withIntermediateDirectories: true)
        let binding = CheckpointBinding(audio: "a", engine: .parakeetV3, identity: EngineModelIdentity(model: "m"))
        func piece(_ window: Int, _ index: Int) -> TimedPiece {
            TimedPiece(start: Double(window * 30 + index), end: Double(window * 30 + index) + 0.5, text: "\(window).\(index)")
        }
        var direct = Checkpoint(), all: [TimedPiece] = []
        // Many words, few, and none at all.
        for (index, count) in [20, 3, 0, 2].enumerated() {
            let record = WindowRecord(
                index: index, start: Int64(index) * 480_000, end: Int64(index + 1) * 480_000, pieces: (0..<count).map { piece(index, $0) },
                lookahead: [piece(index, 30)], binding: binding, compute: EngineCompute(actual: index == 3 ? "b" : "a")
            )
            try store.save(record, for: id)
            direct.append(record)
            all += record.pieces
            for checkpoint in [direct, try store.checkpoint(id, binding: binding)] {
                #expect(checkpoint.count == index + 1 && checkpoint.position == record.end)
                #expect(checkpoint.pieces == all && checkpoint.tail == all.suffix(PieceAssembly.seamPieces))
                #expect(checkpoint.lookahead == record.lookahead)
                #expect(checkpoint.computes.count == (index == 3 ? 2 : 1))
            }
        }
    }

    /// The rule needs no more of the transcript than its last pieces.
    @Test func joiningLooksOnlyAtTheEndOfTheTranscript() {
        var previous: [TimedPiece] = []
        for index in 0..<400 {
            let seam = Double(index) * 3
            func heard(_ from: Double, _ salt: Double) -> [TimedPiece] {
                (0..<12).map { step in
                    let start = from + Double(step) * 0.2 + 0.08 * sin(Double(step) * salt)
                    return TimedPiece(start: max(0, start), end: start + 0.15, text: ["a", "b", "a", "c."][Int(start / 0.2) & 3])
                }.sorted { $0.start < $1.start }
            }
            let lookahead = heard(seam, Double(index)).filter { $0.start >= seam }
            let following = heard(max(0, seam - 1), Double(index) + 0.5)
            let whole = PieceAssembly.join(previous: previous, lookahead: lookahead, following: following, seam: seam)
            #expect(PieceAssembly.join(previous: previous.suffix(PieceAssembly.seamPieces), lookahead: lookahead, following: following, seam: seam) == whole)
            previous += whole
        }
    }
}
