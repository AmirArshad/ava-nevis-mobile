import AVCore
import SwiftUI

/// Everything a screen may talk to, as the interfaces from `AVCore`.
///
/// Screens read it from the environment (`@Environment(AppServices.self)`) and
/// never build a service themselves. The one place that builds the real
/// services is `LiveServices`; previews and tests pass their own doubles.
@MainActor
@Observable
final class AppServices {
    let recorder: any Recorder
    let library: any RecordingLibrary
    let transcription: any TranscriptionService
    let models: any ModelSetupService
    let summaries: any SummaryLibrary
    let summaryService: any SummaryService
    let speakers: any SpeakerLibrary
    let speakerService: any SpeakerService
    /// The order of all model work.
    let work: any WorkQueueService
    /// Reads saved audio for playback.
    let audioDecoder: any AudioFileDecoding
    let directories: AppDirectories

    init(
        recorder: any Recorder,
        library: any RecordingLibrary,
        transcription: any TranscriptionService,
        models: any ModelSetupService,
        audioDecoder: any AudioFileDecoding,
        directories: AppDirectories,
        summaries: any SummaryLibrary = NoSummaries(),
        summaryService: any SummaryService = NoSummaries(),
        speakers: any SpeakerLibrary = NoSpeakers(),
        speakerService: any SpeakerService = NoSpeakers(),
        work: any WorkQueueService = NoWork()
    ) {
        self.recorder = recorder
        self.library = library
        self.transcription = transcription
        self.models = models
        self.audioDecoder = audioDecoder
        self.directories = directories
        self.summaries = summaries
        self.summaryService = summaryService
        self.speakers = speakers
        self.speakerService = speakerService
        self.work = work
    }
}

/// For previews and tests that have nothing to do with summaries. The app always passes the real ones.
struct NoSummaries: SummaryLibrary, SummaryService {
    func summaries(for id: RecordingID) async throws -> [RecordingSummary] { [] }
    func summarySource(for id: RecordingID) async throws -> SummarySource? { nil }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) async throws { throw SummarySaveError.notFound }
    func summaryIsSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool { false }
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) async throws { throw SummarySaveError.notFound }
    func exportSummary(_ summary: SummaryID, for id: RecordingID) async throws -> URL { throw SummarySaveError.notFound }
    func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability { .deviceNotEligible }
    func start(_ id: RecordingID, _ request: SummaryRequest) async {}
    func request(for id: RecordingID) async -> SummaryRequest? { nil }
    func cancel(_ id: RecordingID) async {}
    func jobState(for id: RecordingID) async -> SummaryJobState? { nil }
    func jobStates() async -> [RecordingID: SummaryJobState] { [:] }
    func jobUpdates() async -> AsyncStream<SummaryJobUpdate> { AsyncStream { _ in } }
}

/// For previews and tests that have nothing to do with speakers. The app always passes the real ones.
struct NoSpeakers: SpeakerLibrary, SpeakerService {
    func speakers(for id: RecordingID) async throws -> RecordingSpeakers? { nil }
    func speakerSource(for id: RecordingID) async throws -> SpeakerSource? { nil }
    func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws {
        throw SpeakerSaveError.notLabelable
    }
    func speakersAreSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool { false }
    func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) async throws {
        throw SpeakerSaveError.noSuchSpeaker
    }
    func removeSpeakers(from id: RecordingID, stamp: String) async throws { throw SpeakerSaveError.notLabelable }
    func availability() async -> SpeakerAvailability { .needsSetup }
    func start(_ id: RecordingID, _ request: SpeakerRequest) async {}
    func setAutomatic(_ isOn: Bool) async {}
    func setModel(_ model: ModelID?) async {}
    func cancel(_ id: RecordingID) async {}
    func dropAfterSetup(of models: [ModelID]) async {}
    func jobState(for id: RecordingID) async -> SpeakerJobState? { nil }
    func jobStates() async -> [RecordingID: SpeakerJobState] { [:] }
    func jobUpdates() async -> AsyncStream<SpeakerJobUpdate> { AsyncStream { _ in } }
}

/// For previews and tests that have nothing to do with the order of the work.
struct NoWork: WorkQueueService {
    func snapshot() async -> WorkSnapshot { WorkSnapshot() }
    func snapshots() async -> AsyncStream<WorkSnapshot> { AsyncStream { $0.yield(WorkSnapshot()) } }
    func doNext(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func pause(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func resume(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func cancel(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func retry(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func dismiss(_ id: WorkJobID) async throws(WorkQueueError) { throw .notThere }
    func endings() async -> AsyncStream<WorkEnding> { AsyncStream { _ in } }
    func continueInLowPower() async {}
}
