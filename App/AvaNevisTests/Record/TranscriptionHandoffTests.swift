import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite struct TranscriptionHandoffTests {
    private let id = RecordingID("a")
    private let queue = RecordingQueue()
    private let parakeet = TranscriptionRequest(engine: .parakeetV3, language: "de")

    private func run(_ saved: Recording?, options: RecordingOptions? = nil) async -> TranscriptionOutcome {
        await TranscriptionHandoff(library: LibraryDouble(saved.map { [$0] } ?? []), transcription: queue).run(id, options: options)
    }

    @Test func theSavedRecordingDecidesNotTheOptions() async {
        let outcome = await run(sample("a", request: parakeet), options: RecordingOptions(audioOnly: true))
        #expect(outcome == .queued(engine: "Parakeet v3", state: .waiting(.queued)))
        #expect(await queue.enqueued == [id])
        #expect(await queue.requests == [parakeet])
    }

    @Test func nothingIsQueuedWithoutAnEngineOrForAudioOnly() async {
        #expect(await run(sample("a"), options: RecordingOptions(transcription: parakeet)) == .noEngine)
        #expect(await run(sample("a", audioOnly: true, request: parakeet)) == .audioOnly)
        #expect(await queue.enqueued.isEmpty)
    }

    @Test func theOptionsHelpWhenTheRecordingCannotBeRead() async {
        #expect(await run(nil, options: RecordingOptions(audioOnly: true)) == .audioOnly)
        #expect(await run(nil, options: RecordingOptions()) == .noEngine)
        #expect(await queue.enqueued.isEmpty)
        #expect(await run(nil, options: RecordingOptions(transcription: parakeet)) == .queued(engine: "Parakeet v3", state: .waiting(.queued)))
        #expect(await queue.requests == [parakeet])
    }

    @Test func aTranscriptWithHandmadeChangesIsNeverReplacedFromHere() async {
        await queue.fail(.replacementNeedsAnswer(TranscriptHandwork(speakerNames: ["Sara"], textEdited: false, stamp: "s")))
        guard case .notQueued(let why) = await run(sample("a", request: parakeet)) else { Issue.record("something was queued"); return }
        #expect(why.contains("Kept the edited transcript."))
        #expect(await queue.enqueued.isEmpty)
    }

    @Test func withNeitherTheUserIsToldToTryAgain() async {
        guard case .notQueued(let why) = await run(nil) else { Issue.record("something was queued"); return }
        #expect(why.contains("History"))
        #expect(await queue.enqueued.isEmpty)
    }

    @Test(arguments: [
        (TranscriptionError.audioOnlyRecording, TranscriptionOutcome.audioOnly),
        (.engineUnavailable(.parakeetV3, .unsupportedLanguage), .notQueued("Parakeet v3 does not support the chosen language.")),
        (.engineUnavailable(.parakeetV3, .unsupportedDevice(reason: "Too old.")), .notQueued("Too old.")),
        (.engineUnavailable(.parakeetV3, .needsSetup), .notQueued("Parakeet v3 is not available.")),
        (.audioUnreadable("Damaged."), .notQueued("Damaged.")),
        (.cancelled, .notQueued("Transcription was cancelled.")),
    ])
    func everyRefusalHasAReason(_ error: TranscriptionError, _ outcome: TranscriptionOutcome) async {
        await queue.fail(error)
        #expect(await run(sample("a", request: parakeet)) == outcome)
        #expect(await queue.enqueued.isEmpty)
    }
}
