import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let day: TimeInterval = 86_400
private let id = RecordingID("20261225_153000")
private let start = TestLibrary.clock
private let first = "20260302_101500", other = "20260302_101500_1"

private extension TestLibrary {
    func saved(_ session: String = "session-1", at date: Date = clock) async throws {
        let library = open()
        let new = try await library.commit(capture(session, at: date))
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: new)
        try FileManager.default.removeItem(at: directories.captures.appendingPathComponent("\(session).capture"))
    }

    /// Two recordings with one audio file, and so with one timing file.
    func sharing() throws {
        let row = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(first).opus")
        try seedDesktop([desktopRecord(), row])
        try write(desktopTranscript, to: "meeting_\(other).md")
    }

    func contents() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: names().map { ($0, try Data(contentsOf: self[$0])) })
    }

    var entries: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path)) ?? []).sorted()
    }

    func file(_ name: String, of entry: String) -> URL { directories.recentlyDeleted.appendingPathComponent("\(entry)/\(name)") }

    func crash(at step: LibraryStep, _ body: (FileRecordingLibrary) async throws -> Void) async throws -> FileRecordingLibrary {
        failures.cut(at: step)
        await #expect(throws: PowerCut.self, "\(step)") { try await body(open()) }
        failures.cut(at: nil)
        return open()
    }

    func restoreFirst(_ library: FileRecordingLibrary) async throws -> RecordingID {
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
    }
}

@Suite struct RecentlyDeletedRepairTests {
    // MARK: An entry that cannot be read

    /// It holds back its own files for as long as it is damaged, and no others.
    @Test(arguments: ["damaged record", "missing record", "closed entry"])
    func aDamagedEntryHoldsBackOnlyItsOwnFiles(_ how: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.open().delete(id)
        // Under another name, which nothing in the entry's folder tells.
        try files.write("foreign", to: "meeting_\(id).md")
        _ = try await files.crash(at: .filesRestored) { _ = try await files.restoreFirst($0) }
        let entry = files.entries[0]
        let folder = files.directories.recentlyDeleted.appendingPathComponent(entry)
        switch how {
        case "damaged record": try Data("[1".utf8).write(to: files.file(".entry.json", of: entry))
        case "missing record": try FileManager.default.removeItem(at: files.file(".entry.json", of: entry))
        default: chmod(folder.path, 0)
        }
        defer { chmod(folder.path, 0o755) }
        try TestLibrary.audio.write(to: files["other.opus"])
        for launch in 0..<2 {
            let library = files.open()
            // An entry with no record and no files is nothing any more. Its audio would be lost
            // to the user if the scan did not list it.
            let isGone = how == "missing record"
            #expect(try await library.start().imported.count == (launch > 0 ? 0 : isGone ? 2 : 1))
            #expect(try await library.recordings().count == (isGone ? 2 : 1))
            #expect(try await library.recordings().contains { $0.title == "Recording other" })
            #expect(try await library.recentlyDeletedUnreadableCount() == (isGone ? 0 : 1))
        }
    }

    // MARK: Files that two recordings share

    @Test(arguments: [.deletionNoted, .entryWritten, .fileCopied(1), .fileCopied(2), .fileMoved(1), .filesSetAside, .metadataSaved] as [LibraryStep])
    func aCrashWhileMovingWithSharedFiles(_ step: LibraryStep) async throws {
        let files = try TestLibrary()
        try files.sharing()
        let before = try files.contents()
        let library = try await files.crash(at: step) { try await $0.delete(RecordingID(first)) }
        let report = try await library.start()
        #expect(report.imported.isEmpty && report.problems.isEmpty)
        let isDeleted = step == .metadataSaved
        #expect(try await library.recordings().count == (isDeleted ? 1 : 2))
        #expect(try await library.recentlyDeleted().count == (isDeleted ? 1 : 0))
        #expect(try await library.recording(RecordingID(other))?.audioByteCount == Int64(TestLibrary.audio.count))
        if isDeleted { #expect(try await files.restoreFirst(library).rawValue == first) }
        #expect(try files.contents().filter { $0.key != "meetings.json" } == before.filter { $0.key != "meetings.json" })
        #expect(try await library.recordings().count == 2)
        #expect(files.entries.isEmpty)
    }

    @Test(arguments: [.restorePlanned, .fileRestored(1), .filesRestored, .metadataSaved, .copyDropped(1), .copyDropped(2)] as [LibraryStep], [first, other])
    func aCrashWhileRestoringASharedFile(_ step: LibraryStep, _ deleted: String) async throws {
        let files = try TestLibrary()
        try files.sharing()
        let before = try files.contents()
        try await files.open().delete(RecordingID(deleted))
        let library = try await files.crash(at: step) { _ = try await files.restoreFirst($0) }
        let report = try await library.start()
        #expect(report.imported.isEmpty && report.problems.isEmpty)
        if try await library.recordings().count == 1 { #expect(try await files.restoreFirst(library).rawValue == deleted) }
        for recording in try await library.recordings() { #expect(recording.audioByteCount == Int64(TestLibrary.audio.count)) }
        #expect(try await library.recordings().count == 2)
        #expect(try files.contents().filter { $0.key != "meetings.json" } == before.filter { $0.key != "meetings.json" })
        #expect(files.entries.isEmpty)
    }

    /// Before its copy was made. The list was the only thing that told of the recording.
    @Test(arguments: [.entryWritten, .fileCopied(1)] as [LibraryStep]) func aListLostBeforeTheCopyIsMade(_ step: LibraryStep) async throws {
        let files = try TestLibrary()
        try files.sharing()
        _ = try await files.crash(at: step) { try await $0.delete(RecordingID(first)) }
        try files.write("[]", to: "meetings.json")
        let library = files.open()
        try await library.start()
        let entry = try #require(await library.recentlyDeleted().first)
        #expect(entry.recording.audioByteCount == Int64(TestLibrary.audio.count))
        let restored = try await library.restore(entry.id)
        #expect(try await library.recording(restored)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try await library.transcript(for: restored) != nil)
    }

    @Test func aCopyThatFailsChangesNothing() async throws {
        let files = try TestLibrary()
        try files.sharing()
        let before = try files.contents()
        let library = files.open()
        files.failures.refuse { $0.hasSuffix("/meeting_\(first).opus") }
        await #expect(throws: LibraryError.self) { try await library.delete(RecordingID(first)) }
        files.failures.refuse { _ in false }
        #expect(try files.contents() == before)
        #expect(files.entries.isEmpty)
    }

    /// The name is in place and listed, and what is in it is not the same any more.
    @Test func aSharedFileThatHasChangedIsNotShared() async throws {
        let files = try TestLibrary()
        try files.sharing()
        let library = files.open()
        try await library.delete(RecordingID(first))
        var changed = TestLibrary.audio
        changed[100] ^= 1
        try changed.write(to: files["meeting_\(first).opus"])
        let restored = try await files.restoreFirst(library)
        #expect(restored.rawValue == "\(first)_2")
        #expect(try Data(contentsOf: await library.audioURL(for: restored)) == TestLibrary.audio)
        #expect(try Data(contentsOf: await library.audioURL(for: RecordingID(other))) == changed)
    }

    /// What is removed for good is the entry's copy.
    @Test func removingOneForGoodLeavesTheOtherWhole() async throws {
        let files = try TestLibrary()
        try files.sharing()
        let library = files.open()
        try await library.delete(RecordingID(first))
        try await library.deleteAllRecentlyDeleted()
        #expect(try Data(contentsOf: await library.audioURL(for: RecordingID(other))) == TestLibrary.audio)
        #expect(try await library.transcript(for: RecordingID(other)) != nil)
    }

    // MARK: The clock

    /// It counts from the first look at a clock that is not behind any more.
    @Test func aDeleteWithAClockThatIsFarBehindGetsItsThirtyDays() async throws {
        let files = try TestLibrary()
        try await files.saved()
        files.time.now = start - 1000 * day
        let library = files.open()
        try await library.delete(id)
        #expect(try await library.recentlyDeleted().first?.isDue == false)
        for days in [5.0, 6, 20, 34.9] {
            files.time.now = start + days * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0)
            #expect(try await files.open().recentlyDeleted().first?.removalDate == start + 35 * day)
        }
        files.time.now = start + 35 * day
        #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0)
        files.time.now = start + 36 * day
        #expect(try await files.open().purgeExpiredRecentlyDeleted() == 1)
    }

    /// The latest time seen was wrong. A delete with the right clock still lasts 30 days.
    @Test func aWrongLatestTimeCostsNothing() async throws {
        let files = try TestLibrary()
        try await files.saved()
        files.time.now = start + 3650 * day
        _ = try await files.open().recentlyDeleted()
        files.time.now = start
        let library = files.open()
        try await library.delete(id)
        #expect(try await library.recentlyDeleted().first?.removalDate == start + 30 * day)
        files.time.now = start + 30 * day
        #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0)
        files.time.now = start + 31 * day
        #expect(try await files.open().purgeExpiredRecentlyDeleted() == 1)
    }

    /// Wrong for a moment again and again, also when the user deleted, with a look at the
    /// right time after each. Nothing goes before 30 real days, and all goes in the end.
    @Test func noSeriesOfWrongMomentsRemovesEarly() {
        var random = SplitMix(state: 7)
        for round in 0..<20_000 {
            func wrong(_ real: Double) -> Date {
                let size = [2.0, 29, 31, 45, 400, 4000][Int.random(in: 0..<6, using: &random)]
                return start + (real + Double.random(in: -size...size, using: &random)) * day
            }
            var mark = TimeMark(value: start - day)
            // One more look with the right clock after the last wrong moment before the delete.
            for look in [wrong(-2), start - day, start] { mark.look(look); mark.value = max(mark.value, look) }
            let deletedAt = Bool.random(using: &random) ? wrong(0) : start
            mark.look(deletedAt)
            mark.value = max(mark.value, deletedAt)
            let isBehind = TimeMark.isAhead(mark.value, of: deletedAt)
            var clock = RecentlyDeletedClock(deletedAt: isBehind ? mark.value : deletedAt, wasBehind: isBehind)
            var real = 0.0
            var removedAt: Double?
            while removedAt == nil, real < 9_000 {
                real += Double.random(in: 0.01...4, using: &random)
                clock.settle(start + real * day)
                if clock.check(start + real * day) == .remove { removedAt = real }
                if removedAt == nil, real < 60, Bool.random(using: &random), clock.check(wrong(real)) == .remove { removedAt = real }
            }
            guard let removedAt, removedAt >= 30 else {
                Issue.record("round \(round): removed at \(removedAt.map { "\($0)" } ?? "no time")")
                return
            }
        }
    }

    /// No record can hold such a time. It is ignored, and the time runs from the delete.
    @Test(arguments: [#"{"value": 900000000000}"#, #"{"value": 1e300}"#, #"{"value": -1e300}"#, #"{"value": 1000, "earlierSince": 1e300}"#])
    func aLatestTimeThatNoRecordCanHoldIsIgnored(_ content: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        try Data(content.utf8).write(to: files.directories.root.appendingPathComponent("library-clock.json"))
        try await files.open().delete(id)
        #expect(try await files.open().recentlyDeleted().map(\.deletedAt) == [files.time.now])
    }

    /// The device's clock is after the year 9999. A record with that date could not be read.
    @Test func aDeleteWhoseRecordCouldNotBeReadBackChangesNothing() async throws {
        let files = try TestLibrary()
        try await files.saved()
        let before = try files.names()
        let list = try Data(contentsOf: files["meetings.json"])
        let library = files.open()
        let right = files.time.now
        files.time.now = Date(timeIntervalSince1970: 300_000_000_000)
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        #expect(try files.names() == before)
        #expect(try Data(contentsOf: files["meetings.json"]) == list)
        #expect(!FileManager.default.fileExists(atPath: files.directories.recentlyDeleted.path))
        // With a right clock it works again, also without a new launch.
        files.time.now = right
        try await library.delete(id)
        #expect(try await library.recentlyDeleted().map(\.deletedAt) == [right])
    }

    // MARK: A listed recording and an entry that still has a file of it

    @Test func aFileInTheWayBlocksNoLaterDelete() async throws {
        let files = try TestLibrary()
        try await files.saved()
        try await files.saved("other", at: start - 60)
        try files.write("{}", to: "meeting_\(id).captions.json")
        let list = try Data(contentsOf: files["meetings.json"])
        try await files.open().delete(id)
        try list.write(to: files["meetings.json"])
        try files.write("{\"new\": 1}", to: "meeting_\(id).captions.json")
        let library = files.open()
        #expect(try await library.start().problems.count == 1)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try await library.recentlyDeletedUnreadableCount() == 0)
        for recording in try await library.recordings() { try await library.delete(recording.id) }
        #expect(try await library.recordings().isEmpty)
        // The old file is kept too, as an entry of its own.
        #expect(try await library.recentlyDeleted().count == 3)
        let whole = try #require(await library.recentlyDeleted().first { $0.recording.id == id && $0.recording.audioByteCount != nil })
        #expect(try await library.restore(whole.id) == id)
        #expect(try files.text("meeting_\(id).captions.json") == "{\"new\": 1}")
    }

    /// The audio is in the entry and cannot come back yet. The capture must wait.
    @Test func aCaptureIsNotSavedBesideAudioThatCannotComeBackYet() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        _ = try await library.commit(capture)
        files.failures.refuse { $0 == "meetings.json" || $0.hasPrefix("recordings/") }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .audioLost(id))
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        files.failures.refuse { _ in false }
        #expect(try await library.commit(capture) == id)
        #expect(try await library.recording(id)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(files.entries.isEmpty)
    }

    // MARK: What goes with a recording

    /// The other audio with this name is the recording of another row.
    @Test func audioOfAnotherRecordingWithTheSameStemStays() async throws {
        let files = try TestLibrary()
        for name in ["foo.wav", "foo.opus", "Foo.flac", "meetings.corrupt.20260101_000000.json"] { try TestLibrary.audio.write(to: files[name]) }
        try files.write(#"[{"id": "a", "audioPath": "/r/foo.wav"}, {"id": "b", "audioPath": "/r/foo.opus"}]"#, to: "meetings.json")
        let library = files.open()
        try await library.delete(RecordingID("a"))
        #expect(!files.exists("foo.wav") && files.exists("foo.opus") && files.exists("Foo.flac"))
        try await library.delete(RecordingID("b"))
        #expect(try files.names() == ["meetings.corrupt.20260101_000000.json", "meetings.json"])
    }

    // MARK: A save in doubt

    /// The list was written, and forcing it to disk failed.
    @Test(arguments: ["delete", "restore"]) func aSaveInDoubtSendsTheScreensToReadAgain(_ what: String) async throws {
        let files = try TestLibrary()
        try await files.saved()
        let before = try files.contents()
        let library = files.open()
        if what == "restore" { try await library.delete(id) }
        let entry = try await library.recentlyDeleted().first?.id
        let stream = await library.changes()
        files.failures.failFlush(of: "meetings.json")
        await #expect(throws: LibraryError.self) {
            if let entry { try await library.restore(entry) } else { try await library.delete(id) }
        }
        files.failures.failFlush(of: nil)
        var seen: [LibraryChange] = []
        for await change in stream {
            seen.append(change)
            if change == .recentlyDeletedChanged { break }
        }
        #expect(seen == [.reloaded, .reloaded, .recentlyDeletedChanged])
        for library in [library, files.open()] {
            #expect(try await library.recordings().count == (what == "delete" ? 0 : 1))
            #expect(try await library.recentlyDeleted().count == (what == "delete" ? 1 : 0))
        }
        if what == "delete" { _ = try await files.restoreFirst(library) }
        #expect(try files.contents() == before)
        #expect(files.entries.isEmpty)
    }

    // MARK: Delete all

    /// One came in after the question, and one of those it named is gone.
    @Test func onlyWhatWasAskedAboutIsRemoved() async throws {
        let files = try TestLibrary()
        let library = files.open()
        for number in 0..<4 { _ = try await library.commit(files.capture("s\(number)", at: start - Double(number))) }
        let recordings = try await library.recordings().map(\.id)
        for id in recordings.prefix(3) { try await library.delete(id) }
        let asked = try await library.recentlyDeleted().map(\.id)
        try await library.delete(recordings[3])
        try await library.deletePermanently(asked[0])
        try await library.deletePermanently(asked)
        #expect(try await library.recentlyDeleted().map(\.recording.id) == [recordings[3]])
        try await library.deletePermanently(asked)
        await #expect(throws: LibraryError.self) { try await library.deletePermanently([DeletedRecordingID("../recordings")]) }
        #expect(files.exists("meetings.json"))
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
