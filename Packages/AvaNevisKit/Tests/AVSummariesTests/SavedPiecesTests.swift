import AVCore
@testable import AVSummaries
import AVWork
import CryptoKit
import Foundation
import Synchronization
import Testing

/// Finished pieces of a summary over the end of the app.
@Suite struct SavedPiecesTests {
    private let id = RecordingID("one")
    private let root = FileManager.default.temporaryDirectory.appending(path: "pieces-\(UUID().uuidString)")

    /// One start of the app, on what the one before has left on the disk.
    private struct Start {
        let model = StandInModel(isDownloaded: true), gate = HeavyWorkGate()
        let library: StandInLibrary, service: DeviceSummaries, order: Order

        /// Refuses one stretch, and brings three overviews together at a time.
        init(
            _ root: URL, _ source: SummarySource = speech(500), holdsAfter count: Int = .max, isActive: Bool = true,
            write: (@Sendable (Data, URL) throws -> Void)? = nil
        ) async {
            await model.answer { text throws(SummaryModelError) in
                if text.contains("line number 300 ") { throw .refused }
                var draft = StandInModel.honest(text)
                draft.overview = "Line \(text.firstMatch(of: /number (\d+)/)?.1 ?? "") came."
                return draft
            }
            await model.merge { list throws(SummaryModelError) in list.joined(separator: " ") }
            if count != .max { await model.hold(true, after: count) }
            library = StandInLibrary(source)
            var tuning = SummaryTuning()
            tuning.mergedAtOnce = 3
            service = DeviceSummaries(
                library: library, gate: gate, device: SummaryDevice(model: "", name: "", osVersion: "", appVersion: ""), model: model, tuning: tuning,
                sleep: { _ in try Task.checkCancellation() }
            )
            order = await Order(service, gate, root: root, isActive: isActive, write: write)
        }

        func ends(_ id: RecordingID) async throws -> FinishedSummary {
            // Right after a start the service does not know of the job yet.
            await eventually("The job did not end") {
                if case .failed? = await service.jobState(for: id) { return true }
                let isSaved = await !library.saved.isEmpty, jobs = await order.queue.snapshot().jobs
                return isSaved && jobs.isEmpty
            }
            let saved = await library.saved
            #expect(saved.count == 1)
            return try #require(saved.first)
        }
    }

    private struct Whole {
        var summary: FinishedSummary
        var pieces: [String]
        var merges: [[String]]
    }

    private func folder(_ name: String) -> URL { root.appending(path: name) }
    private func remove() { try? FileManager.default.removeItem(at: root) }
    private func file(_ folder: URL) throws -> URL {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return folder.appending(path: try #require(names.first { $0.hasSuffix(".pieces.json") }))
    }

    /// Without an interruption.
    private func whole(write: (@Sendable (Data, URL) throws -> Void)? = nil) async throws -> Whole {
        let start = await Start(folder("whole"), write: write)
        await start.service.start(id)
        return Whole(summary: try await start.ends(id), pieces: await start.model.pieces, merges: await start.model.merges)
    }

    /// What is saved is the same but for the job and the time.
    private func isSame(_ one: FinishedSummary, _ other: FinishedSummary) -> Bool {
        var one = one
        (one.job, one.madeAt, one.facts.seconds) = (other.job, other.madeAt, other.facts.seconds)
        return one == other
    }

    /// The app ends before and after every write. It goes on with the next piece, and the text is
    /// the one it would have been.
    @Test func aKillAtAnyWriteCostsOnePieceAtMost() async throws {
        defer { remove() }
        let count = Mutex(0)
        let copy: @Sendable (URL) -> Void = { url in
            let number = count.withLock { $0 += 1; return $0 }
            try? FileManager.default.createDirectory(at: root.appending(path: "kills"), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: url.deletingLastPathComponent(), to: root.appending(path: "kills/\(number)"))
        }
        let whole = try await whole { data, url in
            copy(url)
            try data.write(to: url, options: .atomic)
            copy(url)
        }
        #expect(whole.summary.missing.count == 1 && whole.summary.facts.splits > 0 && whole.summary.facts.merges > 1)

        let last = count.withLock { $0 }
        // The first moment is before the job was on disk. A few side by side.
        let calls = try await withThrowingTaskGroup(of: [Int: Int].self) { group in
            for lane in 2..<6 {
                group.addTask {
                    var calls: [Int: Int] = [:]
                    for number in stride(from: lane, through: last, by: 4) {
                        let next = await Start(folder("kills/\(number)")) { try $0.write(to: $1, options: .atomic) }
                        let summary = try await next.ends(id)
                        #expect(isSame(summary, whole.summary), "\(number)")
                        let pieces = await next.model.pieces, merges = await next.model.merges
                        #expect(pieces == whole.pieces.suffix(pieces.count) && merges == whole.merges.suffix(merges.count), "\(number)")
                        #expect(next.order.files.isEmpty)
                        calls[number] = pieces.count + merges.count
                    }
                    return calls
                }
            }
            return try await group.reduce(into: [:]) { $0.merge($1) { one, _ in one } }
        }
        let left = calls.sorted { $0.key < $1.key }.map(\.value)
        // From everything to nothing, one call less with each write that came through.
        #expect(left.first == whole.pieces.count + whole.merges.count && left.last == 0)
        #expect(zip(left, left.dropFirst()).allSatisfy { $0 - 1 <= $1 && $1 <= $0 })
    }

    /// Two pieces are finished, and the app has ended in the third.
    private func interrupted() async throws -> URL {
        let start = await Start(folder("before"), holdsAfter: 2)
        await start.service.start(id)
        await eventually("The third piece does not run") { await start.model.pieces.count == 3 }
        let copy = folder("after")
        try FileManager.default.copyItem(at: start.order.root, to: copy)
        await start.service.cancel(id)
        return copy
    }

    enum Change: CaseIterable { case none, version, job, transcript, model, revision, format, language, isCut, isEmpty, isOther, hasNothingDone, isBeyondTheEnd }

    @Test(arguments: Change.allCases) func theyCountOnlyForTheSameWork(_ change: Change) async throws {
        defer { remove() }
        let whole = try await whole(), folder = try await interrupted(), file = try file(folder)
        let data = try Data(contentsOf: file)
        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var basis = try #require(json["basis"] as? [String: Any]), work = try #require(json["work"] as? [String: Any])
        var changed: Data?
        switch change {
        case .none: break
        case .version: basis["version"] = SavedPieces.version + 1
        case .job: basis["job"] = UUID().uuidString
        case .transcript: basis["transcript"] = "sha256:2"
        case .model: basis["model"] = "another"
        case .revision: basis["revision"] = "another"
        case .format: basis["format"] = "lecture"
        case .language: basis["language"] = "de"
        case .isCut: changed = data.prefix(data.count / 2)
        case .isEmpty: changed = Data()
        case .isOther: changed = Data("[1, 2]".utf8)
        case .hasNothingDone: work["done"] = [Any]()
        case .isBeyondTheEnd: json["fraction"] = 7
        }
        (json["basis"], json["work"]) = (basis, work)
        try (changed ?? JSONSerialization.data(withJSONObject: json)).write(to: file)

        let next = await Start(folder)
        #expect(isSame(try await next.ends(id), whole.summary))
        #expect(await next.model.pieces.count == whole.pieces.count - (change == .none ? 2 : 0))
        #expect(next.order.files.isEmpty)
    }

    /// Before it runs again: a cancel would throw them away, and the person is asked first.
    @Test func whatIsSavedIsKnownWhileItWaitsAfterAStart() async throws {
        defer { remove() }
        let folder = try await interrupted()
        let next = await Start(folder, isActive: false)
        let saved = try #require(await next.order.queue.snapshot().jobs.first?.savedFraction)
        #expect(saved > 0 && saved < 1)
        #expect(await next.model.pieces.isEmpty)
        // One that makes no sense says nothing.
        try Data(#"{"fraction":7}"#.utf8).write(to: try file(folder))
        #expect(await Start(folder, isActive: false).order.queue.snapshot().jobs.map(\.savedFraction) == [nil])
    }

    @Test func anotherTranscriptBeginsAnew() async throws {
        defer { remove() }
        let folder = try await interrupted()
        let next = await Start(folder, speech(500, hash: "sha256:2", also: [3: "Now it is about the roof of the house and nothing else, they say."]))
        let summary = try await next.ends(id)
        #expect(summary.source.hash == "sha256:2")
        #expect(await next.model.pieces.first?.contains("roof") == true)
    }

    /// As without the end of the app: people are often named one after the other. The summary is
    /// saved as one that was made with the earlier names.
    @Test func newNamesDoNotEndIt() async throws {
        defer { remove() }
        let whole = try await whole(), next = await Start(try await interrupted(), speech(500, names: "sha256:n"))
        let summary = try await next.ends(id)
        #expect(summary.source.speakerNamesHash == "" && summary.text == whole.summary.text)
        #expect(await next.model.pieces.count == whole.pieces.count - 2)
    }

    /// Nothing can be saved of it, and it is made all the same. The starts stay counted, and a
    /// recording in between costs no finished piece.
    @Test func aFullDisk() async throws {
        defer { remove() }
        let whole = try await whole(), folder = folder("full")
        let start = await Start(folder, holdsAfter: 2) { data, url in
            if url.lastPathComponent.hasSuffix(".pieces.json") { throw POSIXError(.ENOSPC) }
            try data.write(to: url, options: .atomic)
        }
        await start.service.start(id)
        await eventually("The third piece does not run") { await start.model.pieces.count == 3 }
        let name = try #require(start.order.files.first)
        #expect(start.order.files.count == 1)
        let job = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: name))) as? [String: Any])
        #expect(job["starts"] as? Int == 1)
        await start.order.queue.setRecording(true)
        await eventually("The device is not free") { await start.gate.holder == nil }
        await start.model.hold(false)
        await start.order.queue.setRecording(false)
        #expect(isSame(try await start.ends(id), whole.summary))
        // The third was asked for twice.
        #expect(await start.model.pieces.count == whole.pieces.count + 1)
    }

    /// The person tries again after every stretch was refused. That is a new try.
    @Test func whereNothingWasFinishedNothingIsKept() async throws {
        defer { remove() }
        let start = await Start(folder("refused"), speech(10))
        await start.model.answer { _ throws(SummaryModelError) in throw .refused }
        await start.service.start(id)
        await eventually("It does not fail") { if case .failed? = await start.service.jobState(for: id) { true } else { false } }
        #expect(start.order.files.count == 1)
    }

    /// The transcript changes twice while pieces are finished. What is saved then is of a text that
    /// is gone: it does not stay on disk, and nobody is told of progress that a new try cannot use.
    @Test func piecesOfATextThatIsGoneDoNotStay() async throws {
        defer { remove() }
        let start = await Start(folder("changed"), holdsAfter: 2)
        await start.service.start(id)
        await eventually("The third piece does not run") { await start.model.pieces.count == 3 }
        await start.library.set(source: speech(500, hash: "sha256:2"))
        await start.model.hold(true, after: 5)
        await eventually("The third piece of the second text does not run") { await start.model.pieces.count == 6 }
        #expect(start.order.files.count == 2)
        #expect(await start.order.queue.snapshot().jobs.first?.savedFraction != nil)
        let old = try #require(start.order.files.first { $0.hasSuffix(".pieces.json") })
        let oldPieces = try Data(contentsOf: folder("changed").appending(path: old))
        await start.library.set(source: speech(500, hash: "sha256:3"))
        await start.model.hold(false)
        await eventually("It does not fail") { await start.service.jobState(for: id) == .failed(.transcriptChanged) }
        #expect(start.order.files.count == 1)
        let job = try #require(await start.order.queue.snapshot().jobs.first)
        #expect(job.savedFraction == nil)

        // The app ended after the failure was written and before the pieces were gone.
        try oldPieces.write(to: folder("changed").appending(path: old))
        let next = await Start(folder("changed"))
        #expect(await next.order.queue.snapshot().jobs.first?.savedFraction == nil)
        #expect(next.order.files.count == 1)

        try await start.order.queue.retry(job.id)
        // Right after it the service still knows the failure.
        await eventually("It is not saved") { await !start.library.saved.isEmpty }
        #expect(try await start.ends(id).source.hash == "sha256:3")
        #expect(start.order.files.isEmpty)
    }

    /// Pieces that were made in another way must not be used. This fails when the instructions, the
    /// grammar or the tuning change: raise `SavedPieces.version`, and put the new digest here.
    @Test func theVersionGoesWithTheInstructions() {
        var all = "\(SummaryTuning()) \(SummaryTuning.downloaded) \(DownloadedModelProfile.all)"
        for format in SummaryFormat.allCases {
            let form = PieceForm(format)
            all += AppleSummaryModel.pieceInstructions("en", as: format) + AppleSummaryModel.overviewInstructions("en", as: format)
            all += DownloadedSummaryModel.words(form) + DownloadedSummaryModel.grammar(form) + "\(form.lists)"
        }
        all += AppleSummaryModel.piecePrompt("a", language: "en") + AppleSummaryModel.overviewPrompt(["a", "b"]) + DownloadedSummaryModel.overviewGrammar
        let digest = SHA256.hash(data: Data(all.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "35ab1ac1b418e1a4", "It is \(digest)")
        #expect(SavedPieces.version == 1)
    }
}
