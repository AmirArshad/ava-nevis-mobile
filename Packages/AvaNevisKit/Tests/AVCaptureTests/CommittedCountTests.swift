import AVCore
import Foundation
import Testing
@testable import AVCapture

/// The note of how much was committed: what it may say, and that it decides on nothing but
/// the report of audio that is gone.
@Suite(.timeLimit(.minutes(5))) struct CommittedCountTests {
    private func note(_ bench: Bench, _ id: CaptureSessionID) -> URL { bench.folder(id).appendingPathComponent(CommittedCount.fileName) }
    private func written(_ bench: Bench, _ id: CaptureSessionID) -> CommittedCount? { folder(bench, id).committedCount() }
    private func folder(_ bench: Bench, _ id: CaptureSessionID) -> CaptureFolder {
        CaptureFolder(captures: bench.directories.captures, id: id, files: .live)
    }
    private func cut(_ bench: Bench, _ id: CaptureSessionID, piece: Int, to seconds: TimeInterval) {
        #expect(truncate(bench.pieceURL(id, piece).path, off_t(PCMFormat.capture.frames(in: seconds) * 2)) == 0)
    }

    /// A commit per chunk of a tenth of a second.
    private func started(_ bench: Bench, pieces: TimeInterval = 60) async throws -> (CaptureRecorder, CaptureSessionID) {
        let recorder = bench.recorder(configure: { $0.commitInterval = 0; $0.pieceDuration = pieces })
        return (recorder, try await recorder.start(RecordingOptions()))
    }

    /// Recovers and compares the gaps with unknown reason, as position and length.
    private func expectGaps(
        _ bench: Bench, _ id: CaptureSessionID, _ expected: [(TimeInterval, TimeInterval)], incomplete: Set<Int>,
        _ location: SourceLocation = #_sourceLocation
    ) async throws {
        #expect(folder(bench, id).examine().raw?.incomplete == incomplete, sourceLocation: location)
        _ = try await bench.recorder().recover(id)
        let gaps = try #require(bench.library.saved.first).capture.gaps
        #expect(gaps.count == expected.count && gaps.allSatisfy { $0.reason == .unknown }, "\(gaps)", sourceLocation: location)
        for (gap, expected) in zip(gaps, expected) {
            #expect(near(gap.position, expected.0) && near(gap.duration, expected.1), "\(gap)", sourceLocation: location)
        }
    }

    // MARK: The record

    @Test func onlyAWholeRecordIsRead() {
        let note = CommittedCount(piece: 7, frames: 2_880_000), record = note.record
        #expect(record.count == CommittedCount.recordSize && CommittedCount(record: record) == note)
        #expect(CommittedCount(record: []) == nil)
        #expect(CommittedCount(record: [UInt8](repeating: 0, count: 32)) == nil)
        #expect(CommittedCount(record: record + [0]) == nil)
        for length in 0..<record.count {
            #expect(CommittedCount(record: Array(record[..<length])) == nil)
            #expect(CommittedCount(record: record[..<length] + [UInt8](repeating: 0, count: 32 - length)) == nil)
        }
        for bit in 0..<(record.count * 8) {
            var damaged = record
            damaged[bit / 8] ^= 1 << (bit % 8)
            #expect(CommittedCount(record: damaged) == nil)
        }
        // Half of a new record over an old one.
        let next = CommittedCount(piece: 8, frames: 48_000).record
        for length in 9..<32 where next[..<length] != record[..<length] {
            #expect(CommittedCount(record: Array(next[..<length]) + record[length...]) == nil)
        }
    }

    /// It follows every commit and never runs ahead of the flush.
    @Test func itNamesWhatIsOnDisk() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        #expect(written(bench, id) == nil)
        for tenth in 1...25 {
            await bench.record(recorder, seconds: 0.1)
            let piece = (tenth - 1) / 10 + 1
            #expect(written(bench, id) == CommittedCount(piece: piece, frames: Int64(tenth - (piece - 1) * 10) * 4_800))
        }
        try await recorder.discard()
        #expect(!bench.exists(id))
    }

    // MARK: After a power cut

    enum Left: CaseIterable { case nothing, zeros, half, foreign, older }

    /// Audio is gone, and the last note as well. Then the manifest's count is all there is:
    /// it is from the first commit, a tenth of a second. An older note is better than that.
    @Test(arguments: Left.allCases) func whatIsReportedWithoutTheLastNote(_ left: Left) async throws {
        // Kept of a second, reported without a note, reported with one from the middle.
        for (kept, without, withOlder) in [(0.5, 0.0, 0.0), (0.3, 0, 0.2), (0.05, 0.05, 0.45)] {
            let bench = Bench()
            let (recorder, id) = try await started(bench)
            await bench.record(recorder, seconds: 0.5)
            let older = try Data(contentsOf: note(bench, id))
            await bench.record(recorder, seconds: 0.5)
            switch left {
            case .nothing: try FileManager.default.removeItem(at: note(bench, id))
            case .zeros: try Data(count: 32).write(to: note(bench, id))
            case .half: try Data(contentsOf: note(bench, id)).prefix(16).write(to: note(bench, id))
            case .foreign: try Data("something else that is not a count".utf8).write(to: note(bench, id))
            case .older: try older.write(to: note(bench, id))
            }
            cut(bench, id, piece: 1, to: kept)
            let missing = left == .older ? withOlder : without
            try await expectGaps(bench, id, missing > 0 ? [(kept, missing)] : [], incomplete: missing > 0 ? [1] : [])
            #expect(isPattern(bench.library.saved.first?.samples, seconds: kept))
        }
    }

    /// The whole file of the second piece is gone, half a second. The older note still names
    /// the first piece, and says nothing about the second.
    @Test(arguments: [true, false]) func aMissingPieceWithoutTheLastNote(older: Bool) async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        await bench.record(recorder, seconds: 1)
        let first = try Data(contentsOf: note(bench, id))
        await bench.record(recorder, seconds: 0.5)
        if older { try first.write(to: note(bench, id)) } else { try FileManager.default.removeItem(at: note(bench, id)) }
        try FileManager.default.removeItem(at: bench.pieceURL(id, 2))
        try await expectGaps(bench, id, [(1, 0.1)], incomplete: [2])
    }

    // MARK: Never about another piece

    /// The first write of the second piece fails and its number is used again. All that time
    /// the note names the first piece, and after the commit the audio that was committed.
    @Test func aNumberThatIsUsedAgainHasNoOldNote() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        await bench.record(recorder, seconds: 1)
        let first = try Data(contentsOf: note(bench, id))
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 0.1)
        #expect(try bench.manifest(id).pieces.map(\.index) == [1, 2])
        #expect(written(bench, id) == CommittedCount(piece: 2, frames: 4_800))
        // With either note, whole audio is whole.
        let copy = Bench()
        try FileManager.default.createDirectory(at: copy.root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bench.directories.captures, to: copy.directories.captures)
        try first.write(to: note(copy, id))
        try await expectGaps(copy, id, [], incomplete: [])
        try await expectGaps(bench, id, [], incomplete: [])
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1.1))
    }

    /// A piece is full, and the next one has a file but no commit yet: a note of a long
    /// piece says nothing about the short one after it.
    @Test func theNoteOfAFullPieceDoesNotCountForTheNext() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        await bench.record(recorder, seconds: 1)
        #expect(written(bench, id) == CommittedCount(piece: 1, frames: 48_000))
        // The app dies in the middle of the next piece's first write.
        try SyntheticAudioSource.samples(48_000..<49_000).withUnsafeBytes { try Data($0).write(to: bench.pieceURL(id, 2)) }
        try await expectGaps(bench, id, [], incomplete: [])
        #expect(bench.library.saved.first?.samples == SyntheticAudioSource.samples(0..<49_000))
    }

    /// The manifest closed the piece with a count, and that rules, whatever a note says.
    @Test func aClosedPieceKeepsTheManifestsCount() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench)
        await bench.record(recorder, seconds: 1)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 0.5)
        #expect(try bench.manifest(id).pieces.map(\.state) == [.closed, .open])
        try Data(CommittedCount(piece: 1, frames: 90_000).record).write(to: note(bench, id))
        try await expectGaps(bench, id, [], incomplete: [])
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1.5))
    }

    /// The manifest could not be written when the second piece began and does not list it.
    /// The note does, both for a piece that is shorter and for one that is gone.
    @Test(arguments: [0.2, nil]) func aPieceThatTheManifestDoesNotList(kept: TimeInterval?) async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        await bench.record(recorder, seconds: 1)
        bench.disk.failManifests(Array(repeating: EIO, count: 1_000))
        await bench.record(recorder, seconds: 0.5)
        bench.disk.failManifests([])
        #expect(try bench.manifest(id).pieces.map(\.index) == [1])
        if let kept { cut(bench, id, piece: 2, to: kept) } else { try FileManager.default.removeItem(at: bench.pieceURL(id, 2)) }
        try await expectGaps(bench, id, [(1 + (kept ?? 0), 0.5 - (kept ?? 0))], incomplete: [2])
    }

    /// Three things go wrong: manifests fail, then a write, and then audio of the piece that
    /// was given up is gone. The note names the next piece by then, so only the manifest's old
    /// count is left for the first.
    @Test func aPieceGivenUpWhileManifestsFailHasOnlyItsOldCount() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench)
        await bench.record(recorder, seconds: 1)
        bench.disk.failManifests(Array(repeating: EIO, count: 1_000))
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 0.5)
        bench.disk.failManifests([])
        #expect(written(bench, id) == CommittedCount(piece: 2, frames: 24_000))
        cut(bench, id, piece: 1, to: 0.05)
        try await expectGaps(bench, id, [(0.05, 0.05)], incomplete: [1])
    }

    // MARK: Nothing else

    /// A recovery that was cut short has marked the loss in its manifest. The note must not
    /// mark it again.
    @Test func aLossIsReportedOnce() async throws {
        let bench = Bench()
        let (recorder, id) = try await started(bench, pieces: 1)
        await bench.record(recorder, seconds: 1.5)
        try FileManager.default.removeItem(at: bench.pieceURL(id, 2))
        let crash = CrashPoint(.markedEncoded)
        let next = bench.recorder(hook: crash.hook)
        Task { _ = try? await next.recover(id) }
        await crash.wait()
        #expect(written(bench, id) == CommittedCount(piece: 2, frames: 24_000))
        try Data([1]).write(to: bench.folder(id).appendingPathComponent("recording.raw"))
        try await expectGaps(bench, id, [(1, 0.5)], incomplete: [])
    }

    /// Without audio a note changes nothing about what a folder is.
    @Test func aNoteAloneIsNoAudio() throws {
        let bench = Bench()
        let folder = CaptureFolder(captures: bench.directories.captures, id: CaptureSessionID(rawValue: "x"), files: .live)
        try folder.create()
        func kind() -> String { if case .empty = folder.inspect() { "empty" } else { "\(folder.inspect())" } }
        for content in [Data(CommittedCount(piece: 1, frames: 48_000).record), Data(), Data(count: 32)] {
            try content.write(to: folder.committedCountURL)
            #expect(kind() == "empty")
            try folder.write(CaptureManifest(sessionID: folder.id, startedAt: ManualClock.start, audioOnly: false))
            #expect(kind() == "empty")
            try FileManager.default.removeItem(at: folder.manifestURL)
        }
    }

    enum Trouble: CaseIterable { case none, cannotOpen, cannotWrite, writesHalf }

    /// Whatever happens to the note, the recording is the same.
    @Test func troubleWithTheNoteTouchesNothing() async throws {
        var results: [[String]] = []
        for trouble in Trouble.allCases {
            let bench = Bench()
            var files = bench.disk.operations
            if trouble == .cannotWrite { files.overwrite = { _, _ in throw CaptureFileOperations.posixError(ENOSPC) } }
            if trouble == .writesHalf {
                files.overwrite = { try CaptureFileOperations.live.overwrite($0, UnsafeRawBufferPointer(rebasing: $1.prefix(16))) }
            }
            var configuration = CaptureConfiguration()
            configuration.tickInterval = 1_000_000_000
            configuration.commitInterval = 0
            configuration.pieceDuration = 0.5
            let recorder = CaptureRecorder(
                directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { bench.source },
                clock: bench.clock, storage: bench.storage, configuration: configuration, files: files, hook: nil
            )
            let id = try await recorder.start(RecordingOptions())
            if trouble == .cannotOpen {
                try FileManager.default.createDirectory(at: note(bench, id), withIntermediateDirectories: false)
            }
            var seen: [String] = []
            func look() async throws {
                var status = await recorder.status()
                #expect(status.warnings.isEmpty)
                status.sessionID = nil
                var manifest = try bench.manifest(id)
                manifest.sessionID = CaptureSessionID(rawValue: "x")
                seen += ["\(status)", String(decoding: try manifest.data(), as: UTF8.self)]
            }
            for _ in 0..<8 {
                await bench.record(recorder, seconds: 0.1)
                try await look()
            }
            await recorder.addMarker()
            try await recorder.pause()
            try await look()
            #expect((written(bench, id) != nil) == (trouble == .none))

            let copy = Bench()
            try FileManager.default.createDirectory(at: copy.root, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: bench.directories.captures, to: copy.directories.captures)
            for (bench, recorder) in [(bench, recorder), (copy, copy.recorder())] {
                if bench === copy { _ = try await recorder.recover(id) } else { _ = try await recorder.stop() }
                let entry = try #require(bench.library.saved.first)
                #expect(isPattern(entry.samples, seconds: 0.8))
                seen.append("\(entry.capture.gaps) \(entry.capture.markers) \(entry.capture.duration)")
                #expect(!bench.exists(id))
            }
            results.append(seen)
        }
        #expect(results.allSatisfy { $0 == results[0] })
    }
}
