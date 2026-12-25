import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let first = "20260302_101500"
private let other = "20260302_101500_1"

private extension TestLibrary {
    /// The same library on disk once more, so that each way of asking can be the first look at it.
    func duplicate() throws -> TestLibrary {
        let copy = try TestLibrary()
        copy.time.now = time.now
        try FileManager.default.removeItem(at: copy.directories.root)
        try FileManager.default.copyItem(at: directories.root, to: copy.directories.root)
        return copy
    }

    /// Two desktop recordings with one audio file, and one of this app with a transcript.
    func three() async throws -> RecordingID {
        let row = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(first).opus")
        try seedDesktop([desktopRecord(), row])
        try write(desktopTranscript, to: "meeting_\(other).md")
        let library = open()
        let id = try await library.commit(capture())
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: id)
        return id
    }

    var entries: [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path)) ?? []).sorted()
            .map { directories.recentlyDeleted.appendingPathComponent($0) }
    }

    func files() throws -> [String: Data] {
        let root = directories.root.path
        return Dictionary(uniqueKeysWithValues: try FileManager.default.subpathsOfDirectory(atPath: root).filter { !$0.hasPrefix("search") }.map {
            ($0, Self.content(FileManager.default.contents(atPath: "\(root)/\($0)") ?? Data(), isJSON: $0.hasSuffix(".json")))
        })
    }

    /// A JSON file says the same with its keys in another order, and the clock file is
    /// written without an order.
    private static func content(_ data: Data, isJSON: Bool) -> Data {
        guard isJSON, let object = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
              let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
        else { return data }
        return sorted
    }

    /// Asks both ways, each as the first look of a new launch and then again. `after` runs
    /// on both copies before anything is asked.
    @discardableResult
    func expectOneAnswer(_ label: String = "", after: (TestLibrary) throws -> Void = { _ in }) async throws -> RecentlyDeletedSummary {
        let (one, two) = (try duplicate(), try duplicate())
        for files in [one, two] { try after(files) }
        let (single, combined) = (one.open(), two.open())
        var last: RecentlyDeletedSummary?
        for round in 1...2 {
            let entries = try await single.recentlyDeleted()
            let count = try await single.recentlyDeletedUnreadableCount()
            let unreadable = try await single.unreadableRecentlyDeleted()
            let bytes = try? await single.recentlyDeletedByteCount()
            let summary = try await combined.recentlyDeletedSummary()
            #expect(summary.entries == entries, "\(label), \(round)")
            #expect(summary.unreadable.map(\.id) == unreadable.map(\.id), "\(label), \(round)")
            #expect(summary.unreadable.map(\.byteCount) == unreadable.map(\.byteCount), "\(label), \(round)")
            #expect(summary.unreadable.count == count, "\(label), \(round)")
            #expect(summary.byteCount == bytes, "\(label), \(round)")
            // Of one and the same folder also the time it was changed.
            #expect(try await combined.unreadableRecentlyDeleted() == summary.unreadable, "\(label), \(round)")
            last = summary
        }
        // The same is settled and written.
        for files in [one, two] { for entry in files.entries { chmod(entry.path, 0o755) } }
        let (left, right) = (try one.files(), try two.files())
        let unequal = Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }.sorted()
        #expect(unequal.isEmpty, "\(label): \(unequal.map { "\($0): \(String(decoding: left[$0] ?? Data(), as: UTF8.self).prefix(400)) | \(String(decoding: right[$0] ?? Data(), as: UTF8.self).prefix(400))" })")
        return try #require(last)
    }
}

@Suite struct RecentlyDeletedSummaryTests {
    @Test func nothingWasEverDeleted() async throws {
        let files = try TestLibrary()
        _ = try await files.three()
        #expect(try await files.expectOneAnswer() == RecentlyDeletedSummary(entries: [], unreadable: [], byteCount: 0))
    }

    @Test func soundEntriesAlsoOnesThatShareFiles() async throws {
        let files = try TestLibrary()
        let new = try await files.three()
        for id in [first, new.rawValue, other] {
            files.time.now += 60
            try await files.open().delete(RecordingID(id))
        }
        let summary = try await files.expectOneAnswer()
        #expect(summary.entries.map(\.recording.id.rawValue) == [other, new.rawValue, first])
        #expect(summary.unreadable.isEmpty && summary.count == 3)
    }

    /// What is past its time, and a clock before the time of the delete, which is written down.
    @Test(arguments: [40.0, -3]) func atAnotherTime(days: Double) async throws {
        let files = try TestLibrary()
        let new = try await files.three()
        try await files.open().delete(new)
        files.time.now += days * 86_400
        let summary = try await files.expectOneAnswer()
        #expect(summary.entries.map(\.isDue) == [days > 0])
    }

    @Test(arguments: ["damaged record", "no record", "closed record", "closed folder"])
    func anEntryThatCannotBeRead(_ how: String) async throws {
        let files = try TestLibrary()
        let new = try await files.three()
        try await files.open().delete(RecordingID(first))
        let bad = try #require(files.entries.first).lastPathComponent
        try await files.open().delete(new)
        let summary = try await files.expectOneAnswer(how) { files in
            let folder = files.directories.recentlyDeleted.appendingPathComponent(bad)
            let record = folder.appendingPathComponent(".entry.json")
            switch how {
            case "damaged record": try Data("[1".utf8).write(to: record)
            case "no record": try FileManager.default.removeItem(at: record)
            case "closed record": chmod(record.path, 0)
            default: chmod(folder.path, 0)
            }
        }
        #expect(summary.entries.map(\.recording.id) == [new])
        #expect(summary.unreadable.map(\.id.rawValue) == [bad])
        // What is in a closed folder cannot be measured.
        #expect((summary.byteCount == nil) == (how == "closed folder"))
    }

    @Test(arguments: ["one", "all"]) func filesOfAnEntryAreGone(_ how: String) async throws {
        let files = try TestLibrary()
        try await files.open().delete(files.three())
        let entry = try #require(files.entries.first)
        for name in try FileManager.default.contentsOfDirectory(atPath: entry.path) where name != ".entry.json" && (how == "all" || name.hasSuffix(".opus")) {
            try FileManager.default.removeItem(at: entry.appendingPathComponent(name))
        }
        #expect(try await files.expectOneAnswer().entries.count == (how == "all" ? 0 : 1))
    }

    @Test func aRemovalThatWasCutOffStillUsesStorage() async throws {
        let files = try TestLibrary()
        try await files.open().delete(files.three())
        let library = files.open()
        let id = try #require(await library.recentlyDeleted().first).id
        files.failures.cut(at: .removalDecided)
        await #expect(throws: PowerCut.self) { try await library.deletePermanently(id) }
        files.failures.cut(at: nil)
        // This launch does not look again at what it could not remove.
        let summary = try await library.recentlyDeletedSummary()
        #expect(summary.count == 0 && (summary.byteCount ?? 0) > 0)
        #expect(try await library.recentlyDeletedByteCount() == summary.byteCount)
        try await files.expectOneAnswer()
    }

    private static let moveSteps: [LibraryStep] = [.entryWritten, .fileCopied(1), .fileMoved(1), .fileMoved(2), .filesSetAside, .metadataSaved]
    private static let restoreSteps: [LibraryStep] = [.restorePlanned, .fileRestored(1), .filesRestored, .metadataSaved, .copyDropped(1)]

    /// With a disk that takes moves, and with one that does not, so that the entry stays stuck.
    @Test(arguments: moveSteps.map { ("delete", $0) } + restoreSteps.map { ("restore", $0) }, [true, false])
    func anInterruptedMove(_ what: (kind: String, step: LibraryStep), canSettle: Bool) async throws {
        let files = try TestLibrary()
        let new = try await files.three()
        try await files.open().delete(new)
        if what.kind == "restore" { try await files.open().delete(RecordingID(first)) }
        files.failures.cut(at: what.step)
        await #expect(throws: PowerCut.self) {
            let library = files.open()
            if what.kind == "delete" { return try await library.delete(RecordingID(first)) }
            _ = try await library.restore(#require(await library.recentlyDeleted().first { $0.recording.id.rawValue == first }).id)
        }
        files.failures.cut(at: nil)
        try await files.expectOneAnswer("\(what)") { files in
            if !canSettle { files.failures.refuse { $0.contains("/") } }
        }
    }
}
