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
