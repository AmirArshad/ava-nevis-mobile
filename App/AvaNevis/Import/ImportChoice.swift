import AVCore
import Observation

/// Engine and language for one file. They follow Settings until something is chosen for the
/// file, and never change anything there.
@MainActor
@Observable
final class ImportChoice: EngineChoices {
    private struct Own {
        var engine: EngineID?
        var language: String?
    }

    private let settings: AppPreferences
    private var own: Own?
    /// Always off to begin with: "Record audio only" in Settings is about recordings.
    var audioOnly = false

    init(settings: AppPreferences) { self.settings = settings }

    var transcriptionEngine: EngineID? {
        get { own.map(\.engine) ?? settings.transcriptionEngine }
        set { own = Own(engine: newValue, language: transcriptionLanguage) }
    }

    var transcriptionLanguage: String? {
        get { own.map(\.language) ?? settings.transcriptionLanguage }
        set { own = Own(engine: transcriptionEngine, language: newValue) }
    }

    var recordAudioOnly: Bool { audioOnly }

    /// What the engine and the language come to, whether or not a transcript is wanted.
    var request: TranscriptionRequest? {
        transcriptionEngine.map { TranscriptionRequest(engine: $0, language: transcriptionLanguage) }
    }

    var options: RecordingOptions { RecordingOptions(audioOnly: audioOnly, transcription: audioOnly ? nil : request) }
}
