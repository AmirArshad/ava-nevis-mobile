import AVCore
import Testing
@testable import AvaNevis

/// A model is in use while the queue prepares or runs a recording that asks for its engine.
@Suite @MainActor struct ModelInUseTests {
    private func services(_ library: LibraryDouble, _ transcription: TranscriptionDouble) -> AppServices {
        let base = SettingsScript().services
        return AppServices(
            recorder: base.recorder, library: library, transcription: transcription, models: base.models,
            audioDecoder: base.audioDecoder, directories: base.directories
        )
    }

    private func waiting(_ id: String, _ engine: EngineID) -> Recording {
        sample(id, request: TranscriptionRequest(engine: engine))
    }

    @Test func onlyAWorkingJobOfThisEngineCounts() async {
        let library = LibraryDouble([waiting("a", .parakeetV3), waiting("b", .appleSpeech), waiting("c", .parakeetV3)])
        let transcription = TranscriptionDouble()
        let services = services(library, transcription)
        await transcription.set(.waiting(.needsModelSetup), for: RecordingID("a"))
        #expect(await ModelSetupModel.isTranscribing(.parakeetV3, services: services) == false)
        #expect(await library.listReads == 0, "nothing works, so the library is not read")
        await transcription.set(.running(fraction: 0.5), for: RecordingID("b"))
        #expect(await ModelSetupModel.isTranscribing(.parakeetV3, services: services) == false)
        await transcription.set(.preparing, for: RecordingID("c"))
        let asked = await transcription.stateReads
        #expect(await ModelSetupModel.isTranscribing(.parakeetV3, services: services))
        #expect(await transcription.stateReads == asked + 1, "one question for all recordings")
    }

    @Test func aLanguagePackStaysWhileItTranscribes() async {
        func apple(_ id: String, _ language: String) -> Recording {
            sample(id, request: TranscriptionRequest(engine: .appleSpeech, language: language))
        }
        let library = LibraryDouble([apple("a", "en-GB"), apple("b", "ja-JP"), apple("c", "en-GB")])
        let transcription = TranscriptionDouble()
        let speech = ScriptedSpeech(.ready)
        let model = SpeechLanguageModel(speech: speech, deviceName: "iPhone", services: services(library, transcription))
        let watching = Task { await model.observe("en-GB") }
        defer { watching.cancel() }
        #expect(await eventually { model.state == .ready })

        await transcription.set(.running(fraction: 0.5), for: RecordingID("a"))
        await model.lookForWaiting()
        #expect(model.isWaitedFor, "another one waits")
        await model.perform(.release)
        #expect(await speech.releaseCalls == 0)
        #expect(model.notice == "Model is transcribing. Wait until it finishes to remove it.")

        // Only another language is being transcribed now.
        await library.set(items: [apple("b", "ja-JP")])
        await transcription.set(.waiting(.queued), for: RecordingID("a"))
        await transcription.set(.preparing, for: RecordingID("b"))
        await model.lookForWaiting()
        #expect(!model.isWaitedFor)
        await model.perform(.release)
        #expect(await speech.releaseCalls == 1)
    }

    @Test func anUnreadableLibraryBlocksOnlyWhileAJobWorks() async {
        let library = LibraryDouble()
        await library.set(failure: .writeFailed("scripted"))
        let transcription = TranscriptionDouble()
        let services = services(library, transcription)
        #expect(await ModelSetupModel.isTranscribing(.parakeetV3, services: services) == false)
        await transcription.set(.running(fraction: 0), for: RecordingID("a"))
        #expect(await ModelSetupModel.isTranscribing(.parakeetV3, services: services))
    }
}
