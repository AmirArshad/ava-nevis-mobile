import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// Files in the recordings folder that this app did not write, or cannot read right now.
@Suite struct FilesOfOthersTests {
    private static let stem = "meeting_20260302_101500"

    /// It has a transcript that cannot be read now. It waits, and nothing takes the transcript's place.
    @Test func audioWaitsWhileItsTranscriptCannotBeRead() async throws {
        let files = try TestLibrary()
        try TestLibrary.audio.write(to: files["\(Self.stem).opus"])
        try files.write(desktopTranscript, to: "\(Self.stem).md")
        chmod(files["\(Self.stem).md"].path, 0)
        defer { chmod(files["\(Self.stem).md"].path, 0o644) }

        let report = try await files.open().start()
        #expect(report.imported.isEmpty)
        #expect(report.problems.count == 1)
        chmod(files["\(Self.stem).md"].path, 0o644)
        #expect(try files.text("\(Self.stem).md") == desktopTranscript)

        let library = files.open()
        let id = try #require(try await library.start().imported.first)
        #expect(try await library.transcript(for: id)?.segments.count == 2)
    }

    /// The desktop's file systems take `MEETING_…` and `meeting_…` for one name.
    @Test func aNewRecordingTakesNoNameThatDiffersOnlyInCase() async throws {
        let files = try TestLibrary()
        let library = files.open()
        try await library.start()
        // Copied in while the app runs, so no list has it.
        let theirs = Data("OggS of somebody else".utf8)
        try theirs.write(to: files["MEETING_20261225_153000.opus"])
        try files.write(desktopTranscript, to: "MEETING_20261225_153000.md")
        #expect(try await library.commit(files.capture()) == RecordingID("20261225_153000_1"))
        #expect(try Data(contentsOf: files["MEETING_20261225_153000.opus"]) == theirs)
        #expect(try files.text("MEETING_20261225_153000.md") == desktopTranscript)
    }

    /// Windows has files from the year 1601. The nanoseconds of such a date fit in no number.
    @Test(arguments: [-11_644_473_600, 100_000_000_000]) func aDateFarOutsideIsNoCrash(_ seconds: Int) async throws {
        let files = try TestLibrary()
        try TestLibrary.audio.write(to: files["\(Self.stem).opus"])
        var times = [timeval(tv_sec: seconds, tv_usec: 0), timeval(tv_sec: seconds, tv_usec: 0)]
        #expect(utimes(files["\(Self.stem).opus"].path, &times) == 0)
        #expect(try await files.open().start().imported.count == 1)
    }
}
