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
        summaryService: any SummaryService = NoSummaries()
    ) {
        self.recorder = recorder
        self.library = library
        self.transcription = transcription
        self.models = models
        self.audioDecoder = audioDecoder
        self.directories = directories
        self.summaries = summaries
        self.summaryService = summaryService
    }
}

/// For previews and tests that have nothing to do with summaries. The app always passes the real ones.
struct NoSummaries: SummaryLibrary, SummaryService {
    func summaries(for id: RecordingID) async throws -> [RecordingSummary] { [] }
    func summarySource(for id: RecordingID) async throws -> SummarySource? { nil }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID) async throws { throw SummarySaveError.notFound }
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) async throws { throw SummarySaveError.notFound }
    func exportSummary(_ summary: SummaryID, for id: RecordingID) async throws -> URL { throw SummarySaveError.notFound }
    func availability(for id: RecordingID) async -> SummaryAvailability { .deviceNotEligible }
    func start(_ id: RecordingID) async {}
    func cancel(_ id: RecordingID) async {}
    func setAppActive(_ active: Bool) async {}
    func setRecording(_ isRecording: Bool) async {}
    func jobState(for id: RecordingID) async -> SummaryJobState? { nil }
    func jobUpdates() async -> AsyncStream<SummaryJobUpdate> { AsyncStream { _ in } }
}
