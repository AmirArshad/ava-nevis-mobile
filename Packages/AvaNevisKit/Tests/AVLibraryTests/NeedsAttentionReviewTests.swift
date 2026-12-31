import AVCore
@testable import AVLibrary
import Foundation
import Testing

// The review of "Needs attention": attempts to pass its guards. A failing test here is a finding.

private let first = "20260302_101500"

private final class Trigger: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?
    func arm(_ work: @escaping @Sendable () -> Void) { lock.withLock { self.work = work } }
    func fire() { lock.withLock { defer { work = nil }; return work }?() }
}

private extension TestLibrary {
    var deletedURL: URL { directories.recentlyDeleted }
    func entryNames() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: deletedURL.path).sorted() }
    func record(_ token: String) -> URL { deletedURL.appendingPathComponent(token).appendingPathComponent(".entry.json") }

    /// All files with their bytes, without the note of the time and the search index.
    func state(_ root: URL? = nil) throws -> [String: Data] {
        var state: [String: Data] = [:]
        let root = (root ?? directories.root).path
        for path in try FileManager.default.subpathsOfDirectory(atPath: root)
        where !path.hasSuffix("library-clock.json") && !path.hasPrefix("search/") {
            var info = stat()
            guard lstat("\(root)/\(path)", &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            state[path] = FileManager.default.contents(atPath: "\(root)/\(path)") ?? Data()
        }
        return state
    }

    func duplicate() throws -> TestLibrary {
        let copy = try TestLibrary()
        copy.time.now = time.now
        try FileManager.default.removeItem(at: copy.directories.root)
        try FileManager.default.copyItem(at: directories.root, to: copy.directories.root)
        return copy
    }

    /// Only the recording with its audio, text and unsaid timing file, as older versions left it.
    func seedOld() throws {
        let row = desktopRecord().split(separator: "\n").filter { !$0.contains("\"captionsPath\"") }.joined(separator: "\n")
        try write("[\(row)]", to: "meetings.json")
        try Self.audio.write(to: self["meeting_\(first).opus"])
        try write(desktopTranscript, to: "meeting_\(first).md")
        try write("{\"timings\": 1}", to: "meeting_\(first).captions.json")
    }
}

@Suite struct NeedsAttentionLibraryReviewTests {
    // MARK: Remove anyway

    /// The first look fails for a reason that passes, and the second one can read the record.
    /// An entry that can be read must be refused, not removed.
    @Test func anEntryThatIsReadableAtTheSecondLookIsRefused() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let trigger = Trigger()
        let library = FileRecordingLibrary(
            directories: files.directories, hooks: LibraryHooks(willWrite: { _ in trigger.fire() }),
            timeZone: { TestLibrary.zone }, now: { files.time.now }
        )
        let new = try await library.commit(files.capture())
        try await library.delete(RecordingID(first))
        try FileManager.default.moveItem(at: files.deletedURL.appendingPathComponent(files.entryNames()[0]), to: files.deletedURL.appendingPathComponent("a"))
        try await library.delete(new)
        let token = try #require(files.entryNames().first { $0 != "a" })
        try FileManager.default.moveItem(at: files.deletedURL.appendingPathComponent(token), to: files.deletedURL.appendingPathComponent("b"))
        // A restore of the second one is cut off, so that settling it moves a file.
        files.failures.cut(at: .fileRestored(1))
        await #expect(throws: PowerCut.self) { try await files.open().restore(DeletedRecordingID("b")) }
        files.failures.cut(at: nil)

        let path = files.record("a").path
        chmod(path, 0)
        defer { chmod(path, 0o644) }
        trigger.arm { chmod(path, 0o644) }
        await #expect(throws: LibraryError.self) { try await library.removeUnreadableDeleted(DeletedRecordingID("a")) }
        #expect(try files.entryNames() == ["a", "b"])
    }

    /// The delete never became real: the list has the recording. Its timing file is the first
    /// that was moved, and the record of the recording does not name it.
    @Test func theTimingsOfAListedRecordingAreNotRemoved() async throws {
        let files = try TestLibrary()
        try files.seedOld()
        files.failures.cut(at: .fileMoved(1))
        await #expect(throws: PowerCut.self) { try await files.open().delete(RecordingID(first)) }
        files.failures.cut(at: nil)
        let token = try files.entryNames()[0]
        #expect(!files.exists("meeting_\(first).captions.json") && files.exists("meeting_\(first).opus"))
        try Data("[1".utf8).write(to: files.record(token))
        let library = files.open()
        #expect(try await library.recordings().count == 1)
        await #expect(throws: LibraryError.self) { try await library.removeUnreadableDeleted(DeletedRecordingID(token)) }
        #expect(FileManager.default.fileExists(atPath: files.deletedURL.appendingPathComponent("\(token)/meeting_\(first).captions.json").path))
    }

    /// Every named file, at every point where the delete can be cut off.
    @Test(arguments: 1...6) func aCutOffDeleteNeverLosesAFileOfTheListedRecording(_ moved: Int) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        // Without the one file that no record names.
        try FileManager.default.removeItem(at: files["meeting_\(first).transcript-old.captions.json"])
        files.failures.cut(at: .fileMoved(moved))
        await #expect(throws: PowerCut.self) { try await files.open().delete(RecordingID(first)) }
        files.failures.cut(at: nil)
        let token = try files.entryNames()[0]
        try Data("[1".utf8).write(to: files.record(token))
        let before = try files.state()
        await #expect(throws: LibraryError.self) { try await files.open().removeUnreadableDeleted(DeletedRecordingID(token)) }
        #expect(try files.state() == before)
    }

    @Test func aFolderInsideTheEntryGoesTooAndIsCounted() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.delete(RecordingID(first))
        let token = try files.entryNames()[0]
        try Data("[1".utf8).write(to: files.record(token))
        let bytes = try #require(await library.unreadableRecentlyDeleted().first?.byteCount)
        let inner = files.deletedURL.appendingPathComponent("\(token)/inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        try Data(count: 1_000).write(to: inner.appendingPathComponent("file"))
        #expect(try await library.unreadableRecentlyDeleted().first?.byteCount == bytes + 1_000)
        try await library.removeUnreadableDeleted(DeletedRecordingID(token))
        _ = try await files.open().purgeExpiredRecentlyDeleted()
        #expect(try files.entryNames().isEmpty)
    }

    @Test func linksInAndAsAnEntry() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let new = try await library.commit(files.capture())
        try await library.delete(new)
        let token = try files.entryNames()[0]
        let place = files.deletedURL.appendingPathComponent(token)
        // The record is a link to the list, the folder "linked" is the recordings folder.
        try FileManager.default.removeItem(at: files.record(token))
        try FileManager.default.createSymbolicLink(at: files.record(token), withDestinationURL: files["meetings.json"])
        try FileManager.default.createSymbolicLink(at: place.appendingPathComponent("all"), withDestinationURL: files.directories.recordings)
        try FileManager.default.createSymbolicLink(at: files.deletedURL.appendingPathComponent("linked"), withDestinationURL: files.directories.recordings)
        let before = try files.state(files.directories.recordings)
        await #expect(throws: LibraryError.notInRecentlyDeleted(DeletedRecordingID("linked"))) { try await library.removeUnreadableDeleted(DeletedRecordingID("linked")) }
        #expect(try await library.unreadableRecentlyDeleted().map(\.id.rawValue) == [token])
        try await library.removeUnreadableDeleted(DeletedRecordingID(token))
        #expect(try files.entryNames() == ["linked"])
        #expect(try files.state(files.directories.recordings) == before)
    }

    /// A process killed before any write, rename or flush, with a restore cut off before.
    @Test(arguments: [0, 1, 3]) func aCrashAnywhereLeavesTheEntryWholeOrGone(_ restored: Int) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        _ = try await files.open().commit(files.capture())
        try await files.open().delete(RecordingID(first))
        let token = try files.entryNames()[0]
        if restored > 0 {
            files.failures.cut(at: .fileRestored(restored))
            await #expect(throws: PowerCut.self) { try await files.open().restore(DeletedRecordingID(token)) }
            files.failures.cut(at: nil)
        }
        try Data("[1".utf8).write(to: files.record(token))
        _ = try await files.open().start()
        let prefix = "recently-deleted/\(token)/"
        let before = try files.state()
        let entry = before.filter { $0.key.hasPrefix(prefix) }
        // The note about files on their way goes with the entry. Nothing else does.
        let outside = before.filter { !$0.key.hasPrefix("recently-deleted/") && !$0.key.contains(".recently-deleted-") }

        let copies = Copies(files)
        let library = FileRecordingLibrary(directories: files.directories, hooks: copies.hooks, timeZone: { TestLibrary.zone }, now: { files.time.now })
        try await library.removeUnreadableDeleted(DeletedRecordingID(token))
        #expect(copies.all.count > 3)
        for (index, copy) in copies.all.enumerated() {
            let next = copy.open()
            let imported = try await next.start().imported
            let after = try copy.state()
            let left = after.filter { $0.key.hasPrefix("recently-deleted/") }
            #expect(left == entry || left.isEmpty, "\(index)")
            for (name, bytes) in outside where name != "recordings/meetings.json" { #expect(after[name] == bytes, "\(index) \(name)") }
            let hasAudioOutside = outside["recordings/meeting_\(first).opus"] != nil
            #expect(imported.map(\.rawValue) == (left.isEmpty && hasAudioOutside ? [first] : []), "\(index)")
            let answer = try await next.recordingID(forCapture: CaptureSessionID(rawValue: "session-1"))
            if case .audioLost = answer { Issue.record("\(index)") }
            #expect(answer != .notSaved, "\(index)")
        }
    }

    /// The delete took everything and never became real. The capture still had the audio, and
    /// saving it again put that in place. The entry has the only timings, and the audio in
    /// both places does not say that the entry is about another recording.
    @Test(arguments: [true, false]) func theOnlyTimingsStayWhenTheAudioCameBack(_ sameBytes: Bool) async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        let id = try await library.commit(capture)
        let recording = try #require(try await library.recording(id))
        let audio = try await library.audioURL(for: recording.id).lastPathComponent
        let extra = (audio as NSString).deletingPathExtension + ".captions.json"
        try files.write("{\"timings\": 1}", to: extra)
        files.failures.cut(at: .fileMoved(3))
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        let token = try files.entryNames()[0]
        #expect(!files.exists(audio) && !files.exists(extra))
        try Data("[1".utf8).write(to: files.record(token))

        let next = files.open()
        #expect(try await next.recordingID(forCapture: capture.sessionID) == .audioLost(id))
        if !sameBytes { try (Data(contentsOf: capture.audioFile) + Data([1, 2])).write(to: capture.audioFile) }
        #expect(try await next.commit(capture) == id)
        #expect(files.exists(audio) && !files.exists(extra))
        await #expect(throws: LibraryError.self) { try await next.removeUnreadableDeleted(DeletedRecordingID(token)) }
        #expect(FileManager.default.fileExists(atPath: files.deletedURL.appendingPathComponent("\(token)/\(extra)").path))
    }

    /// `attention` no longer keeps a copy of a damaged list. Whatever changes the list must.
    @Test(arguments: ["commit", "rename", "delete", "remove"]) func theDamagedListIsCopiedBeforeAnyChange(_ action: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let new = try await library.commit(files.capture())
        try await library.delete(new)
        let token = try files.entryNames()[0]
        try Data("[1".utf8).write(to: files.record(token))
        let damaged = "[1, \(desktopRecord())]"
        try files.write(damaged, to: "meetings.json")
        _ = await library.attention()
        #expect(try files.text("meetings.json") == damaged)
        switch action {
        case "commit": _ = try await library.commit(files.capture("session-2"))
        case "rename": try await library.rename(RecordingID(first), to: "Other")
        case "delete": try await library.delete(RecordingID(first))
        default: try await library.removeUnreadableDeleted(DeletedRecordingID(token))
        }
        let copies = try files.names().filter { $0 != "meetings.json" }.compactMap { try? files.text($0) }
        #expect(try copies.contains(damaged) || files.text("meetings.json") == damaged)
    }

    // MARK: Findings

    @Test func aDesktopLibraryWithFilesThisAppDoesNotKnow() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try files.write("12345", to: "notes.txt")
        try files.write("123", to: "settings.json")
        try files.write("1234567", to: "meetings.corrupt.20250101_000000.json")
        try files.write("ignored", to: ".DS_Store")
        try FileManager.default.createDirectory(at: files["old.capture"], withIntermediateDirectories: false)
        try files.write("12", to: "old.wav")
        try files.write("{}", to: "meeting_\(first).recovery-request.json")
        let library = files.open()
        _ = try await library.start()
        let before = try files.state()
        let answer = await library.attention()
        #expect(answer.items == [.filesKeptInDoubt(count: 3, byteCount: 10), .earlierDamagedLists(count: 1, byteCount: 7)])
        #expect(answer.importedAtStart.isEmpty)
        #expect(try files.state() == before)
    }

    @Test func aLibraryWithNothingButRecentlyDeleted() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try await files.open().delete(RecordingID(first))
        #expect(await files.open().attention() == LibraryAttention())
        let token = try files.entryNames()[0]
        try Data("[1".utf8).write(to: files.record(token))
        let bytes = try files.state().filter { $0.key.hasPrefix("recently-deleted/") }.reduce(0) { $0 + $1.value.count }
        guard case .unreadableDeletedRecordings(let found)? = await files.open().attention().items.first else { Issue.record("not reported"); return }
        #expect(found.map(\.byteCount) == [Int64(bytes)])
    }

    /// The scan leaves this file out at every start, because a transcript has its name. Then
    /// nothing says that it is there.
    @Test func audioThatIsNeverAddedIsReported() async throws {
        let files = try TestLibrary()
        try files.seedDesktop([desktopRecord().replacingOccurrences(of: "recordings/meeting_\(first).md", with: "recordings/talk.md")])
        try files.write(desktopTranscript, to: "talk.md")
        try TestLibrary.audio.write(to: files["talk.wav"])
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        #expect(try await files.open().start().imported.isEmpty)
        #expect(await library.attention().items == [.filesKeptInDoubt(count: 1, byteCount: Int64(TestLibrary.audio.count))])
    }

    /// The list is damaged while the app runs, and `attention` is the first to look.
    @Test func attentionWritesNothingWhenTheListWasDamagedMeanwhile() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        _ = try await library.start()
        try files.write("[1, \(desktopRecord())]", to: "meetings.json")
        let before = try files.state()
        _ = await library.attention()
        #expect(try files.state().keys.sorted() == before.keys.sorted())
    }
}

/// A copy of everything before each write, move and flush and at each step.
private final class Copies: @unchecked Sendable {
    let files: TestLibrary
    private(set) var all: [TestLibrary] = []
    init(_ files: TestLibrary) { self.files = files }
    private func take() { if let copy = try? files.duplicate() { all.append(copy) } }
    var hooks: LibraryHooks { LibraryHooks(cut: { _ in self.take() }, willWrite: { _ in self.take() }, didRename: { _ in self.take() }) }
}
