import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

// The review of the app side of "Needs attention". A failing test here is a finding.

/// Holds the recorder just before it writes the raw audio.
private final class Gate: FreeStorageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var isArmed = false
    private var isReached = false
    private let opened = DispatchSemaphore(value: 0)
    var wasReached: Bool { lock.withLock { isReached } }
    func arm() { lock.withLock { isArmed = true } }
    func open() { opened.signal() }
    func freeBytes(at url: URL) -> Int64? {
        let holds = lock.withLock {
            defer { isArmed = false }
            if isArmed { isReached = true }
            return isArmed
        }
        if holds { opened.wait() }
        return nil
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2))) struct NeedsAttentionAppReviewTests {
    private func open(_ directories: AppDirectories, storage: any FreeStorageProvider = VolumeFreeStorage()) -> (NeedsAttentionModel, CaptureRecorder) {
        let library = FileRecordingLibrary(directories: directories)
        let recorder = CaptureRecorder(
            directories: directories, encoders: OpusFileEncoderFactory(), library: library, makeSource: { SyntheticAudioSource() }, storage: storage
        )
        let bench = RecordBench(recorder: recorder, directories: directories, library: library)
        return (NeedsAttentionModel(services: bench.services, device: "iPhone") { _ in }, recorder)
    }

    /// "Try again" runs in a task that nothing cancels. The sheet is closed before the
    /// recorder has begun to write.
    @Test func closingBeforeTheRawAudioIsWrittenLeavesNoCopy() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        try await abandonedCapture(in: directories, request: nil)
        let gate = Gate()
        let (model, _) = open(directories, storage: gate)
        await model.load()
        let capture = try #require(model.captures.first?.capture)
        let root = directories.root.appending(path: "Sharing", directoryHint: .isDirectory)
        let raw = RawAudioModel(attention: model, capture: capture, temporaryRoot: root)
        gate.arm()
        let work = Task { await raw.prepare() }
        #expect(await eventually { gate.wasReached })
        raw.close()
        gate.open()
        await work.value
        let left = (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []
        #expect(left.isEmpty, "\(left)")
        #expect(model.captures.map(\.capture) == [capture])
    }

    /// Two questions about one capture, in two windows or in the sheet and the section.
    @Test(arguments: [true, false]) func theSecondAnswerToTheSameQuestionDoesNothing(_ recovers: Bool) async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        try await abandonedCapture(in: directories, request: nil)
        let (model, _) = open(directories)
        await model.load()
        let asked = try #require(model.captures.first?.capture)
        let sheet = RecoveryModel(attention: model)
        // The first of the two takes it, and the answer to the open question comes meanwhile.
        let first = Task { if recovers { await model.recover(asked.id) } else { await model.delete(asked) } }
        #expect(await eventually { model.captures.first?.state != .idle })
        await sheet.discard(asked)
        await first.value
        await sheet.discard(asked)
        #expect(model.captures.isEmpty)
        #expect(model.notices.map { AttentionWording.text(for: $0) }
            == [recovers ? "Recovered. It is in History now, marked as ended early." : "Deleted for good."])
        #expect(try await FileRecordingLibrary(directories: directories).recordings().count == (recovers ? 1 : 0))
    }

    /// Other parts of the app ask the recorder for its list too. That must not count as
    /// having shown the audio to the user.
    @Test func audioFoundByAnotherPartOfTheAppIsNotDeleted() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        try await abandonedCapture(in: directories, request: nil)
        let folder = try #require(try FileManager.default.contentsOfDirectory(at: directories.captures, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "capture" })
        let manifest = folder.appending(path: "manifest.json").path
        chmod(manifest, 0)
        let (model, recorder) = open(directories)
        await model.load()
        let asked = try #require(model.captures.first?.capture)
        #expect(asked.condition == .unreadable)
        chmod(manifest, 0o644)
        _ = await recorder.recoverableCaptures()
        await model.load()
        await model.delete(asked)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(model.captures.first?.capture.condition == .cutOff)
    }

    /// The step at launch, on a folder with links in it.
    @Test func removingOldSharingFilesStaysInItsFolder() throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let root = directories.root.appending(path: "Sharing", directoryHint: .isDirectory)
        let other = directories.root.appending(path: "other", directoryHint: .isDirectory)
        for folder in [root, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data([1]).write(to: other.appending(path: "keep"))
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        ShareModel.removeLeftovers(in: root, olderThan: -60)
        #expect(FileManager.default.fileExists(atPath: other.appending(path: "keep").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
