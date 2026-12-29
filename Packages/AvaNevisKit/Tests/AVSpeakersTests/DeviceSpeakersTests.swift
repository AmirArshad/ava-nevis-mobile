import AVCore
import AVEncoding
@testable import AVSpeakers
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct DeviceSpeakersTests {
    private let id = RecordingID("one"), other = RecordingID("two")
    private let engine = StandInEngine(), library = StandInLibrary(), gate = HeavyWorkGate()
    private let service: DeviceSpeakers

    init() {
        service = DeviceSpeakers(library: library, gate: gate, engine: engine, device: SummaryDevice(model: "m", name: "iPhone", osVersion: "", appVersion: ""))
    }

    private func reaches(_ state: SpeakerJobState?) async {
        await eventually("The job is not \(String(describing: state))") { await service.jobState(for: id) == state }
    }

    @Test func findsAndSaves() async throws {
        var updates = await service.jobUpdates().makeAsyncIterator()
        await service.start(id, SpeakerRequest(speakers: 3))
        await reaches(nil)
        let found = try #require(await library.saved.first)
        #expect(found.turns.count == 2 && found.sourceHash == "sha256:1" && found.facts.requestedSpeakers == 3 && found.facts.modelRevision == "rev")
        #expect(await engine.asked == [3])
        #expect(await engine.phrases == [[1..<2]])
        #expect(await gate.holder == nil)
        var seen: [SpeakerJobState?] = []
        while seen.last != .completed { seen.append(await updates.next()?.state) }
        #expect(seen.filter { $0 != .running(fraction: 0.42) } == [.preparing, .saving, .completed])
    }

    @Test func aCancelSavesNothingAndFreesTheDevice() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.cancel(id)
        #expect(await service.jobState(for: id) == nil)
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.running == 0)
        #expect(await library.saved.isEmpty)
    }

    // MARK: Waiting

    @Test(arguments: [("transcription", SpeakerWaitReason.transcription), ("summary", .summary)])
    func waitsForOtherWork(_ owner: String, _ reason: SpeakerWaitReason) async throws {
        let lease = try await gate.acquire(owner: owner)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(reason))
        #expect(await engine.asked.isEmpty)
        await gate.release(lease)
        await reaches(nil)
        #expect(await library.saved.count == 1)
    }

    @Test func oneAfterTheOther() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.start(other, SpeakerRequest())
        await eventually("The second does not wait") { await service.jobState(for: other) == .waiting(.speakers) }
        await service.cancel(other)
        await engine.hold(false)
        await reaches(nil)
        #expect(await engine.asked.count == 1)
        await eventually("The gate stays taken") { await gate.holder == nil }
    }

    @Test func aRecordingGoesFirstAndTheWorkBeginsAgainAfterwards() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.setRecording(true)
        await reaches(.waiting(.recording))
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.running == 0)
        await engine.hold(false)
        await service.setRecording(false)
        await reaches(nil)
        #expect(await engine.asked.count == 2)
        #expect(await library.saved.count == 1)
    }

    @Test func offScreenItStopsAndBeginsAgain() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await service.setAppActive(false)
        await reaches(.waiting(.appNotActive))
        await eventually("The gate stays taken") { await gate.holder == nil }
        await engine.hold(false)
        await service.setAppActive(true)
        await reaches(nil)
        #expect(await library.saved.count == 1)
    }

    @Test func aCancelWhileItWaitsEndsIt() async {
        await service.setRecording(true)
        await service.start(id, SpeakerRequest())
        await reaches(.waiting(.recording))
        await service.cancel(id)
        await service.setRecording(false)
        #expect(await service.jobState(for: id) == nil)
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.asked.isEmpty)
    }

    // MARK: By itself

    @Test func startsByItselfOnlyWhenSetUpAndOnlyOnce() async {
        await engine.set(ready: false)
        await service.transcriptWasSaved(for: id)
        #expect(await service.jobState(for: id) == nil)
        await engine.set(ready: true)
        await service.transcriptWasSaved(for: id)
        await eventually("Nothing was saved") { await library.saved.count == 1 }
        await reaches(nil)
        await service.transcriptWasSaved(for: id)
        #expect(await service.jobState(for: id) == nil)
        #expect(await engine.asked.count == 1)
    }

    @Test func switchedOffOnlyATapStartsIt() async {
        await service.setAutomatic(false)
        await service.transcriptWasSaved(for: id)
        #expect(await service.jobState(for: id) == nil)
        #expect(await engine.asked.isEmpty)
        await service.start(id, SpeakerRequest())
        await eventually("The tap found nothing") { await library.saved.count == 1 }
    }

    @Test func switchedOnAgainItStartsByItself() async {
        await service.setAutomatic(false)
        await service.setAutomatic(true)
        await service.transcriptWasSaved(for: id)
        await eventually("Nothing was saved") { await library.saved.count == 1 }
    }

    @Test func switchingOffDropsWhatWaitsUnaskedAndNothingElse() async {
        await service.setRecording(true)
        await service.transcriptWasSaved(for: id)
        await service.start(other, SpeakerRequest())
        await reaches(.waiting(.recording))
        await service.setAutomatic(false)
        #expect(await service.jobState(for: id) == nil)
        #expect(await service.jobState(for: other) == .waiting(.recording))
        await service.setRecording(false)
        await eventually("What was asked for is not done") { await library.saved.count == 1 }
        #expect(await engine.asked.count == 1)
    }

    @Test func switchingOffLetsTheRunningOneFinish() async {
        await engine.hold(true)
        await service.transcriptWasSaved(for: id)
        await reaches(.running(fraction: 0.42))
        await service.setAutomatic(false)
        await engine.hold(false)
        await eventually("Nothing was saved") { await library.saved.count == 1 }
    }

    @Test func aTranscriptThatGoesAwayIsNoNewsForWorkNobodyAskedFor() async {
        await library.refuseSource(SpeakerSaveError.transcriptChanged)
        await service.transcriptWasSaved(for: id)
        await eventually("The gate stays taken") { await gate.holder == nil }
        await reaches(nil)
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.transcriptChanged))
        await service.cancel(id)
        #expect(await service.jobState(for: id) == nil)
    }

    // MARK: Changes and failures

    @Test func aNewTranscriptMeanwhileIsWorkedOnInstead() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await library.set(hash: "sha256:2")
        await engine.hold(false)
        await eventually("Nothing was saved") { await library.saved.map(\.sourceHash) == ["sha256:2"] }
    }

    /// Twice and no more, or a transcript that is changed again and again keeps the engine busy.
    @Test(arguments: [false, true]) func everNewTranscriptsEndIt(_ isAutomatic: Bool) async {
        await library.changeAtSaves(5)
        if isAutomatic { await service.transcriptWasSaved(for: id) } else { await service.start(id, SpeakerRequest()) }
        // Nobody asked for the other one, so it ends without a word.
        await eventually("It did not run") { await !engine.asked.isEmpty }
        await reaches(isAutomatic ? nil : .failed(.transcriptChanged))
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await engine.asked.count == 2)
        #expect(await library.saved.isEmpty)
    }

    @Test func theSecondRunCanBeCancelled() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest())
        await reaches(.running(fraction: 0.42))
        await library.changeAtSaves(1)
        await engine.hold(false, thenHoldAfter: 1)
        await eventually("It does not run again") { await engine.asked.count == 2 }
        await service.cancel(id)
        #expect(await service.jobState(for: id) == nil)
        await eventually("The gate stays taken") { await gate.holder == nil }
        #expect(await library.saved.isEmpty)
    }

    @Test func anAnswerAboutNamesCountsForItsTranscriptOnly() async {
        await engine.hold(true)
        await service.start(id, SpeakerRequest(replacement: ReplacementAnswer(choice: .replace, stamp: "s")))
        await reaches(.running(fraction: 0.42))
        await library.set(hash: "sha256:2")
        await engine.hold(false)
        await reaches(.failed(.transcriptChanged))
        #expect(await library.saved.isEmpty)
    }

    @Test func failuresAreSaidInWords() async {
        for (error, failure) in [
            (SpeakerEngineError.notInstalled as any Error, SpeakerFailure.needsSetup),
            (SpeakerEngineError.failed("It stopped."), .engine("It stopped.")),
            (CocoaError(.coderInvalidValue), .engine(ErrorReason.text(CocoaError(.coderInvalidValue)))),
        ] {
            await engine.fail(error)
            await service.start(id, SpeakerRequest())
            await reaches(.failed(failure))
        }
        await engine.fail(nil)
        await library.refuse(LibraryError.replacementNotAnswered(id))
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.transcriptChanged))
        await library.refuse(LibraryError.writeFailed("The disk is full."))
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.storage("The disk is full.")))
        await library.refuseSource(SpeakerSaveError.notLabelable)
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.notLabelable))
        await engine.set(ready: false)
        await library.refuseSource(nil)
        await service.start(id, SpeakerRequest())
        await reaches(.failed(.needsSetup))
        #expect(await gate.holder == nil)
    }
}

/// What stands between the app and FluidAudio, without its models.
@Suite struct SpeakerEngineTests {
    /// A folder that does not load is not deleted, and nothing is fetched in its place.
    @Test func aBrokenFolderStaysAsItIsAndNothingIsDownloaded() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "speakers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: SpeakerEngineError.missingFile("Segmentation.mlmodelc")) { try SpeakerRuntime(folder: folder) }
        #expect(SpeakerRuntime.isOffline)
        for name in SpeakerRuntime.requiredFiles { try Data("broken".utf8).write(to: folder.appending(path: name)) }
        #expect(throws: (any Error).self) { try SpeakerRuntime(folder: folder) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == SpeakerRuntime.requiredFiles.sorted())
    }

    @Test func damagedParametersAreRefused() {
        for text in ["", "{}", #"{"tensors": {"psi": {"data_base64": "AAAA"}}}"#] {
            #expect(throws: SpeakerEngineError.damagedParameters) { try SpeakerRuntime.variances(Data(text.utf8)) }
        }
    }

    /// Two readers at different places get the same samples as one from start to end.
    @Test func samplesAreReadInPiecesFromTwoPlaces() throws {
        final class Ramp: AudioFileReader {
            let format = PCMFormat(sampleRate: 16_000, channels: 1), frameCount: Int64 = 16_000 * 200
            var position: Int64 = 0
            func seek(toFrame frame: Int64) { position = frame }
            func read(maxFrames: Int) -> [Int16] {
                let end = min(frameCount, position + Int64(maxFrames))
                defer { position = end }
                return (position..<end).map { Int16($0 / 1_600) }
            }
            func close() {}
        }
        let samples = try SpeechSamples(Ramp())
        #expect(samples.sampleCount == 3_200_000)
        func copy(_ offset: Int, _ count: Int) throws -> [Float] {
            try [Float](unsafeUninitializedCapacity: count) { buffer, filled in
                try samples.copySamples(into: buffer.baseAddress!, offset: offset, count: count)
                filled = count
            }
        }
        for start in stride(from: 0, to: 3_000_000, by: 370_000) {
            for offset in [start + 150_000, start] {
                let read = try copy(offset, 160_000)
                // Away from the steps of the ramp, where the filter rings.
                for index in stride(from: 800, to: 160_000, by: 1_600) {
                    let place = (offset + index) / 1_600 * 1_600 + 800 - offset
                    guard place < read.count, offset + place < samples.sampleCount else { continue }
                    #expect(abs(read[place] - Float((offset + place) / 1_600) / 32_768) < 0.000_05)
                }
            }
        }
        #expect(try copy(3_200_000 - 10, 100).suffix(90).allSatisfy { $0 == 0 })
    }

    @Test func readingFailsOnceCancelled() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var sample: Float = 0
            try SpeechSamples(Empty()).copySamples(into: &sample, offset: 0, count: 1)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private final class Empty: AudioFileReader {
        let format = PCMFormat(sampleRate: 48_000, channels: 1), frameCount: Int64 = 0
        func seek(toFrame frame: Int64) {}
        func read(maxFrames: Int) -> [Int16] { [] }
        func close() {}
    }
}
