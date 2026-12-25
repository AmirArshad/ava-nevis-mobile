import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let day: TimeInterval = 86_400
private let start = TestLibrary.clock
private let id = RecordingID("20261225_153000")
private let first = "20260302_101500", other = "20260302_101500_1"

/// Copies the whole library before every write, move and flush, and at every step: each
/// copy is what a process killed at that moment leaves. A state that was seen before is
/// left out, because it can only end the same way.
private final class Snapshots: @unchecked Sendable {
    let files: TestLibrary
    private(set) var all: [(label: String, library: TestLibrary)] = []
    private var error: (any Error)?

    private(set) var seen: Set<[String: Data]>

    init(_ files: TestLibrary, seen: Set<[String: Data]> = []) { (self.files, self.seen) = (files, seen) }

    private func take(_ label: String) {
        do {
            if seen.insert(try files.state()).inserted { all.append((label, try files.duplicate())) }
        } catch { self.error = error }
    }

    func open() -> FileRecordingLibrary {
        let hooks = LibraryHooks(
            cut: { self.take("step \($0)") }, willWrite: { self.take("before \($0)") }, didRename: { self.take("after \($0)") }
        )
        return FileRecordingLibrary(directories: files.directories, hooks: hooks, timeZone: { TestLibrary.zone }, now: { self.files.time.now })
    }

    func finished() throws -> [(label: String, library: TestLibrary)] {
        if let error { throw error }
        return all
    }
}

private extension TestLibrary {
    func duplicate() throws -> TestLibrary {
        let copy = try TestLibrary()
        copy.time.now = time.now
        try FileManager.default.removeItem(at: copy.directories.root)
        try FileManager.default.copyItem(at: directories.root, to: copy.directories.root)
        return copy
    }

    /// Every file of the library with its bytes, except the time last seen.
    func state() throws -> [String: Data] {
        var state: [String: Data] = [:]
        let root = directories.root.path
        for path in try FileManager.default.subpathsOfDirectory(atPath: root) where !path.hasSuffix("library-clock.json") {
            state[path] = FileManager.default.contents(atPath: "\(root)/\(path)") ?? Data()
        }
        return state
    }

    func contents() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: names { !$0.hasPrefix(".") && $0 != "meetings.json" }.map { ($0, try Data(contentsOf: self[$0])) })
    }

    var entries: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path)) ?? []).sorted()
    }

    /// Two recordings with one audio file.
    func sharing() throws {
        let row = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(first).opus")
        try seedDesktop([desktopRecord(), row])
        try write(desktopTranscript, to: "meeting_\(other).md")
    }

    func saved() async throws {
        let library = open()
        let new = try await library.commit(capture())
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: new)
        try FileManager.default.removeItem(at: directories.captures.appendingPathComponent("session-1.capture"))
    }

    /// Opens, restores everything, and compares with what was there at first.
    func expectWhole(_ before: [String: Data], count: Int, _ label: String) async throws {
        let library = open()
        let report = try await library.start()
        #expect(report.imported.isEmpty && report.problems.isEmpty, "\(label): \(report)")
        for entry in try await library.recentlyDeleted() { _ = try await library.restore(entry.id) }
        let recordings = try await library.recordings()
        #expect(recordings.count == count, "\(label)")
        for recording in recordings { #expect(recording.audioByteCount == Int64(TestLibrary.audio.count), "\(label): \(recording.id)") }
        #expect(try contents() == before, "\(label)")
        #expect(entries.isEmpty, "\(label)")
        #expect(try hidden().isEmpty, "\(label)")
    }
}

@Suite struct RecentlyDeletedSecondReviewTests {
    // MARK: Crashes, also during the start that settles the first one

    @Test(arguments: ["delete", "restore"], ["alone", first, other])
    func aCrashAtAnyWriteAndASecondOneWhileSettling(_ what: String, _ which: String) async throws {
        let files = try TestLibrary()
        if which == "alone" { try await files.saved() } else { try files.sharing() }
        let target = which == "alone" ? id : RecordingID(which)
        let count = which == "alone" ? 1 : 2
        let before = try files.contents()
        if what == "restore" { try await files.open().delete(target) }
        let run = Snapshots(files)
        let library = run.open()
        if what == "delete" { try await library.delete(target) } else {
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        let crashes = try run.finished()
        #expect(crashes.count > 6)
        var seen: Set<[String: Data]> = []
        for (label, crashed) in crashes {
            let again = Snapshots(try crashed.duplicate(), seen: seen)
            try await again.open().start()
            seen = again.seen
            for (second, twice) in try again.finished() {
                try await twice.expectWhole(before, count: count, "\(what) \(which): \(label), then \(second)")
            }
            try await crashed.expectWhole(before, count: count, "\(what) \(which): \(label)")
        }
    }

    /// The list is lost after the crash. No audio may be lost or be there twice.
    @Test(arguments: ["delete", "restore"]) func aCrashAtAnyWriteAndThenALostList(_ what: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        if what == "restore" { try await files.open().delete(id) }
        let run = Snapshots(files)
        let library = run.open()
        if what == "delete" { try await library.delete(id) } else {
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        for (label, crashed) in try run.finished() {
            try crashed.write("[]", to: "meetings.json")
            let again = Snapshots(try crashed.duplicate())
            try await again.open().start()
            for (second, library) in try again.finished() + [("no second crash", crashed)] {
                try await expectOneRecording(library, "\(what): \(label), then \(second)")
            }
        }
    }

    private func expectOneRecording(_ files: TestLibrary, _ label: String) async throws {
        let library = files.open()
        try await library.start()
        for entry in try await library.recentlyDeleted() { _ = try await library.restore(entry.id) }
        #expect(try await library.recordings().map(\.audioByteCount) == [Int64(TestLibrary.audio.count)], "\(label)")
    }

    /// Removed for good is all or nothing, also when the start that goes on is cut off too.
    @Test func aCrashAtAnyWriteOfARemovalAndASecondOne() async throws {
        let files = try TestLibrary()
        try await files.saved()
        let before = try files.contents()
        try await files.open().delete(id)
        let run = Snapshots(files)
        let library = run.open()
        try await library.deletePermanently(#require(await library.recentlyDeleted().first?.id))
        var (kept, gone) = (0, 0)
        for (label, crashed) in try run.finished() {
            let again = Snapshots(try crashed.duplicate())
            try await again.open().start()
            for (second, left) in try again.finished() + [("no second crash", crashed)] {
                let library = left.open()
                #expect(try await library.start().imported.isEmpty)
                if let entry = try await library.recentlyDeleted().first {
                    kept += 1
                    _ = try await library.restore(entry.id)
                    #expect(try left.contents() == before, "\(label), then \(second)")
                } else {
                    gone += 1
                    #expect(try left.contents().isEmpty && left.entries.isEmpty, "\(label), then \(second)")
                }
            }
        }
        #expect(kept > 0 && gone > 0)
    }

    // MARK: The clock

    /// The clock was ahead when the user deleted, and too early at the next look. Each was
    /// for a moment. From then on it is right, and the library sees that twice.
    @Test(.disabled("Known limit: two different wrong clocks with no look at the right time between them cannot be told from real time."))
    func twoDifferentWrongMomentsDoNotEndTheThirtyDays() async throws {
        let files = try TestLibrary()
        try await files.saved()
        files.time.now = start + 365 * day
        try await files.open().delete(id)
        files.time.now = start - 1000 * day
        _ = try await files.open().recentlyDeleted()
        for days in [0.01, 1, 2.5] {
            files.time.now = start + days * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0, "day \(days)")
        }
        #expect(try await files.open().recentlyDeleted().count == 1)
    }

    /// The count began at a time that was itself wrong. A right clock for more than a day
    /// ends that, or the entry would stay for years.
    @Test func aCountThatBeganTooLateIsLoweredByAClockThatStaysRight() async throws {
        let files = try TestLibrary()
        try await files.saved()
        files.time.now = start + 3650 * day
        try await files.open().delete(id)
        for (days, removed) in [(3000.0, 0), (0, 0), (1.5, 0), (31, 0), (32, 0), (33, 1)] {
            files.time.now = start + days * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == removed, "day \(days)")
        }
    }

    /// A damaged number in `library-clock.json` that is still a number.
    @Test func aDamagedLatestTimeLeavesADeletedRecordingReadable() async throws {
        let files = try TestLibrary()
        try await files.saved()
        try Data(#"{"value": 900000000000}"#.utf8).write(to: files.directories.root.appendingPathComponent("library-clock.json"))
        try await files.open().delete(id)
        let library = files.open()
        #expect(try await library.recentlyDeletedUnreadableCount() == 0)
        #expect(try await library.recentlyDeleted().count == 1)
    }

    @Test(arguments: ["", "[1", "{}", #"{"value": "x"}"#, #"{"value": 4000000000}"#, "folder"])
    func aBadClockFileStopsNothing(_ content: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        let clock = files.directories.root.appendingPathComponent("library-clock.json")
        try FileManager.default.removeItem(at: clock)
        if content == "folder" { try FileManager.default.createDirectory(at: clock, withIntermediateDirectories: true) } else {
            try Data(content.utf8).write(to: clock)
        }
        try await files.open().delete(id)
        for (days, removed) in [(1.0, 0), (29.9, 0), (31, 0), (32.1, 1)] {
            files.time.now = start + days * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == removed, "day \(days)")
        }
    }

    // MARK: Files that two recordings share

    /// Both were deleted, and a list from before that is back. The order of the folders
    /// must not matter.
    @Test(arguments: [["a", "b"], ["b", "a"]]) func anOlderListGivesBothSharingRecordingsEverythingBack(_ tokens: [String]) async throws {
        let files = try TestLibrary()
        try files.sharing()
        let before = try files.contents()
        let list = try Data(contentsOf: files["meetings.json"])
        for (name, token) in zip([first, other], tokens) {
            let known = Set(files.entries)
            try await files.open().delete(RecordingID(name))
            let entry = try #require(files.entries.first { !known.contains($0) })
            let folder = files.directories.recentlyDeleted
            try FileManager.default.moveItem(at: folder.appendingPathComponent(entry), to: folder.appendingPathComponent(token))
        }
        try list.write(to: files["meetings.json"])
        let library = files.open()
        try await library.start()
        #expect(try await library.recordings().count == 2)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try files.contents() == before)
    }

    /// The entry has only a copy of the audio. The file in the recordings folder belongs to
    /// the recording that stayed.
    @Test(.disabled("Known limit: after the list is lost, a recording that shared audio with an unreadable entry is not imported while that entry is unreadable."))
    func anUnreadableEntryDoesNotHideTheRecordingItSharedWith() async throws {
        let files = try TestLibrary()
        try files.sharing()
        try await files.open().delete(RecordingID(first))
        let record = files.directories.recentlyDeleted.appendingPathComponent("\(files.entries[0])/.entry.json")
        try Data("[1".utf8).write(to: record)
        try files.write("[]", to: "meetings.json")
        let library = files.open()
        try await library.start()
        #expect(try await library.recordings().count == 1)
    }

    /// The same, and nobody looks for a month. The transcript is a listed recording's.
    @Test func thirtyDaysNeverRemoveWhatAListedRecordingIsMissing() async throws {
        let files = try TestLibrary()
        try files.sharing()
        let list = try Data(contentsOf: files["meetings.json"])
        for (name, token) in [(first, "a"), (other, "b")] {
            let known = Set(files.entries)
            try await files.open().delete(RecordingID(name))
            let entry = try #require(files.entries.first { !known.contains($0) })
            let folder = files.directories.recentlyDeleted
            try FileManager.default.moveItem(at: folder.appendingPathComponent(entry), to: folder.appendingPathComponent(token))
        }
        try list.write(to: files["meetings.json"])
        for days in [31.0, 33] {
            files.time.now = start + days * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0)
        }
        #expect(try await files.open().transcript(for: RecordingID(other)) != nil)
    }

    // MARK: Nothing blocks the save of a new capture

    @Test(arguments: ["damaged entry", "closed entry", "closed folder", "unreadable note"])
    func aNewCaptureIsSavedWhateverRecentlyDeletedIsLike(_ how: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.open().delete(id)
        let folder = files.directories.recentlyDeleted
        let entry = folder.appendingPathComponent(files.entries[0])
        switch how {
        case "damaged entry": try Data("[1".utf8).write(to: entry.appendingPathComponent(".entry.json"))
        case "closed entry": chmod(entry.path, 0)
        case "closed folder": chmod(folder.path, 0)
        default:
            try Data("[1".utf8).write(to: entry.appendingPathComponent(".entry.json"))
            try files.write("[]", to: ".recently-deleted-\(files.entries[0]).json")
            chmod(files[".recently-deleted-\(files.entries[0]).json"].path, 0)
        }
        defer {
            chmod(folder.path, 0o755)
            chmod(entry.path, 0o755)
        }
        let library = files.open()
        let capture = try files.capture("new", at: start + 60)
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .notSaved)
        let new = try await library.commit(capture)
        #expect(try await library.recording(new)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .saved(new))
    }
}
