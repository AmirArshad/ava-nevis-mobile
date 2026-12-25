import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct DeleteTests {
    let id = RecordingID("20260302_101500")
    let other = "20260302_101500_1"

    private func seeded() throws -> TestLibrary {
        let files = try TestLibrary()
        try files.seedDesktop([desktopRecord(), desktopRecord(id: other)])
        try files.seedFiles(other)
        return files
    }

    @Test func everythingOfTheRecordingGoesAndNothingElse() async throws {
        let files = try seeded()
        let library = files.open()
        try await library.delete(id)
        #expect(try await library.recordings().map(\.id.rawValue) == [other])
        #expect(try files.names().allSatisfy { $0 == "meetings.json" || $0.hasPrefix("meeting_\(other).") })
        #expect(try files.names().count == 8)
        await #expect(throws: LibraryError.notFound(id)) { try await library.delete(id) }
        // Nothing of it is found again at the next launch.
        #expect(try await files.open().start().imported.isEmpty)
    }

    @Test func sharedFilesStay() async throws {
        let files = try TestLibrary()
        let sharing = desktopRecord(id: other)
            .replacingOccurrences(of: "meeting_\(other).opus", with: "meeting_\(id).opus")
            .replacingOccurrences(of: "meeting_\(other).summary.md", with: "MEETING_\(id).summary.md")
        try files.seedDesktop([desktopRecord(), sharing])
        try files.seedFiles(other)
        try await files.open().delete(id)
        #expect(files.exists("meeting_\(id).opus") && files.exists("meeting_\(id).summary.md"))
        #expect(!files.exists("meeting_\(id).md"))
    }

    @Test func aCutBeforeTheSavePutsTheFilesBack() async throws {
        let files = try seeded()
        let names = try files.names()
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        #expect(!files.exists("meeting_\(id).opus"))
        files.failures.cut(at: nil)
        let library = files.open()
        #expect(try await library.start().restoredFiles.count == 7)
        #expect(try files.names() == names)
        #expect(try await library.recordings().count == 2)
    }

    @Test func aCutAfterTheSaveRemovesTheFiles() async throws {
        let files = try seeded()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        files.failures.cut(at: nil)
        #expect(try await files.open().recordings().count == 1)
        #expect(try files.hidden().isEmpty)
    }

    /// The list is empty afterwards, and an empty list alone would prove nothing.
    @Test func aCutAfterTheSaveOfTheLastDeleteRemovesTheFiles() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        #expect(try await files.open().start().restoredFiles.isEmpty)
        #expect(try files.names() == ["meetings.json"])
    }

    /// The first start cannot remove the audio. The next one must still know that it may.
    @Test func aFileThatCannotBeRemovedYetIsRemovedLater() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        let audio = files[try #require(files.names { $0.hasPrefix(".meeting_\(id).opus.deleting.") }.first)]
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(audio.path, 0) }
        #expect(try await files.open().start().problems.count == 1)
        #expect(FileManager.default.fileExists(atPath: audio.path))
        chflags(audio.path, 0)
        try await files.open().start()
        #expect(try files.names() == ["meetings.json"])
    }

    /// Cut before the save, the recording is still listed. If the list is lost or
    /// damaged after that, its files are the only thing left and stay for good.
    @Test(arguments: ["listed", "missing", "damaged", "empty"])
    func aLastDeleteThatDidNotHappenNeverCostsTheFiles(_ list: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let names = try files.names()
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        switch list {
        case "missing": try FileManager.default.removeItem(at: files["meetings.json"])
        case "damaged": try files.write("[1", to: "meetings.json")
        case "empty": try files.write("[ ]", to: "meetings.json")
        default: break
        }
        let library = files.open()
        try await library.start()
        if list == "listed" {
            #expect(try files.names() == names)
            return
        }
        // The library writes an empty list itself now, exactly as the delete would have.
        let other = try await library.commit(files.capture())
        try await library.delete(other)
        #expect(try files.text("meetings.json") == "[]")
        for _ in 0..<2 { try await files.open().start() }
        let aside = try files.names { $0.hasPrefix(".meeting_\(id).opus.deleting.") }
        #expect(aside.count == 1)
        #expect(try Data(contentsOf: files[#require(aside.first)]) == TestLibrary.audio)
    }

    /// An older copy of the list comes back, for example from a device backup.
    @Test func aRecordingThatIsListedAgainGetsItsFilesBack() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let names = try files.names()
        let list = try Data(contentsOf: files["meetings.json"])
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        try list.write(to: files["meetings.json"])
        #expect(try await files.open().start().restoredFiles.count == 7)
        #expect(try files.names() == names)
    }

    /// Two deletes cut short in a row, with no launch between that emptied the list.
    @Test func anEarlierInterruptedDeleteIsFinishedByTheNextOne() async throws {
        let files = try seeded()
        let library = files.open()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await library.delete(id) }
        await #expect(throws: PowerCut.self) { try await library.delete(RecordingID(other)) }
        files.failures.cut(at: nil)
        try await files.open().start()
        #expect(try files.names() == ["meetings.json"])
    }

    /// The audio of one delete cannot be removed yet. The next delete empties the list and
    /// writes its own note, which then has to name the first audio too. Also when the first
    /// note is gone, because the list changed in between.
    @Test(arguments: [false, true])
    func aFileThatCouldNotBeRemovedIsRemovedAfterAnotherDelete(listChangedBetween: Bool) async throws {
        let files = try seeded()
        let library = files.open()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await library.delete(id) }
        files.failures.cut(at: nil)
        let audio = files[try #require(files.names { $0.hasPrefix(".meeting_\(id).opus.deleting.") }.first)]
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(audio.path, 0) }
        if listChangedBetween {
            try await library.rename(RecordingID(other), to: "B")
            try await files.open().start()
            #expect(!files.exists(Self.note))
        }
        try await library.delete(RecordingID(other))
        chflags(audio.path, 0)
        for _ in 0..<2 { try await files.open().start() }
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        #expect(try files.names() == ["meetings.json"])
    }

    @Test func aDeleteThatFailsLeavesTheNoteOfTheEarlierOne() async throws {
        let files = try seeded()
        let library = files.open()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await library.delete(id) }
        files.failures.cut(at: nil)
        let audio = files[try #require(files.names { $0.hasPrefix(".meeting_\(id).opus.deleting.") }.first)]
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(audio.path, 0) }
        let note = try files.text(Self.note)
        files.failures.refuse { $0 == "meetings.json" }
        await #expect(throws: LibraryError.self) { try await library.delete(RecordingID(other)) }
        #expect(try files.text(Self.note) == note)
        #expect(files.exists("meeting_\(other).opus"))
        files.failures.refuse { _ in false }
        chflags(audio.path, 0)
        try await files.open().start()
        #expect(try files.names().allSatisfy { $0 == "meetings.json" || $0.hasPrefix("meeting_\(other).") })
        #expect(files.exists("meeting_\(other).opus"))
    }

    private static let note = ".delete-in-progress.json"

    /// The last delete was cut off after its save, and what proves it cannot be read at
    /// first. A recording made meanwhile changes the list, which ends the proof.
    @Test(arguments: [note, ".library-leftovers-to-keep"], [false, true])
    func aProofThatCannotBeReadYetIsKept(_ name: String, saveBetween: Bool) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        if name != Self.note { try files.write("[]", to: name) }
        chmod(files[name].path, 0)
        let library = files.open()
        try await library.start()
        #expect(files.exists(Self.note))
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        chmod(files[name].path, 0o644)
        if saveBetween { _ = try await library.commit(files.capture()) }
        try await files.open().start()
        #expect(try files.names { $0.contains(".deleting.") }.isEmpty)
        #expect(!files.exists(Self.note))
    }

    /// The list was emptied by something else, and the note that would show it cannot be
    /// read. A later list with recordings must not condemn the files.
    @Test func withoutAReadableNoteALostListCostsNoFiles() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        try files.write("[ ]", to: "meetings.json")
        chmod(files[Self.note].path, 0)
        _ = try await files.open().commit(files.capture())
        chmod(files[Self.note].path, 0o644)
        for _ in 0..<2 { try await files.open().start() }
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
    }

    private static let doubt = ".library-leftovers-to-keep"

    /// A delete that was cut off before its save, so its recording was never deleted.
    /// Then the list is replaced by an empty one, by something else than a delete.
    private func cutBeforeTheSave() async throws -> TestLibrary {
        let files = try TestLibrary()
        try files.seedDesktop()
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        return files
    }

    /// The names in doubt cannot be written at the start, on a full disk for example.
    /// There is room again before the next save.
    @Test func namesInDoubtThatCouldNotBeWrittenAtTheStartAreWrittenLater() async throws {
        let files = try await cutBeforeTheSave()
        try files.write("[ ]", to: "meetings.json")
        files.failures.refuse { $0 == Self.doubt }
        let library = files.open()
        #expect(try await library.start().problems.count == 1)
        files.failures.refuse { _ in false }
        _ = try await library.commit(files.capture())
        try await files.open().start()
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
    }

    /// The same with a lost list. Once the names are noted that is settled: the files of
    /// a later delete are not in doubt, and none of them stays behind.
    @Test func namesAreNotedOnceAndNotForLaterDeletes() async throws {
        let files = try await cutBeforeTheSave()
        try FileManager.default.removeItem(at: files["meetings.json"])
        files.failures.refuse { $0 == Self.doubt }
        let library = files.open()
        try await library.start()
        files.failures.refuse { _ in false }
        let new = try await library.commit(files.capture())
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await library.delete(new) }
        files.failures.cut(at: nil)
        try await files.open().start()
        let aside = try files.names { $0.contains(".deleting.") }
        #expect(aside.count == 7 && aside.allSatisfy { $0.hasPrefix(".meeting_\(id).") })
    }

    /// The list is lost, damaged or emptied while the file with the names in doubt, from
    /// an earlier loss, cannot be read. Later it can be read again.
    @Test(arguments: ["missing", "damaged", "empty"])
    func aLostListCostsNoFilesWhileTheNamesInDoubtCannotBeRead(_ list: String) async throws {
        let files = try await cutBeforeTheSave()
        try files.write("[\".meeting_older.opus.deleting.1\"]", to: Self.doubt)
        chmod(files[Self.doubt].path, 0)
        switch list {
        case "missing": try FileManager.default.removeItem(at: files["meetings.json"])
        case "damaged": try files.write("[1", to: "meetings.json")
        default: try files.write("[ ]", to: "meetings.json")
        }
        let library = files.open()
        try await library.start()
        _ = try await library.commit(files.capture())
        chmod(files[Self.doubt].path, 0o644)
        try await files.open().start()
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        // Everything is in the one file again, and that is enough at the next start too.
        #expect(try files.names { $0.hasPrefix(Self.doubt) } == [Self.doubt])
        try await files.open().start()
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
    }

    /// The first file stays unreadable. That blocks no recording, makes one further file
    /// and not one for each loss, and that file goes when the files it names are back.
    @Test func aFurtherFileOfNamesInDoubtIsUsedAgainAndCleanedUp() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let list = try Data(contentsOf: files["meetings.json"])
        files.failures.cut(at: .filesSetAside)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        try files.write("[]", to: Self.doubt)
        chmod(files[Self.doubt].path, 0)
        for round in 0..<3 {
            try FileManager.default.removeItem(at: files["meetings.json"])
            try files.write("x", to: ".meeting_lost\(round).opus.deleting.1")
            _ = try await files.open().commit(files.capture("s\(round)"))
            #expect(try files.names { $0.hasPrefix(Self.doubt) }.count == 2)
        }
        #expect(try files.names { $0.contains(".deleting.") }.count == 10)
        try list.write(to: files["meetings.json"])
        for round in 0..<3 { try FileManager.default.removeItem(at: files[".meeting_lost\(round).opus.deleting.1"]) }
        try await files.open().start()
        #expect(files.exists("meeting_\(id).opus"))
        #expect(try files.names { $0.hasPrefix(Self.doubt) } == [Self.doubt])
    }

    /// Not even a further file that cannot be read makes the names get lost.
    @Test func everyUnreadableFileOfNamesInDoubtCounts() async throws {
        let files = try await cutBeforeTheSave()
        let further = [Self.doubt, Self.doubt + "-2"]
        for name in further {
            try files.write("[]", to: name)
            chmod(files[name].path, 0)
        }
        try FileManager.default.removeItem(at: files["meetings.json"])
        _ = try await files.open().commit(files.capture())
        chmod(files[Self.doubt].path, 0o644)
        try await files.open().start()
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        chmod(files[further[1]].path, 0o644)
        for _ in 0..<2 { try await files.open().start() }
        #expect(try files.names { $0.contains(".deleting.") }.count == 7)
        #expect(try files.names { $0.hasPrefix(Self.doubt) } == [Self.doubt])
    }

    @Test func aFailedSavePutsTheFilesBackAtOnce() async throws {
        let files = try seeded()
        let names = try files.names()
        let library = files.open()
        files.failures.refuse { $0 == "meetings.json" }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        #expect(try files.names() == names)
        #expect(try await library.recordings().count == 2)
    }

    @Test func aLeftoverNeverReplacesAFile() async throws {
        let files = try seeded()
        try files.write("older", to: ".meeting_\(id).opus.deleting.77")
        _ = try await files.open().start()
        #expect(try Data(contentsOf: files["meeting_\(id).opus"]) == TestLibrary.audio)
        #expect(files.exists(".meeting_\(id).opus.deleting.77"))
    }

    @Test(arguments: ["[]", "[1]", nil])
    func inDoubtLeftoversStayForGood(_ library: String?) async throws {
        let files = try TestLibrary()
        try files.write("audio", to: ".meeting_\(id).opus.deleting.77")
        if let library { try files.write(library, to: "meetings.json") }
        _ = try await files.open().commit(files.capture())
        // Also later, when the library is sound and has recordings again.
        _ = try await files.open().start()
        #expect(try files.text(".meeting_\(id).opus.deleting.77") == "audio")
    }
}

@Suite struct ScanTests {
    @Test func unlistedAudioIsImportedByTheDesktopRules() async throws {
        let files = try TestLibrary()
        for name in ["meeting_20260107_104555_1.opus", "recording_2026-07-13T12-00-00.opus", "meeting_20260108_090000.opus",
                     "meeting_20260109_090000.opus", ".meeting_20260101_000000.opus.copying", "x.recovering.opus", "y.temp.wav",
                     ".hidden.opus", "z.opus"] {
            try TestLibrary.audio.write(to: files[name])
        }
        try files.write("", to: "meeting_20260110_090000.opus")
        try FileManager.default.createSymbolicLink(at: files["meeting_20260111_090000.opus"], withDestinationURL: files["z.opus"])
        try FileManager.default.createDirectory(at: files["z.capture"], withIntermediateDirectories: true)
        try files.write(desktopTranscript, to: "meeting_20260108_090000.md")
        try files.write(TranscriptMarkdown.note(audioFileName: "a", stamp: "b", duration: 75, audioOnly: true), to: "meeting_20260109_090000.md")

        let library = files.open()
        let report = try await library.start()
        #expect(report.imported.map(\.rawValue).sorted() == [
            "20260107_104555_1", "20260108_090000", "20260109_090000", "20260713_120000",
        ])
        let byID = Dictionary(uniqueKeysWithValues: try await library.recordings().map { ($0.id.rawValue, $0) })
        #expect(byID["20260107_104555_1"]?.transcription == .pending)
        #expect(byID["20260108_090000"]?.transcription == .completed)
        #expect(byID["20260108_090000"]?.duration == 11)
        #expect(byID["20260109_090000"]?.audioOnly == true)
        #expect(byID["20260109_090000"]?.duration == 75)
        #expect(byID["20260713_120000"]?.title == "Recording 2026-07-13 14:00:00")
        #expect(files.exists("meeting_20260107_104555_1.md"))
        #expect(!files.exists(".meeting_20260101_000000.opus.copying"))
        #expect(files.exists("meeting_20260110_090000.opus") && files.exists("x.recovering.opus"))
        #expect(try await files.open().start().imported.isEmpty)
    }

    @Test func aTakenIDGetsTheNextNumber() async throws {
        let files = try TestLibrary()
        try files.seedDesktop([desktopRecord().replacingOccurrences(of: "meeting_20260302_101500.", with: "renamed.")])
        #expect(try await files.open().start().imported.map(\.rawValue) == ["20260302_101500_1"])
    }

    /// A copy that a commit has begun has its ID already, although no recording lists it.
    @Test func theIDOfAnUnfinishedCommitIsNotTaken() async throws {
        let files = try TestLibrary()
        let start = try #require(DesktopNaming(timeZone: { TestLibrary.zone }).parse("2026-07-13T12:00:00"))
        let capture = try files.capture(at: start)
        files.failures.cut(at: .audioInPlace)
        await #expect(throws: PowerCut.self) { try await files.open().commit(capture) }
        files.failures.cut(at: nil)
        try TestLibrary.audio.write(to: files["recording_2026-07-13T12-00-00.opus"])
        let library = files.open()
        #expect(try await library.start().imported.map(\.rawValue) == ["20260713_120000_1"])
        #expect(try await library.commit(capture).rawValue == "20260713_120000")
        #expect(try await files.open().start().imported.isEmpty)
        #expect(try await library.recordings().count == 2)
    }

    @Test func aFileKeepsTheIDInItsOwnName() async throws {
        let files = try TestLibrary()
        // Without a time in its name it gets the time of the scan, which the other file carries.
        for name in ["holiday.opus", "meeting_20261225_153000.opus"] { try TestLibrary.audio.write(to: files[name]) }
        let library = files.open()
        #expect(try await library.start().imported.map(\.rawValue).sorted() == ["20261225_153000", "20261225_153000_1"])
        #expect(try await library.audioURL(for: RecordingID("20261225_153000")).lastPathComponent == "meeting_20261225_153000.opus")
    }

    /// They would share one Markdown file where names ignore case.
    @Test func namesThatDifferOnlyInCaseAreOneRecording() async throws {
        let files = try TestLibrary()
        for name in ["foo.opus", "FOO.wav"] { try TestLibrary.audio.write(to: files[name]) }
        let library = files.open()
        let imported = try await library.start().imported
        #expect(imported.count == 1)
        #expect(try await library.audioURL(for: #require(imported.first)).lastPathComponent == "FOO.wav")
        #expect(try await files.open().start().imported.isEmpty)
    }

    @Test func lengthsAreReadFromTheAudio() async throws {
        let files = try TestLibrary()
        // One Ogg page with the Opus header, one last page at 3 s after the pre-skip of 312.
        func page(flags: UInt8, position: UInt64, body: [UInt8]) -> Data {
            Data("OggS".utf8) + Data([0, flags]) + withUnsafeBytes(of: position.littleEndian) { Data($0) }
                + Data([7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, UInt8(body.count)]) + Data(body)
        }
        let header = Array("OpusHead".utf8) + [1, 1, 0x38, 0x01, 0x80, 0xBB, 0, 0, 0, 0, 0]
        let opus = page(flags: 2, position: 0, body: header) + page(flags: 4, position: 144_312, body: [1, 2, 3])
        try opus.write(to: files["a.opus"])
        #expect(AudioProbe.duration(of: files["a.opus"]) == 3)
        try opus.dropLast().write(to: files["b.opus"])
        #expect(AudioProbe.duration(of: files["b.opus"]) == nil)
        var wav = Data("RIFF".utf8) + Data([0, 0, 0, 0]) + Data("WAVEfmt ".utf8)
        wav += Data([16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0])
        wav += Data("data".utf8) + Data([0, 0x77, 1, 0]) + Data(count: 96_000)
        try wav.write(to: files["c.wav"])
        #expect(AudioProbe.duration(of: files["c.wav"]) == 1)
        #expect(AudioProbe.duration(of: files["none.opus"]) == nil)
    }

    /// Without a limit a file of empty chunks costs a read for every eight bytes.
    @Test func onlyTheFirstThousandChunksOfAWaveFileAreRead() throws {
        let files = try TestLibrary()
        func wav(emptyChunks: Int) -> Data {
            var data = Data("RIFF".utf8) + Data([0, 0, 0, 0]) + Data("WAVEfmt ".utf8)
            data += Data([16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0])
            for _ in 0..<emptyChunks { data += Data("junk".utf8) + Data(count: 4) }
            return data + Data("data".utf8) + Data([0, 0x77, 1, 0]) + Data(count: 96_000)
        }
        try wav(emptyChunks: 998).write(to: files["a.wav"])
        #expect(AudioProbe.duration(of: files["a.wav"]) == 1)
        try wav(emptyChunks: 999).write(to: files["b.wav"])
        #expect(AudioProbe.duration(of: files["b.wav"]) == nil)
    }
}
