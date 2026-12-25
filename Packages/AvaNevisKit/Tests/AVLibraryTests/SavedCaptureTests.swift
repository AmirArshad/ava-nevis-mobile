import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// The recording of a capture session, for the end of a recording. Asked through the
/// protocol, as the app does.
@Suite struct SavedCaptureTests {
    private let session = CaptureSessionID(rawValue: "session-1")

    private func files(_ files: TestLibrary) throws -> [String: Data] {
        let root = files.directories.root.path
        return Dictionary(uniqueKeysWithValues: try FileManager.default.subpathsOfDirectory(atPath: root).map {
            ($0, FileManager.default.contents(atPath: "\(root)/\($0)") ?? Data())
        })
    }

    @Test func itIsTheSameRecordingAsByItsID() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library: any RecordingLibrary = files.open()
        #expect(try await library.recording(savedFrom: session) == nil)
        let id = try await library.commit(files.capture())
        let other = try await library.commit(files.capture("session-2", at: TestLibrary.clock + 60, audioOnly: true))
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: id)
        try await library.markTranscriptionPending(id, request: TranscriptionRequest(engine: .appleSpeech, language: "en"))
        for (session, id) in [("session-1", id), ("session-2", other)] {
            let found = try #require(await library.recording(savedFrom: CaptureSessionID(rawValue: session)))
            #expect(found.id == id)
            #expect(try await library.recording(id) == found)
        }
        #expect(try await library.recording(savedFrom: CaptureSessionID(rawValue: "session")) == nil)
        #expect(try await library.recording(savedFrom: CaptureSessionID(rawValue: "")) == nil)
    }

    /// Also after a restore under another ID, because a newer recording has the old one.
    @Test func notWhileItIsDeletedAndAgainAfterARestore() async throws {
        let files = try TestLibrary()
        let library: any RecordingLibrary = files.open()
        let id = try await library.commit(files.capture())
        try await library.delete(id)
        #expect(try await library.recording(savedFrom: session) == nil)
        try files.seedDesktop([desktopRecord(id: id.rawValue)])
        let deleted = try #require(await library.recentlyDeleted().first).id
        let restored = try await library.restore(deleted)
        #expect(restored != id)
        let found = try #require(await library.recording(savedFrom: session))
        #expect(found.id == restored)
        #expect(try await library.recording(restored) == found)
        try await library.delete(restored)
        try await library.deletePermanently(#require(await library.recentlyDeleted().first).id)
        #expect(try await library.recording(savedFrom: session) == nil)
    }

    /// A commit that was cut off before its end, and a delete that was not finished: both are
    /// left as they are. `recordingID(forCapture:)` is what completes them.
    @Test func nothingIsSettledOrWritten() async throws {
        let files = try TestLibrary()
        let library = files.open()
        files.failures.cut(at: .metadataSaved)
        let capture = try files.capture()
        await #expect(throws: PowerCut.self) { try await library.commit(capture) }
        files.failures.cut(at: nil)
        let listed = try #require(await library.recordings().first)
        _ = try await library.commit(files.capture("session-2"))
        // The audio of the first is in an entry that nothing has settled yet.
        files.failures.cut(at: .fileMoved(2))
        await #expect(throws: PowerCut.self) { try await library.delete(listed.id) }
        files.failures.cut(at: nil)

        let before = try self.files(files)
        let found = try #require(await library.recording(savedFrom: session))
        #expect(found.id == listed.id && found.audioByteCount == nil)
        #expect(try await library.recording(listed.id) == found)
        #expect(try self.files(files) == before)
        #expect(try files.names { $0.hasPrefix(CommitIntent.prefix) }.count == 1)
        #expect(try await library.recordingID(forCapture: session) == .saved(listed.id))
        #expect(try await library.recording(savedFrom: session)?.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try files.names { $0.hasPrefix(CommitIntent.prefix) }.isEmpty)
    }
}
