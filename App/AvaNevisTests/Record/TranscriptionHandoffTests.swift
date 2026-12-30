import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite struct TranscriptionHandoffTests {
    private let id = RecordingID("a")
    private let queue = RecordingQueue()
    private let parakeet = TranscriptionRequest(engine: .parakeetV3, language: "de")

    private func run(_ saved: Recording?, options: RecordingOptions? = nil) async -> TranscriptionOutcome {
        await TranscriptionHandoff(library: LibraryDouble(saved.map { [$0] } ?? []), transcription: queue).run(id, options: options, origin: .person)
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

    /// Chosen while the recording was being saved, or in Library since.
    @Test(arguments: [nil, TranscriptionRequest(engine: .unassigned, language: "ja"), TranscriptionRequest(engine: .parakeetV3, language: "de")])
    func whatTheQueueKnowsToBeNewerCounts(saved: TranscriptionRequest?) async {
        let french = TranscriptionRequest(engine: .parakeetV3, language: "fr")
        await queue.set(newest: french)
        #expect(await run(sample("a", request: saved)) == .queued(engine: "Parakeet v3", state: .waiting(.queued)))
        #expect(await queue.requests == [french])
        await queue.set(newest: TranscriptionRequest(engine: .unassigned, language: "zu"))
        #expect(await run(sample("a", request: saved)) == .noEngine)
        #expect(await queue.requests.count == 1)
    }

    @Test func thePlanBlamesNoLanguageThatMayBeTaken() async {
        let handoff = TranscriptionHandoff(library: LibraryDouble(), transcription: queue)
        let japanese = TranscriptionRequest(engine: .unassigned, language: "ja")
        #expect(await handoff.plan(for: japanese, table: EngineTable(apple: nil)) == .checkingLanguage)
        #expect(await handoff.plan(for: japanese, table: EngineTable(apple: [])) == .unsupportedLanguage("ja"))
        // Somebody wanted no engine.
        #expect(await handoff.plan(for: TranscriptionRequest(engine: .unassigned, language: "de"), table: EngineTable(apple: [])) == .noLanguage)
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
        #expect(why.contains("Library"))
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

    /// What Record and Import show below a saved recording.
    @MainActor @Test func aTranscriptWithoutWordsIsNotASuccess() async {
        final class Shown { var outcomes: [TranscriptionOutcome] = [] }
        let run = EngineRun(engine: .parakeetV3, engineLabel: "P", model: "m", requestedCompute: "all", deviceModel: "",
                            osVersion: "", appVersion: "", completedAt: .now)
        let spoken = TranscriptSegment(start: 0, end: 1, text: "Hello", speaker: nil)
        for (segments, expected) in [([], TranscriptionOutcome.noSpeech), ([spoken], .queued(engine: "Parakeet v3", state: .completed))] {
            let library = LibraryDouble([sample("a", request: parakeet)])
            await library.set(Transcript(segments: segments, language: nil, duration: 1, engineRun: run), for: id)
            let shown = Shown()
            await queue.set(.waiting(.queued))
            let watch = await TranscriptionHandoff(library: library, transcription: queue)
                .follow(id, options: nil, origin: .person) { shown.outcomes.append($0) }
            #expect(shown.outcomes == [.queued(engine: "Parakeet v3", state: .waiting(.queued))])
            queue.updates.send(.init(recordingID: RecordingID("b"), engine: .parakeetV3, state: .completed))
            await queue.set(.completed)
            queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: .completed))
            #expect(await eventually { shown.outcomes.last == expected })
            #expect(shown.outcomes.count == 2)
            watch?.cancel()
        }
    }

    /// Following ends with the transcript. A failure does not end it: the user can try again
    /// from Library while the notice is up.
    @MainActor @Test func followingEndsWhenTheJobHasCompleted() async throws {
        final class Shown { var outcomes: [TranscriptionOutcome] = [] }
        let shown = Shown()
        let watch = try #require(await TranscriptionHandoff(library: LibraryDouble([sample("a", request: parakeet)]), transcription: queue)
            .follow(id, options: nil, origin: .person) { shown.outcomes.append($0) })
        func send(_ state: TranscriptionJobState) async {
            await queue.set(state)
            queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: state))
        }
        let failed = TranscriptionJobState.failed(code: "X", message: "No.")
        await send(failed)
        #expect(await eventually { shown.outcomes.last == .queued(engine: "Parakeet v3", state: failed) })
        await send(.waiting(.queued))
        #expect(await eventually { shown.outcomes.count == 3 })
        await send(.completed)
        // It ends by itself: nothing cancels it.
        await watch.value
        #expect(shown.outcomes.last == .queued(engine: "Parakeet v3", state: .completed))
    }

    /// The end of an earlier job of the same recording can arrive after the new one is queued.
    @MainActor @Test func theCompletionOfAnEarlierJobEndsNothing() async throws {
        final class Shown { var outcomes: [TranscriptionOutcome] = [] }
        let shown = Shown()
        let watch = try #require(await TranscriptionHandoff(library: LibraryDouble([sample("a", request: parakeet)]), transcription: queue)
            .follow(id, options: nil, origin: .person) { shown.outcomes.append($0) })
        // The queue still says that the job waits.
        queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: .completed))
        let failed = TranscriptionJobState.failed(code: "X", message: "No.")
        await queue.set(failed)
        queue.updates.send(.init(recordingID: id, engine: .parakeetV3, state: failed))
        #expect(await eventually { shown.outcomes.count == 2 })
        #expect(shown.outcomes.last == .queued(engine: "Parakeet v3", state: failed))
        watch.cancel()
    }

    @MainActor @Test func aJobThatHasCompletedAlreadyIsNotFollowed() async {
        final class Shown { var outcomes: [TranscriptionOutcome] = [] }
        let shown = Shown()
        await queue.set(.completed)
        let watch = await TranscriptionHandoff(library: LibraryDouble([sample("a", request: parakeet)]), transcription: queue)
            .follow(id, options: nil, origin: .person) { shown.outcomes.append($0) }
        #expect(watch == nil)
        #expect(shown.outcomes == [.queued(engine: "Parakeet v3", state: .completed)])
    }
}
