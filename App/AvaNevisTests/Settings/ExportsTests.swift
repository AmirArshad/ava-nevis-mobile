import AVCore
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

@Suite struct ExportsFolderTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("ExportsTests-\(UUID().uuidString)")
    private var directories: AppDirectories { AppDirectories(root: root, exports: root.appendingPathComponent("Exports")) }
    private let files = FileManager.default

    private func write(_ name: String, in folder: URL, bytes: Int = 10_000) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: folder.appendingPathComponent(name))
    }

    @Test func deletingEmptiesTheFolderAndNothingElse() async throws {
        defer { directories.remove() }
        let storage = DeviceStorage(directories: directories, library: EmptyLibrary())
        #expect(await storage.exportedFiles() == ExportedFiles())
        try await storage.deleteExportedFiles()

        try write("Talk.md", in: directories.exports)
        try write("Talk.srt", in: directories.exports)
        // Sorted into a folder in the Files app.
        try write("Old.txt", in: directories.exports.appendingPathComponent("Archive"))
        try write("meeting_1.opus", in: directories.recordings)
        try write("piece", in: directories.captures)
        try files.createSymbolicLink(at: directories.exports.appendingPathComponent("link"), withDestinationURL: directories.recordings)

        let found = await storage.exportedFiles()
        #expect(found.count == 3)
        #expect(found.bytes >= 30_000)
        #expect(await storage.usage().exports == found.bytes)

        try await storage.deleteExportedFiles()
        #expect(await storage.exportedFiles() == ExportedFiles())
        #expect(try files.contentsOfDirectory(atPath: directories.exports.path).isEmpty, "the folder itself stays")
        #expect(files.fileExists(atPath: directories.recordings.appendingPathComponent("meeting_1.opus").path))
        #expect(files.fileExists(atPath: directories.captures.appendingPathComponent("piece").path))
    }

    @Test func aFolderThatLeadsElsewhereIsLeftAlone() async throws {
        defer { directories.remove() }
        try write("meeting_1.opus", in: directories.recordings)
        try files.createSymbolicLink(at: directories.exports, withDestinationURL: directories.recordings)
        await #expect(throws: (any Error).self) { try await DeviceStorage(directories: directories, library: EmptyLibrary()).deleteExportedFiles() }
        #expect(files.fileExists(atPath: directories.recordings.appendingPathComponent("meeting_1.opus").path))
    }

    @Test func theLibraryKeepsItsTranscriptAfterItsExportWasDeleted() async throws {
        defer { directories.remove() }
        let (library, id) = try await savedRecording(in: directories, request: nil)
        let run = EngineRun(
            engine: .parakeetV3, engineLabel: "Parakeet v3", model: "m", requestedCompute: "all",
            deviceModel: "iPhone18,2", osVersion: "26.0", appVersion: "1", completedAt: .now
        )
        let words = [TranscriptSegment(start: 0, end: 1, text: "Quince")]
        try await library.saveTranscript(Transcript(segments: words, language: "en", duration: 1, engineRun: run), for: id)
        let url = try await library.exportTranscript(id, as: .markdown)
        let storage = DeviceStorage(directories: directories, library: EmptyLibrary())
        #expect(await storage.exportedFiles().count == 1)
        try await storage.deleteExportedFiles()
        #expect(!files.fileExists(atPath: url.path))
        #expect(try await library.transcript(for: id) != nil)
        #expect(files.fileExists(atPath: try await library.audioURL(for: id).path))
        // And it can be exported again.
        #expect(files.fileExists(atPath: try await library.exportTranscript(id, as: .markdown).path))
    }
}

@Suite @MainActor struct ExportsModelTests {
    @Test func theQuestionSaysHowManyAndHowMuchAsOfNow() async {
        let storage = ScriptedStorage()
        let model = ExportsModel(storage: storage)
        #expect(!model.canDelete)
        await model.load()
        #expect(model.canDelete)
        // The Files app has removed one since.
        await storage.set(exports: ExportedFiles(count: 2, bytes: 2_000_000))
        await model.ask()
        #expect(model.isAsking)
        #expect(model.question.hasPrefix("This deletes 2 files (\(Int64(2_000_000).formatted(.byteCount(style: .file))))"))
        #expect(await storage.deletions == 0, "asking deletes nothing")
        await storage.set(exports: ExportedFiles(count: 1, bytes: 5))
        await model.ask()
        #expect(model.question.hasPrefix("This deletes 1 file ("))
        await model.delete()
        #expect(await storage.deletions == 1)
        #expect(model.files == ExportedFiles())
        #expect(!model.canDelete)
    }

    @Test func anEmptyFolderAsksNothing() async {
        let storage = ScriptedStorage()
        await storage.set(exports: ExportedFiles())
        let model = ExportsModel(storage: storage)
        await model.ask()
        #expect(!model.isAsking)
    }

    @Test func aFailureIsSaidAndCanBeTriedAgain() async {
        let storage = ScriptedStorage()
        await storage.set(exports: ExportedFiles(count: 2, bytes: 9), deletionFails: true)
        let model = ExportsModel(storage: storage)
        await model.ask()
        await model.delete()
        #expect(model.problem != nil)
        #expect(model.canDelete)
        await storage.set(exports: ExportedFiles(count: 2, bytes: 9))
        await model.ask()
        #expect(model.problem == nil)
        await model.delete()
        #expect(model.files == ExportedFiles())
    }
}
