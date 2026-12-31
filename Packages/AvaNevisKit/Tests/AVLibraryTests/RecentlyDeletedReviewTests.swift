import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let day: TimeInterval = 86_400
private let id = RecordingID("20261225_153000")
private let start = TestLibrary.clock

private extension TestLibrary {
    /// One saved recording with audio and a transcript. Its capture is gone.
    func saved(keepingCapture: Bool = false) async throws {
        let library = open()
        let capture = try capture()
        _ = try await library.commit(capture)
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: id)
        if !keepingCapture {
            try FileManager.default.removeItem(at: directories.captures.appendingPathComponent("session-1.capture"))
        }
    }

    /// The only entry of Recently Deleted.
    func onlyEntry() throws -> URL {
        let names = try FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path)
        return directories.recentlyDeleted.appendingPathComponent(try #require(names.first))
    }

    func purge(at time: Date) async throws -> Int {
        setTime(time)
        return try await open().purgeExpiredRecentlyDeleted()
    }

    func setTime(_ value: Date) { time.now = value }
}

/// Findings of a review. Each test describes what should hold.
@Suite struct RecentlyDeletedReviewTests {
    // MARK: Files that two recordings share

    /// Nothing was removed for good, and the user restores both.
    @Test(arguments: [true, false]) func twoRecordingsWithOneAudioFileBothComeBackWithIt(firstDeletedFirst: Bool) async throws {
        let files = try TestLibrary()
        let first = "20260302_101500", other = "20260302_101500_1"
        let sharing = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(first).opus")
        try files.seedDesktop([desktopRecord(), sharing])
        let library = files.open()
        for name in [first, other] { try await library.delete(RecordingID(name)) }
        let deleted = try await library.recentlyDeleted()
        for name in firstDeletedFirst ? [first, other] : [other, first] {
            try await library.restore(#require(deleted.first { $0.recording.id.rawValue == name }?.id))
        }
        let recordings = try await library.recordings()
        #expect(recordings.count == 2)
        for recording in recordings { #expect(recording.audioByteCount == Int64(TestLibrary.audio.count), "\(recording.id)") }
    }

    /// The transcript a deleted recording needs goes when the other one is transcribed again.
    @Test func aNewTranscriptLeavesTheOldOneThatADeletedRecordingShares() async throws {
        let files = try TestLibrary()
        let first = "20260302_101500", other = "20260302_101500_1"
        let sharing = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).md", with: "meeting_\(first).md")
        try files.seedDesktop([desktopRecord(), sharing])
        try files.seedFiles(other)
        let library = files.open()
        try await library.delete(RecordingID(first))
        try await library.save(transcript([(0, 5, "Again.")]), for: RecordingID(other), choosing: .replace)
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try await library.transcript(for: RecordingID(first)) != nil)
    }

    // MARK: The clock

    /// The clock is far ahead twice, for a moment each. In between the library sees the
    /// right time and shows the recording as not due.
    @Test func twoShortMomentsOfAWrongClockDestroyNothing() async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.open().delete(id)
        #expect(try await files.purge(at: start + 40 * day) == 0)
        files.setTime(start + day)
        #expect(try await files.open().recentlyDeleted().first?.isDue == false)
        #expect(try await files.purge(at: start + 42 * day) == 0)
        #expect(try await files.open().recentlyDeleted().count == 1)
    }

    /// Deleted while the clock was ahead. It once stood far too early for a moment, and
    /// from then on it is right.
    @Test func aMomentOfAnEarlyClockDoesNotEndTheThirtyDays() async throws {
        let files = try TestLibrary()
        try await files.saved()
        files.setTime(start + 365 * day)
        try await files.open().delete(id)
        #expect(try await files.purge(at: start) == 0)
        #expect(try await files.purge(at: start - 1000 * day) == 0)
        #expect(try await files.purge(at: start + day) == 0)
        #expect(try await files.open().recentlyDeleted().first?.isDue == false)
        #expect(try await files.purge(at: start + 2 * day) == 0)
        #expect(try await files.open().recentlyDeleted().count == 1)
    }

    // MARK: An entry that cannot be read

    /// A restore was cut off before the list was saved. Until the entry can be read, its
    /// files in the recordings folder are not a new recording.
    @Test(arguments: ["damaged record", "closed entry"])
    func anEntryThatCannotBeReadIsNotImported(_ how: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.open().delete(id)
        files.failures.cut(at: .filesRestored)
        await #expect(throws: PowerCut.self) {
            let library = files.open()
            try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        files.failures.cut(at: nil)
        let entry = try files.onlyEntry()
        let record = entry.appendingPathComponent(".entry.json")
        let bytes = try Data(contentsOf: record)
        if how == "damaged record" { try Data("[1".utf8).write(to: record) } else { chmod(entry.path, 0) }
        #expect(try await files.open().start().imported.isEmpty)
        if how == "damaged record" { try bytes.write(to: record) } else { chmod(entry.path, 0o755) }

        let library = files.open()
        #expect(try await library.recordings().isEmpty)
        let restored = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try await library.recording(restored)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try await library.recordings().count == 1)
    }

    /// "Nothing in Recently Deleted" would not be true.
    @Test func aListWithAnEntryThatCannotBeReadIsNotSimplyEmpty() async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.open().delete(id)
        let record = try files.onlyEntry().appendingPathComponent(".entry.json")
        chmod(record.path, 0)
        defer { chmod(record.path, 0o644) }
        let library = files.open()
        #expect(try await library.recentlyDeletedByteCount() > Int64(TestLibrary.audio.count))
        #expect(try await library.recentlyDeletedUnreadableCount() == 1)
        #expect(try await library.recentlyDeleted().isEmpty)
        // Not by the user, and not by time.
        let token = try DeletedRecordingID(files.onlyEntry().lastPathComponent)
        await #expect(throws: LibraryError.self) { try await library.deletePermanently([token]) }
        for days in [90.0, 92] { #expect(try await files.purge(at: start + days * day) == 0) }
        files.setTime(start)
        chmod(record.path, 0o644)
        #expect(try await library.recentlyDeletedUnreadableCount() == 0)
        #expect(try await library.recentlyDeleted().count == 1)
    }

    // MARK: A recording that is listed while its files are in an entry

    /// The list comes back, and one small file is in the way of the old one.
    @Test func oneFileInTheWayDoesNotKeepTheAudioAway() async throws {
        let files = try TestLibrary()
        try await files.saved()
        try files.write("{}", to: "meeting_\(id).captions.json")
        let list = try Data(contentsOf: files["meetings.json"])
        try await files.open().delete(id)
        try list.write(to: files["meetings.json"])
        try files.write("{\"new\": 1}", to: "meeting_\(id).captions.json")
        let library = files.open()
        #expect(try await library.recordings().map(\.id) == [id])
        #expect(try await library.recording(id)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try await library.transcript(for: id) != nil)
    }

    /// A delete failed, and its files could not be put back. The recorder still has the
    /// capture and saves the audio again before anything looks at Recently Deleted.
    @Test func anAudioThatIsSavedAgainDoesNotSplitTheRecording() async throws {
        let files = try TestLibrary()
        try await files.saved(keepingCapture: true)
        let library = files.open()
        files.failures.refuse { $0 == "meetings.json" || $0.hasPrefix("recordings/") }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        files.failures.refuse { _ in false }
        let capture = try files.capture()
        if try await library.recordingID(forCapture: capture.sessionID) == .audioLost(id) { _ = try await library.commit(capture) }
        let next = files.open()
        #expect(try await next.recordings().map(\.id) == [id])
        #expect(try await next.transcript(for: id) != nil)
        #expect(try await next.recentlyDeleted().isEmpty)
    }

    // MARK: Files that stay behind

    /// Every audio file of the recording goes, so the scan finds none to import.
    @Test(arguments: [["foo.wav", "foo.opus"], ["meetings.standup.opus"]])
    func aRecordingRemovedForGoodIsNotImportedAgain(_ names: [String]) async throws {
        let files = try TestLibrary()
        for name in names { try TestLibrary.audio.write(to: files[name]) }
        let library = files.open()
        #expect(try await library.start().imported.count == 1)
        try await library.delete(#require(await library.recordings().first?.id))
        try await library.deleteAllRecentlyDeleted()
        #expect(try await files.open().start().imported.isEmpty)
    }
}
