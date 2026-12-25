import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

/// "Needs attention" on the real recorder and the real library, in temporary folders.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct RealAttentionTests {
    @MainActor private struct Real {
        let directories: AppDirectories
        let library: FileRecordingLibrary
        let recorder: CaptureRecorder
        let bench: RecordBench
        let model: NeedsAttentionModel

        init(_ directories: AppDirectories) {
            self.directories = directories
            library = FileRecordingLibrary(directories: directories)
            recorder = CaptureRecorder(
                directories: directories, encoders: OpusFileEncoderFactory(), library: library, makeSource: { SyntheticAudioSource() }
            )
            bench = RecordBench(recorder: recorder, directories: directories, library: library)
            model = NeedsAttentionModel(services: bench.services, device: "iPhone") { _ in }
        }

        var notices: [String] { model.notices.map { AttentionWording.text(for: $0) } }
    }

    /// With a capture of three seconds that was cut off.
    private func cutOff(in directories: AppDirectories, request: TranscriptionRequest? = nil) async throws -> (Real, KeptCapture) {
        try await abandonedCapture(in: directories, request: request)
        let real = Real(directories)
        await real.model.load()
        return (real, try #require(real.model.captures.first?.capture))
    }

    @Test func aCutOffCaptureIsTheSameInTheSectionAndTheSheet() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (real, capture) = try await cutOff(in: directories)
        #expect(capture.condition == .cutOff)
        #expect(abs((capture.audioDuration ?? 0) - 3) < 0.05)
        #expect(real.model.count == 1)
        #expect(AttentionWording.entry(for: capture, device: "iPhone").actions == [.recover, .saveRawAudio, .deleteCapture])
        let sheet = RecoveryModel(attention: real.model)
        await sheet.load()
        #expect(sheet.items.map(\.capture) == [capture])
        #expect(sheet.otherCount == 0)
    }

    @Test func theRawCopyIsAWaveFileAndTheCaptureStays() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (real, capture) = try await cutOff(in: directories)
        let root = directories.root.appending(path: "Sharing", directoryHint: .isDirectory)
        let raw = RawAudioModel(attention: real.model, capture: capture, temporaryRoot: root)
        await raw.prepare()
        guard case .ready(let export) = raw.phase else { Issue.record("no file: \(raw.phase)"); return }
        #expect(export.unreadablePieces == 0)
        #expect(export.file.pathExtension == "wav")
        let reader = try AudioFileDecoder().openReader(for: export.file)
        #expect(abs(Double(reader.frameCount) / 48_000 - 3) < 0.05)
        reader.close()
        #expect(real.model.captures == [KeptCaptureItem(capture: capture)])
        #expect(real.model.notices.isEmpty)
        raw.close()
        #expect(!FileManager.default.fileExists(atPath: export.file.path))
    }

    @Test func recoveringPutsItInHistory() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (real, capture) = try await cutOff(in: directories, request: .init(engine: .parakeetV3))
        await real.model.recover(capture.id)
        #expect(real.model.count == 0)
        #expect(real.notices == ["Recovered. It is in History now, marked as ended early."])
        let recordings = try await real.library.recordings()
        #expect(recordings.map(\.id) == [real.model.notices.first?.recordingID])
        #expect(await real.bench.queue.enqueued == recordings.map(\.id))
        await real.model.load()
        #expect(real.notices.count == 1)
    }

    @Test func deletingLeavesNothing() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (real, capture) = try await cutOff(in: directories)
        await real.model.delete(capture)
        #expect(real.model.count == 0)
        #expect(real.notices == ["Deleted for good."])
        #expect(!FileManager.default.fileExists(atPath: directories.root.appending(path: capture.location).path))
        #expect(try await real.library.recordings().isEmpty)
        #expect(try await real.library.recentlyDeleted().isEmpty)
    }

    /// Saved by the recorder without this model, as another window's sheet could.
    @Test func aCaptureSavedMeanwhileIsNotDeleted() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (real, capture) = try await cutOff(in: directories)
        let saved = try await real.recorder.recover(capture.id)
        await real.model.delete(capture)
        #expect(real.notices == ["Nothing was deleted. Already saved: this capture is in History as a recording."])
        #expect(real.model.notices.first?.recordingID == saved.recordingID)
        #expect(try await real.library.recordings().map(\.id) == [saved.recordingID])
    }

    @Test func aDamagedCaptureThatTurnsOutToHoldAudioIsNotDeleted() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        try await abandonedCapture(in: directories, request: nil)
        let folder = try #require(try FileManager.default.contentsOfDirectory(at: directories.captures, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "capture" })
        let manifest = folder.appending(path: "manifest.json")
        #expect(chmod(manifest.path, 0) == 0)
        let real = Real(directories)
        await real.model.load()
        let unreadable = try #require(real.model.captures.first?.capture)
        #expect(unreadable.condition == .unreadable)
        chmod(manifest.path, 0o644)
        await real.model.delete(unreadable)
        #expect(real.model.captures.first?.capture.condition == .cutOff)
        guard case .failed(let message) = real.model.captures.first?.state else { Issue.record("no reason"); return }
        #expect(message.title == "Nothing was deleted" && message.detail.contains("Audio was found"))
    }

    @Test func anUnreadableDeletedRecordingCanBeRemovedAnyway() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (_, id) = try await savedRecording(in: directories, request: nil)
        let real = Real(directories)
        try await real.library.delete(id)
        let entry = try #require(await real.library.recentlyDeleted().first).id
        let folder = directories.recentlyDeleted.appending(path: entry.rawValue)
        try Data("[1".utf8).write(to: folder.appending(path: ".entry.json"))
        await real.model.load()
        let unreadable = try #require(real.model.findings.first?.unreadable)
        #expect(unreadable.id == entry && (unreadable.byteCount ?? 0) > 0)
        #expect(real.model.count == 1)
        let screen = RecentlyDeletedModel(library: real.library, transcription: real.bench.queue)
        await screen.load()
        #expect(screen.unreadable == [unreadable] && screen.entries.isEmpty)

        await real.model.removeUnreadable(unreadable)
        #expect(real.model.count == 0)
        #expect(real.notices == ["Removed for good."])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func aMissingAudioFileIsFoundAndCanComeBack() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let (_, id) = try await savedRecording(in: directories, request: nil)
        let real = Real(directories)
        let audio = try await real.library.audioURL(for: id)
        let aside = directories.root.appending(path: "aside")
        try FileManager.default.moveItem(at: audio, to: aside)
        await real.model.load()
        guard case .audioMissing(let recording) = real.model.findings.first?.item else { Issue.record("not reported"); return }
        #expect(recording.id == id)
        try FileManager.default.moveItem(at: aside, to: audio)
        await real.model.checkAgain()
        #expect(real.notices == ["The audio file is back."])
        #expect(real.model.count == 0)
    }

    /// Looking makes no copy of a list that was damaged just now, the next use does. It stays
    /// one item, and nothing is said to have been settled.
    @Test func newDamageToTheListHasNoCopyUntilTheLibraryIsUsed() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        _ = try await savedRecording(in: directories, request: nil)
        let real = Real(directories)
        await real.model.load()
        #expect(real.model.count == 0)
        try Data("[{".utf8).write(to: directories.recordings.appending(path: "meetings.json"))
        await real.model.checkAgain()
        guard case .listDamaged(_, nil, _) = real.model.findings.first?.item else { Issue.record("\(real.model.findings)"); return }
        _ = try? await real.library.recordings()
        await real.model.checkAgain()
        guard case .listDamaged(_, .some, _) = real.model.findings.first?.item else { Issue.record("\(real.model.findings)"); return }
        #expect(real.model.count == 1)
        #expect(real.model.notices.isEmpty)
    }
}
