import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let first = "20260302_101500"
private let other = "20260302_101500_1"

private extension TestLibrary {
    func place(_ id: DeletedRecordingID) -> URL { directories.recentlyDeleted.appendingPathComponent(id.rawValue) }
    func record(_ id: DeletedRecordingID) -> URL { place(id).appendingPathComponent(".entry.json") }
    func damage(_ id: DeletedRecordingID) throws { try Data("[1".utf8).write(to: record(id)) }
    func entryNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path).sorted()
    }

    /// Every file below the root with its bytes, without the note of the time.
    func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for case let name as String in try #require(FileManager.default.enumerator(atPath: directories.root.path)) {
            var isFolder: ObjCBool = false
            let url = directories.root.appendingPathComponent(name)
            _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
            if !isFolder.boolValue, name != "library-clock.json", !name.hasPrefix("search/") { result[name] = try Data(contentsOf: url) }
        }
        return result
    }

    /// A listed recording that shares its audio with one that is deleted and unreadable.
    func sharing() throws {
        let row = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(first).opus")
        try seedDesktop([desktopRecord(), row])
        try write(desktopTranscript, to: "meeting_\(other).md")
    }
}

private func refusal(_ work: () async throws -> Void) async -> LibraryError? {
    do { try await work(); return nil } catch { return error as? LibraryError }
}

@Suite struct RemoveUnreadableTests {
    /// One entry that cannot be read, a sound one, and a listed recording that shared its
    /// audio with the first.
    private func bench() async throws -> (TestLibrary, FileRecordingLibrary, bad: DeletedRecordingID, good: DeletedRecordingID) {
        let files = try TestLibrary()
        try files.sharing()
        let library = files.open()
        let new = try await library.commit(files.capture())
        try await library.delete(RecordingID(first))
        let bad = try #require(await library.recentlyDeleted().first).id
        try await library.delete(new)
        let good = try #require(await library.recentlyDeleted().first { $0.id != bad }).id
        try files.damage(bad)
        return (files, library, bad, good)
    }

    @Test func exactlyTheFolderOfTheEntryGoes() async throws {
        let (files, library, bad, good) = try await bench()
        #expect(try await library.unreadableRecentlyDeleted().map(\.id) == [bad])
        let bytes = try #require(await library.unreadableRecentlyDeleted().first?.byteCount)
        let storage = try await library.recentlyDeletedByteCount()
        let before = try files.contents()
        let changes = await library.changes()
        try await library.removeUnreadableDeleted(bad)

        #expect(try files.contents() == before.filter { !$0.key.hasPrefix("recently-deleted/\(bad)/") })
        #expect(try files.entryNames() == [good.rawValue])
        #expect(try await library.recentlyDeletedUnreadableCount() == 0)
        #expect(try await library.unreadableRecentlyDeleted().isEmpty)
        #expect(try await library.recentlyDeletedByteCount() == storage - bytes)
        #expect(await library.attention().items.isEmpty)
        var seen: [LibraryChange] = []
        for await change in changes { seen.append(change); if change != .reloaded { break } }
        #expect(seen.last == .recentlyDeletedChanged)

        // The recording that shared the audio, and the sound entry, have everything.
        let next = files.open()
        #expect(try await next.start().imported.isEmpty)
        #expect(try await next.recordings().map(\.id.rawValue) == [other])
        #expect(try Data(contentsOf: await next.audioURL(for: RecordingID(other))) == TestLibrary.audio)
        let back = try await next.restore(good)
        #expect(try Data(contentsOf: await next.audioURL(for: back)) == TestLibrary.audio)
    }

    @Test func aReadableEntryThatSharedTheAudioKeepsItsOwn() async throws {
        let files = try TestLibrary()
        try files.sharing()
        let library = files.open()
        try await library.delete(RecordingID(first))
        let bad = try #require(await library.recentlyDeleted().first).id
        try await library.delete(RecordingID(other))
        try files.damage(bad)
        try await library.removeUnreadableDeleted(bad)
        let next = files.open()
        _ = try await next.restore(#require(await next.recentlyDeleted().first).id)
        #expect(try Data(contentsOf: await next.audioURL(for: RecordingID(other))) == TestLibrary.audio)
    }

    @Test func onlyAnEntryThatCannotBeReadNowGoes() async throws {
        let (files, library, bad, good) = try await bench()
        let before = try files.contents()
        for id in [good.rawValue, "", ".", "..", "../recordings", "\(good)/../\(bad)", "./\(bad)", "\(bad)/", ".removing-\(bad)", "made-up"] {
            let id = DeletedRecordingID(id)
            #expect(await refusal { try await library.removeUnreadableDeleted(id) } == .notInRecentlyDeleted(id))
        }
        #expect(try files.contents() == before)
        try await library.removeUnreadableDeleted(bad)
        #expect(await refusal { try await library.removeUnreadableDeleted(bad) } == .notInRecentlyDeleted(bad))
    }

    @Test func anEntryThatBecameReadableIsRefused() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.delete(RecordingID(first))
        let id = try #require(await library.recentlyDeleted().first).id
        chmod(files.record(id).path, 0)
        #expect(try await library.unreadableRecentlyDeleted().map(\.id) == [id])
        chmod(files.record(id).path, 0o644)
        #expect(await refusal { try await library.removeUnreadableDeleted(id) } == .notInRecentlyDeleted(id))
        #expect(try await library.recentlyDeleted().map(\.id) == [id])
    }

    /// Before the first unlock nothing can be read. That says nothing about the entry.
    @Test func whileTheListCannotBeReadEitherNothingGoes() async throws {
        let (files, library, bad, _) = try await bench()
        let before = try files.contents()
        chmod(files["meetings.json"].path, 0)
        guard case .writeFailed? = await refusal({ try await library.removeUnreadableDeleted(bad) }) else { Issue.record("removed?"); return }
        chmod(files["meetings.json"].path, 0o644)
        #expect(try files.contents() == before)
    }

    @Test func aFolderThatCannotBeOpenedIsKept() async throws {
        let (files, library, bad, good) = try await bench()
        chmod(files.place(bad).path, 0)
        defer { chmod(files.place(bad).path, 0o755) }
        guard case .writeFailed? = await refusal({ try await library.removeUnreadableDeleted(bad) }) else { Issue.record("removed?"); return }
        #expect(try files.entryNames() == [bad.rawValue, good.rawValue].sorted())
    }

    /// The thirty days, and a second check, still do not remove it.
    @Test func timeRemovesNoUnreadableEntry() async throws {
        let (files, _, bad, _) = try await bench()
        for days in [40.0, 42] {
            files.time.now = TestLibrary.clock + days * 86_400
            _ = try await files.open().purgeExpiredRecentlyDeleted()
        }
        #expect(try files.entryNames() == [bad.rawValue])
    }

    // MARK: Moves that were cut off

    /// The recording was never deleted: the list still has it, and the entry its audio.
    @Test func theAudioOfAListedRecordingIsNotRemoved() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(RecordingID(first)) }
        files.failures.cut(at: nil)
        let id = DeletedRecordingID(try files.entryNames()[0])
        let record = try Data(contentsOf: files.record(id))
        try files.damage(id)
        let library = files.open()
        guard case .writeFailed? = await refusal({ try await library.removeUnreadableDeleted(id) }) else { Issue.record("removed?"); return }
        try record.write(to: files.record(id))
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try Data(contentsOf: await library.audioURL(for: RecordingID(first))) == TestLibrary.audio)
    }

    /// A restore had brought all files back, and the list did not have the recording yet.
    /// The files stay, and the next start lists them, as it does with every audio file.
    @Test func filesThatWereAlreadyOutsideStayAndAreListedAgain() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try await files.open().delete(RecordingID(first))
        files.failures.cut(at: .filesRestored)
        await #expect(throws: PowerCut.self) {
            let library = files.open()
            try await library.restore(#require(await library.recentlyDeleted().first).id)
        }
        files.failures.cut(at: nil)
        let id = DeletedRecordingID(try files.entryNames()[0])
        try files.damage(id)
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        let outside = try files.names { $0.hasPrefix("meeting_") }
        #expect(outside.count == 7)
        try await library.removeUnreadableDeleted(id)
        #expect(try files.entryNames().isEmpty)
        #expect(try files.names { $0.hasPrefix("meeting_") } == outside)
        #expect(await library.attention().items.isEmpty)

        let next = files.open()
        #expect(try await next.start().imported == [RecordingID(first)])
        #expect(try await next.transcript(for: RecordingID(first)) != nil)
        #expect(try files.names { $0.hasPrefix(".recently-deleted-") }.isEmpty)
    }

    // MARK: Crashes

    @Test func aCrashAtAnyStepLeavesAllOrNothing() async throws {
        for step in [LibraryStep.removalDecided] + (1...4).map(LibraryStep.fileRemoved) {
            let (files, library, bad, good) = try await bench()
            let before = try files.contents()
            files.failures.cut(at: step)
            await #expect(throws: PowerCut.self, "\(step)") { try await library.removeUnreadableDeleted(bad) }
            files.failures.cut(at: nil)
            #expect(!FileManager.default.fileExists(atPath: files.place(bad).path))
            let next = files.open()
            #expect(try await next.start().imported.isEmpty)
            #expect(try files.contents() == before.filter { !$0.key.hasPrefix("recently-deleted/\(bad)/") }, "\(step)")
            #expect(try files.entryNames() == [good.rawValue])
            #expect(try await next.recentlyDeletedUnreadableCount() == 0)
        }
    }

    /// Before the decisive rename, or when it cannot be forced to disk.
    @Test(arguments: ["the rename", "the flush"]) func aRefusingDiskLeavesTheWholeEntry(_ what: String) async throws {
        let (files, library, bad, _) = try await bench()
        let before = try files.contents()
        files.failures.refuse { what == "the rename" ? $0.contains(".removing-") : $0 == "recently-deleted/" }
        guard case .writeFailed? = await refusal({ try await library.removeUnreadableDeleted(bad) }) else { Issue.record("removed?"); return }
        files.failures.refuse { _ in false }
        #expect(try files.contents() == before)
        try await library.removeUnreadableDeleted(bad)
    }

    // MARK: Files that no record names

    /// What the entry of a cut-off delete can hold of a listed recording by its name alone.
    @Test(arguments: ["speakers.json", "transcript-old.md", "summary.md", "wav"])
    func whatHasTheNameOfAListedRecordingIsNotRemoved(_ suffix: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let name = "meeting_\(first).\(suffix)"
        let place = files.directories.recentlyDeleted.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: files[name])
        try Data("x".utf8).write(to: place.appendingPathComponent(name))
        try Data("[1".utf8).write(to: place.appendingPathComponent(".entry.json"))
        let library = files.open()
        guard case .writeFailed? = await refusal({ try await library.removeUnreadableDeleted(DeletedRecordingID("a")) }) else { Issue.record("removed?"); return }
        #expect(FileManager.default.fileExists(atPath: place.appendingPathComponent(name).path))
        // The recording has one of its own.
        try files.write("own", to: name)
        try await library.removeUnreadableDeleted(DeletedRecordingID("a"))
        #expect(try files.entryNames().isEmpty)
    }

    /// The deleted recording took such files along, and the listed one only shares its audio.
    @Test func filesOfAnotherRecordingWithTheSameAudioDoNotKeepItsEntry() async throws {
        let (files, library, bad, _) = try await bench()
        try Data("x".utf8).write(to: files.place(bad).appendingPathComponent("meeting_\(first).speakers.json"))
        #expect(!files.exists("meeting_\(first).speakers.json"))
        try await library.removeUnreadableDeleted(bad)
        #expect(!FileManager.default.fileExists(atPath: files.place(bad).path))
    }

    // MARK: Folders inside

    @Test func aClosedFolderInsideGoesAndItsLinksAreNotFollowed() async throws {
        let (files, library, bad, _) = try await bench()
        let inner = files.place(bad).appendingPathComponent("inner/more")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inner.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: inner.appendingPathComponent("link"), withDestinationURL: files.directories.recordings)
        let recordings = try files.contents().filter { $0.key.hasPrefix("recordings/") }
        chmod(inner.path, 0)
        #expect(try await library.unreadableRecentlyDeleted().first { $0.id == bad }?.byteCount == nil)
        try await library.removeUnreadableDeleted(bad)
        #expect(try files.entryNames().count == 1)
        #expect(try files.contents().filter { $0.key.hasPrefix("recordings/") } == recordings)
    }

    /// The app of an earlier version, or a crash, left the folder with one inside.
    @Test func theNextStartFinishesARemovalWithAFolderInside() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let inner = files.directories.recentlyDeleted.appendingPathComponent(".removing-a/inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inner.appendingPathComponent("file"))
        #expect(try await files.open().recentlyDeletedByteCount() == 0)
        #expect(try files.entryNames().isEmpty)
    }
}
