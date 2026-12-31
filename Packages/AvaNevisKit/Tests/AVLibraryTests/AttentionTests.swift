import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let id = RecordingID("20260302_101500")

private extension TestLibrary {
    /// Every file below the root: contents, date and file number.
    func everything() throws -> [String: String] {
        var result: [String: String] = [:]
        for case let name as String in try #require(FileManager.default.enumerator(atPath: directories.root.path)) {
            let path = directories.root.appendingPathComponent(name).path
            var info = stat()
            #expect(lstat(path, &info) == 0)
            let bytes = info.st_mode & S_IFMT == S_IFREG ? FileManager.default.contents(atPath: path)?.hashValue ?? -1 : 0
            result[name] = "\(bytes) \(info.st_size) \(info.st_ino) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }
        return result
    }

    /// Asks a library that is open, and checks that this changed nothing on disk.
    func attention(_ library: FileRecordingLibrary) async throws -> LibraryAttention {
        _ = try? await library.start()
        let before = try everything()
        let answer = await library.attention()
        #expect(await library.attention() == answer)
        #expect(try everything() == before)
        return answer
    }

    func attention() async throws -> LibraryAttention { try await attention(open()) }

    /// One recording, deleted. Returns the folder of its entry.
    func deletedOne() async throws -> URL {
        try seedDesktop()
        try await open().delete(id)
        let name = try #require(FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path).first)
        return directories.recentlyDeleted.appendingPathComponent(name)
    }
}

@Suite struct AttentionTests {
    @Test func aSoundLibraryHasNothingToSay() async throws {
        let files = try TestLibrary()
        #expect(try await files.attention() == LibraryAttention())
        try files.seedDesktop()
        #expect(try await files.attention() == LibraryAttention())
        let library = files.open()
        _ = try await library.commit(files.capture())
        #expect(try await files.attention(library) == LibraryAttention())
        try await library.delete(id)
        #expect(try await files.attention(library) == LibraryAttention())
    }

    @Test(arguments: ["closed", "folder"]) func aLibraryThatCannotBeRead(_ how: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let list = files["meetings.json"]
        let bytes = try Data(contentsOf: list)
        if how == "closed" { chmod(list.path, 0) } else {
            try FileManager.default.removeItem(at: list)
            try FileManager.default.createDirectory(at: list, withIntermediateDirectories: false)
        }
        let library = files.open()
        let answer = try await files.attention(library)
        guard case .libraryUnreadable(let reason)? = answer.items.first, answer.items.count == 1 else {
            Issue.record("\(answer)")
            return
        }
        #expect(!reason.isEmpty && !reason.contains(files.base.path))
        if how == "closed" { chmod(list.path, 0o644) } else {
            try FileManager.default.removeItem(at: list)
            try bytes.write(to: list)
        }
        #expect(try await files.attention(library).items.isEmpty)
    }

    @Test func aDamagedListAndItsCopy() async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        let damaged = "[1, \(desktopRecord())]"
        try files.write(damaged, to: "meetings.json")
        let backup = "meetings.corrupt.20261225_153000.json"
        #expect(try await files.attention().items
            == [.listDamaged(problem: "entries that are not recordings", backupName: backup, recordingsKept: 1)])
        // The list was repaired. The copy is still there at the next start.
        #expect(try await files.attention().items == [.earlierDamagedLists(count: 1, byteCount: Int64(damaged.utf8.count))])
    }

    @Test func aDamagedListWithoutACopy() async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        try files.write("[1, \(desktopRecord())]", to: "meetings.json")
        files.failures.refuse { $0.hasPrefix("meetings.corrupt") }
        #expect(try await files.attention().items
            == [.listDamaged(problem: "entries that are not recordings", backupName: nil, recordingsKept: 1)])
    }

    @Test(arguments: ["gone", "empty", "cut off"]) func aListedRecordingWithoutItsAudio(_ how: String) async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        let new = try await library.commit(capture)
        let audio = files["meeting_\(new).opus"]
        switch how {
        case "gone": try FileManager.default.removeItem(at: audio)
        case "empty": try Data().write(to: audio)
        default: #expect(truncate(audio.path, 100) == 0)
        }
        let recording = try #require(await library.recording(new))
        #expect(try await files.attention(library).items == [.audioMissing(recording)])
        // The recorder hears the same.
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .audioLost(new))
        _ = try await library.commit(capture)
        #expect(try await files.attention(library).items.isEmpty)
    }

    @Test(arguments: ["missing", "damaged", "empty"]) func filesSetAsideThatNoListAccountsFor(_ list: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try files.leaveOldDelete(id, saved: false)
        switch list {
        case "missing": try FileManager.default.removeItem(at: files["meetings.json"])
        case "damaged": try files.write("[1", to: "meetings.json")
        default: try files.write("[ ]", to: "meetings.json")
        }
        let aside = try files.names { $0.contains(".deleting.") }
        let bytes = try aside.reduce(0) { try $0 + Data(contentsOf: files[$1]).count }
        let kept = LibraryAttentionItem.filesKeptInDoubt(count: 7, byteCount: Int64(bytes))
        #expect(try await files.attention().items.contains(kept))
        // A list with recordings does not settle it.
        _ = try await files.open().commit(files.capture())
        #expect(try await files.attention().items.contains(kept))
    }

    /// Those are gone after the start, or tried again at the next one.
    @Test func filesOfARealDeleteAreNotInDoubt() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try files.leaveOldDelete(id, saved: true)
        let audio = files[try #require(files.names { $0.hasPrefix(".meeting_\(id).opus.deleting.") }.first)]
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(audio.path, 0) }
        let items = try await files.attention().items
        guard case .unfinishedWork(let texts)? = items.first, items.count == 1 else { Issue.record("\(items)"); return }
        #expect(texts.count == 1 && !texts[0].contains(files.base.path))
    }

    @Test func strayFilesAndCopiesOfCaptures() async throws {
        let files = try TestLibrary()
        try files.write("12345", to: "talk.m4a")
        try files.write("123", to: "half.temp.wav")
        try files.write("", to: "nothing.opus")
        #expect(try await files.attention().items == [.filesKeptInDoubt(count: 2, byteCount: 8)])

        // A copy belongs to its capture while that is there.
        files.failures.cut(at: .noteWritten)
        await #expect(throws: PowerCut.self) { try await files.open().commit(files.capture()) }
        files.failures.cut(at: nil)
        #expect(try await files.attention().items == [.filesKeptInDoubt(count: 2, byteCount: 8)])
        // Without it the list, empty as it is, cannot tell that it was discarded.
        try FileManager.default.removeItem(at: files.directories.captures.appendingPathComponent("session-1.capture"))
        let copies = try files.names { $0.hasPrefix("meeting_") }
        #expect(copies.count == 2)
        let bytes = try copies.reduce(8) { try $0 + Data(contentsOf: files[$1]).count }
        #expect(try await files.attention().items == [.filesKeptInDoubt(count: 4, byteCount: Int64(bytes))])
    }

    @Test(arguments: ["damaged", "closed record", "closed folder"]) func deletedRecordingsThatCannotBeRead(_ how: String) async throws {
        let files = try TestLibrary()
        let entry = try await files.deletedOne()
        let record = entry.appendingPathComponent(".entry.json")
        let bytes = try Data(contentsOf: record)
        switch how {
        case "damaged": try Data("[1".utf8).write(to: record)
        case "closed record": chmod(record.path, 0)
        default: chmod(entry.path, 0)
        }
        defer { chmod(entry.path, 0o755) }
        let library = files.open()
        let items = try await files.attention(library).items
        #expect(items.count == 1)
        guard case .unreadableDeletedRecordings(let found)? = items.first, found.count == 1 else { Issue.record("\(items)"); return }
        #expect(found[0].id.rawValue == entry.lastPathComponent)
        #expect(found[0].byteCount == (how == "closed folder" ? nil : try await library.recentlyDeletedByteCount()))
        #expect(try #require(found[0].lastChanged).timeIntervalSinceNow > -600)
        #expect(try await library.unreadableRecentlyDeleted() == found)
        #expect(try await library.recentlyDeletedUnreadableCount() == 1)
        // It can be read again, and the answer is a new one.
        chmod(entry.path, 0o755)
        chmod(record.path, 0o644)
        try bytes.write(to: record)
        #expect(try await files.attention(library).items.isEmpty)
    }

    @Test func aFolderOfDeletedRecordingsThatCannotBeRead() async throws {
        let files = try TestLibrary()
        _ = try await files.deletedOne()
        let folder = files.directories.recentlyDeleted
        chmod(folder.path, 0)
        defer { chmod(folder.path, 0o755) }
        let items = try await files.attention().items
        guard case .unfinishedWork(let texts)? = items.first, items.count == 1 else { Issue.record("\(items)"); return }
        #expect(texts.contains { $0.hasPrefix("Recently Deleted could not be read") })
        #expect(texts.allSatisfy { !$0.contains(files.base.path) })
    }

    /// Removed for good, says the app, and some of it is still on disk.
    @Test func aRemovalThatCouldNotBeFinished() async throws {
        let files = try TestLibrary()
        let entry = try await files.deletedOne()
        let audio = entry.appendingPathComponent("meeting_\(id).opus")
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        let removing = files.directories.recentlyDeleted.appendingPathComponent(".removing-\(entry.lastPathComponent)")
        defer { chflags(removing.appendingPathComponent(audio.lastPathComponent).path, 0) }
        let library = files.open()
        try await library.deleteAllRecentlyDeleted()
        #expect(try await files.attention(library).items
            == [.unfinishedWork(["Files of 1 permanently deleted recording could not be removed yet."])])
        chflags(removing.appendingPathComponent(audio.lastPathComponent).path, 0)
        try await library.purgeExpiredRecentlyDeleted()
        #expect(try await files.attention(library).items.isEmpty)
    }

    @Test func importedRecordingsAreNamedOnce() async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        let library = files.open()
        #expect(try await files.attention(library) == LibraryAttention(importedAtStart: [id]))
        #expect(try await files.attention() == LibraryAttention())
        try await library.delete(id)
        #expect(try await files.attention(library).importedAtStart.isEmpty)
    }

    @Test func theKindsHaveIDsOfTheirOwn() throws {
        let items: [LibraryAttentionItem] = [
            .libraryUnreadable(reason: ""), .listDamaged(problem: "", backupName: nil, recordingsKept: 0),
            .filesKeptInDoubt(count: 1, byteCount: 1), .earlierDamagedLists(count: 1, byteCount: 1),
            .unreadableDeletedRecordings([]), .unfinishedWork([]),
        ]
        #expect(Set(items.map(\.id)).count == items.count)
    }

    /// The list is damaged while the library is open. Being asked reports it without a copy,
    /// and the next use of the library makes the copy.
    @Test func damageThatNobodyHasMetYet() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        _ = try await library.start()
        // Set aside, and the damaged list cannot say whether it was to go.
        try files.write("12345", to: ".meeting_20250101_000000.opus.deleting.1")
        try files.write("[1, \(desktopRecord())]", to: "meetings.json")
        let problem = "entries that are not recordings", kept = LibraryAttentionItem.filesKeptInDoubt(count: 1, byteCount: 5)
        #expect(try await files.attention(library).items == [.listDamaged(problem: problem, backupName: nil, recordingsKept: 1), kept])
        #expect(try await library.recordings().count == 1)
        #expect(try await files.attention(library).items
            == [.listDamaged(problem: problem, backupName: "meetings.corrupt.20261225_153000.json", recordingsKept: 1), kept])
    }

    /// A folder has the name of the note, so the scan leaves the audio out.
    @Test func audioWhoseNoteCannotBeWrittenIsReported() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try FileManager.default.createDirectory(at: files["talk.md"], withIntermediateDirectories: false)
        try TestLibrary.audio.write(to: files["talk.wav"])
        #expect(try await files.attention().items == [.filesKeptInDoubt(count: 1, byteCount: Int64(TestLibrary.audio.count))])
    }
}
