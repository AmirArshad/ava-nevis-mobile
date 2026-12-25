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
        #expect(try files.hidden().count == 7)
        files.failures.cut(at: nil)
        #expect(try await files.open().recordings().count == 1)
        #expect(try files.hidden().isEmpty)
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
}
