import AVCore
import AVModels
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
        let model = SpeechLanguageModel(
            speech: speech, deviceName: "iPhone", services: services(library, transcription), preferences: SettingsScript().preferences
        )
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

    /// The recording being made, one just stopped, and one that waits for the system's list.
    @Test(arguments: ["live", "audio only", "late", "unassigned", "nothing"]) func aLanguagePackIsWaitedForBeforeARecordingIsSaved(_ what: String) async {
        let english = TranscriptionRequest(engine: .appleSpeech, language: "en-US")
        let library = LibraryDouble([sample("b", request: TranscriptionRequest(engine: .appleSpeech, language: "ja-JP"))])
        var status = RecorderStatus.idle
        if what == "live" || what == "audio only" {
            status = RecorderStatus(phase: .paused, sessionID: CaptureSessionID(), audioArriving: false, audioOnly: what == "audio only")
            status.transcription = english
        }
        let script = SettingsScript(recorder: status) { $0.systemLanguages = ["ja-JP", "en-US"] }
        if what == "late" { script.preferences.lateLanguages = ["session": TranscriptionRequest(engine: .unassigned, language: "ja-JP")] }
        if what == "unassigned" { await library.set(items: [sample("b", request: TranscriptionRequest(engine: .unassigned, language: "ja-JP"))]) }
        let language = what == "late" || what == "unassigned" ? "ja-JP" : "en-US"
        if what == "late" { await library.set(items: []) }
        let services = AppServices(
            recorder: script.services.recorder, library: library, transcription: TranscriptionDouble(), models: script.models,
            audioDecoder: script.services.audioDecoder, directories: script.services.directories
        )
        let model = SpeechLanguageModel(speech: ScriptedSpeech(.ready), deviceName: "iPhone", services: services, preferences: script.preferences)
        let watching = Task { await model.observe(language) }
        defer { watching.cancel() }
        #expect(await eventually { model.state == .ready })
        await model.lookForWaiting()
        #expect(model.isWaitedFor == ["live", "late", "unassigned"].contains(what))
        // Also when the saved ones cannot be read.
        if what == "live" || what == "late" {
            await library.set(failure: .writeFailed("scripted"))
            await model.lookForWaiting()
            #expect(model.isWaitedFor)
        }
    }

    // MARK: Speakers and summaries

    private func services(speakers: SpeakerJobState? = nil, summary: SummaryJobState? = nil, models: ScriptedModelStore? = nil) async -> AppServices {
        let base = SettingsScript().services
        // Such a job is known without the library, which cannot be read here.
        let library = LibraryDouble()
        await library.set(failure: .writeFailed("scripted"))
        return AppServices(
            recorder: base.recorder, library: library, transcription: TranscriptionDouble(), models: models ?? base.models,
            audioDecoder: base.audioDecoder, directories: base.directories,
            summaryService: Summaries(states: summary.map { [RecordingID("a"): .failed(.busy), RecordingID("b"): $0] } ?? [:]),
            speakerService: Speakers(states: speakers.map { [RecordingID("a"): .failed(.needsSetup), RecordingID("b"): $0] } ?? [:])
        )
    }

    @Test func aSpeakerModelIsInUseWhileAJobWorks() async {
        for state in [SpeakerJobState.preparing, .running(fraction: 0.5)] {
            #expect(await ModelSetupModel.isFindingSpeakers(services: services(speakers: state)))
        }
        for state in [nil, SpeakerJobState.waiting(.recording), .completed] {
            #expect(await !ModelSetupModel.isFindingSpeakers(services: services(speakers: state)))
        }
        #expect(await !ModelSetupModel.isFindingSpeakers(services: services(summary: .preparing)))
    }

    @Test func aSummaryModelIsInUseWhileAJobWorks() async {
        for state in [SummaryJobState.preparing, .running(piece: 1, of: 2), .saving] {
            #expect(await ModelSetupModel.isSummarising(services: services(summary: state)))
        }
        for state in [nil, SummaryJobState.waiting(.deviceTooHot), .completed] {
            #expect(await !ModelSetupModel.isSummarising(services: services(summary: state)))
        }
        #expect(await !ModelSetupModel.isSummarising(services: services(speakers: .preparing)))
    }

    /// Through the page's own buttons.
    @Test(arguments: [ModelCatalogue.speakers, ModelCatalogue.speakersNemotron, ModelCatalogue.summaryGemma])
    func aModelInUseIsNeitherCheckedNorRemoved(_ id: ModelID) async {
        let script = SettingsScript(models: ScriptedModelStore(.ready))
        let services = await services(speakers: .preparing, summary: .preparing, models: script.models)
        let model = ModelSetupModel(model: id, services: services, dependencies: script.dependencies, preferences: script.preferences)
        let reason = id == ModelCatalogue.summaryGemma ? "Making a summary now." : "Finding speakers now."
        await model.perform(.checkFiles)
        #expect(await script.models.checkCalls == 0)
        #expect(model.notice?.hasPrefix(reason) == true)
        await model.perform(.remove)
        #expect(await script.models.removeCalls == 0)
        #expect(model.notice?.hasPrefix(reason) == true)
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

/// Only their jobs matter here.
private struct Speakers: SpeakerService {
    var states: [RecordingID: SpeakerJobState]
    func availability() async -> SpeakerAvailability { .ready }
    func start(_ id: RecordingID, _ request: SpeakerRequest) async {}
    func setAutomatic(_ isOn: Bool) async {}
    func setModel(_ model: ModelID?) async {}
    func transcriptWasSaved(for id: RecordingID) async {}
    func cancel(_ id: RecordingID) async {}
    func setAppActive(_ active: Bool) async {}
    func setRecording(_ isRecording: Bool) async {}
    func jobState(for id: RecordingID) async -> SpeakerJobState? { states[id] }
    func jobStates() async -> [RecordingID: SpeakerJobState] { states }
    func jobUpdates() async -> AsyncStream<SpeakerJobUpdate> { AsyncStream { $0.finish() } }
}

private struct Summaries: SummaryService {
    var states: [RecordingID: SummaryJobState]
    func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability { .ready }
    func start(_ id: RecordingID, with writer: SummaryWriter, as format: SummaryFormat?) async {}
    func cancel(_ id: RecordingID) async {}
    func setAppActive(_ active: Bool) async {}
    func setRecording(_ isRecording: Bool) async {}
    func jobState(for id: RecordingID) async -> SummaryJobState? { states[id] }
    func jobStates() async -> [RecordingID: SummaryJobState] { states }
    func jobUpdates() async -> AsyncStream<SummaryJobUpdate> { AsyncStream { $0.finish() } }
}
