import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

/// Records one second with the real recorder, encoder and library.
func savedRecording(
    in directories: AppDirectories, request: TranscriptionRequest?
) async throws -> (FileRecordingLibrary, RecordingID) {
    let library = FileRecordingLibrary(directories: directories)
    let source = SyntheticAudioSource()
    let recorder = CaptureRecorder(
        directories: directories, encoders: OpusFileEncoderFactory(), library: library, makeSource: { source }
    )
    _ = try await recorder.start(RecordingOptions(transcription: request))
    source.deliver(seconds: 1)
    return (library, try await recorder.stop().recordingID)
}

/// What a crash leaves behind: a copy of the captures of a running recording.
func abandonedCapture(in directories: AppDirectories, request: TranscriptionRequest?) async throws {
    let other = AppDirectories.temporary()
    defer { other.remove() }
    let source = SyntheticAudioSource()
    let recorder = CaptureRecorder(
        directories: other, encoders: OpusFileEncoderFactory(),
        library: FileRecordingLibrary(directories: other), makeSource: { source }
    )
    _ = try await recorder.start(RecordingOptions(transcription: request))
    source.deliver(seconds: 3)
    guard await eventually({ await recorder.status().capturedDuration >= 3 }) else {
        try? await recorder.discard()
        throw RecorderError.noAudio
    }
    try FileManager.default.createDirectory(at: directories.root, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: other.captures, to: directories.captures)
    try await recorder.discard()
}

@MainActor
@Suite(.timeLimit(.minutes(2))) struct RealRecorderTests {
    @Test func aRecordingFromStartToLibrary() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        let library = FileRecordingLibrary(directories: directories)
        let source = SyntheticAudioSource()
        var limits = CaptureConfiguration()
        // Live lasts this long after a delivery. Shorter, and a busy machine never sees it.
        limits.watchdogInterval = 1.5
        limits.tickInterval = 0.05
        let recorder = CaptureRecorder(
            directories: directories, encoders: OpusFileEncoderFactory(), library: library,
            makeSource: { source }, configuration: limits
        )
        let bench = RecordBench(engine: .parakeetV3, recorder: recorder, directories: directories, library: library)
        let model = bench.model
        await model.activate()
        let screen = LevelScreen(model)
        await model.startTapped()
        #expect(model.display.controls == .session)
        #expect(model.display.waveform == .noAudio, "open, but nothing has arrived")
        #expect(model.inputName == SyntheticAudioSource.defaultInput.name)

        source.deliver(seconds: 1)
        #expect(await eventually { model.display.waveform == .live && model.waveform[0] > 0 })

        // The source stalls: nothing is delivered.
        #expect(await eventually { model.display.line.text == "No audio arriving" })
        #expect(model.display.line.tone == .warning)
        #expect(model.display.waveform == .noAudio)

        source.deliver(seconds: 1)
        #expect(await eventually { model.display.waveform == .live })

        await model.togglePause()
        #expect(await eventually { model.display.waveform == .paused })
        await model.togglePause()
        source.deliver(seconds: 1)
        #expect(await eventually { model.display.waveform == .live })

        await model.stop()
        await screen.leave()
        let saved = try #require(bench.saved)
        #expect(saved.endReason == .stopped)
        #expect(abs(saved.duration - 3) < 0.05)
        #expect(await bench.queue.enqueued == [saved.id])
        let recordings = try await library.recordings()
        #expect(recordings.map(\.id) == [saved.id])
        #expect(FileManager.default.fileExists(atPath: try await library.audioURL(for: saved.id).path))
        #expect(await recorder.recoverableCaptures().isEmpty)
    }

    @Test func recoveryNeedsATapAndMarksTheRecordingAsEndedEarly() async throws {
        let directories = AppDirectories.temporary()
        defer { directories.remove() }
        try await abandonedCapture(in: directories, request: .init(engine: .parakeetV3))
        let library = FileRecordingLibrary(directories: directories)
        let recorder = CaptureRecorder(
            directories: directories, encoders: OpusFileEncoderFactory(), library: library,
            makeSource: { SyntheticAudioSource() }
        )
        let bench = RecordBench(recorder: recorder, directories: directories, library: library)
        let model = RecoveryModel(attention: NeedsAttentionModel(services: bench.services, device: "iPhone"))
        await model.load()
        let item = try #require(model.items.first)
        #expect(item.state == .idle)
        #expect(try await library.recordings().isEmpty)

        await model.recover(item.id)
        guard case .recovered(let recording) = model.notices.first?.outcome else {
            Issue.record("not saved: \(String(describing: model.items.first?.state))")
            return
        }
        #expect(recording.endReason == .recoveredAfterInterruption)
        #expect(try await library.recordings().first?.endReason == .recoveredAfterInterruption)
        #expect(await bench.queue.enqueued == [recording.recordingID], "with the engine chosen when it was recorded")
        #expect(await recorder.recoverableCaptures().isEmpty)
    }
}

@MainActor
@Suite struct RecoveryModelTests {
    private let capture = KeptCapture(RecoverableCapture(id: .init(), startedAt: .now, recoverableDuration: 90, audioOnly: false))

    private func make(others: [KeptCapture] = []) async -> (RecordBench, RecoveryModel) {
        let bench = RecordBench()
        await bench.recorder.leave([capture] + others)
        let model = RecoveryModel(attention: NeedsAttentionModel(services: bench.services, device: "iPhone"))
        await model.load()
        return (bench, model)
    }

    @Test func offeringAloneDoesNothing() async {
        let damaged = KeptCapture(id: .init(rawValue: "damaged"), condition: .noAudioFound, location: "captures/damaged.capture")
        let (bench, model) = await make(others: [damaged])
        #expect(model.items.map(\.capture) == [capture], "only what was never saved")
        #expect(model.otherCount == 1)
        #expect(model.items == model.attention.captures.filter { $0.id == capture.id }, "the same facts as in History")
        #expect(await bench.recorder.calls.isEmpty)
    }

    @Test func aFailedRecoveryIsShownAndStaysOffered() async {
        let (bench, model) = await make()
        await bench.recorder.answer(recover: .failure(.saveFailed("Disk.")))
        await model.recover(capture.id)
        guard case .failed(let message) = model.items.first?.state else { Issue.record("no failure shown"); return }
        #expect(message.title == "Recording not saved")
        #expect(message.detail.contains("Try again"))
        await bench.recorder.answer(recover: .success(.init(recordingID: .init("1"), duration: 90, endReason: .recoveredAfterInterruption)))
        await model.recover(capture.id)
        #expect(model.items.isEmpty)
        #expect(model.notices.map(\.recordingID) == [RecordingID("1")])
        await model.load()
        #expect(model.notices.count == 1 && !model.isFinished, "the result stays readable")
        #expect(model.attention.notices == model.notices, "History says the same")
    }

    @Test func discardRemovesTheRowAndQueuesNothing() async {
        let (bench, model) = await make()
        await model.discard(capture)
        #expect(model.isFinished)
        #expect(await bench.recorder.calls == ["discardRecoverable"])
        #expect(await bench.queue.enqueued.isEmpty)
        #expect(model.attention.notices.map(\.outcome) == [.deleted])
    }

    @Test func aFailedDiscardKeepsTheRow() async {
        let (bench, model) = await make()
        await bench.recorder.fail(commands: .saveFailed("Disk."))
        await model.discard(capture)
        guard case .failed(let message) = model.items.first?.state else { Issue.record("no failure shown"); return }
        #expect(message.title == "Nothing was deleted")
    }

    @Test func aRowThatWasSavedMeanwhileSaysSo() async {
        let (bench, model) = await make()
        await bench.recorder.settle(capture.id, .saved(.init("1")))
        await model.discard(capture)
        #expect(model.items.isEmpty && !model.isFinished)
        #expect(model.notices.map(\.outcome) == [.alreadySaved(.init("1"))])
        #expect(model.notices.first?.nothingWasDeleted == true)
        #expect(await bench.recorder.calls.isEmpty)
        // Not again in a sheet that is opened later.
        #expect(RecoveryModel(attention: model.attention).notices.isEmpty)
    }

    @Test func workStartedInHistoryIsBusyInTheSheet() async {
        let (bench, model) = await make()
        await bench.recorder.answer(recover: .success(.init(recordingID: .init("1"), duration: 90, endReason: .stopped)))
        await bench.recorder.holdWork()
        let work = Task { await model.attention.recover(capture.id) }
        #expect(await eventually { model.items.first?.state == .recovering })
        // A second tap, here, does nothing.
        await model.discard(capture)
        #expect(await eventually { await bench.recorder.isHolding })
        await bench.recorder.release()
        await work.value
        #expect(await bench.recorder.calls == ["recover"])
        #expect(model.notices.map(\.recordingID) == [RecordingID("1")])
    }
}
