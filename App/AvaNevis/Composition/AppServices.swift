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
    /// Reads saved audio for playback.
    let audioDecoder: any AudioFileDecoding
    let directories: AppDirectories

    init(
        recorder: any Recorder,
        library: any RecordingLibrary,
        transcription: any TranscriptionService,
        models: any ModelSetupService,
        audioDecoder: any AudioFileDecoding,
        directories: AppDirectories
    ) {
        self.recorder = recorder
        self.library = library
        self.transcription = transcription
        self.models = models
        self.audioDecoder = audioDecoder
        self.directories = directories
    }
}
