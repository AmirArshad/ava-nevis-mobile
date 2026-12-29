import AVCore
import Observation

/// The language for one file. It follows Settings until one is chosen for the file, and
/// never changes anything there.
@MainActor
@Observable
final class ImportChoice {
    private let settings: AppPreferences
    private var own: LanguagePick?
    /// Always off to begin with: "Record audio only" in Settings is about recordings.
    var audioOnly = false

    init(settings: AppPreferences) { self.settings = settings }

    /// `nil` while no language is chosen anywhere.
    var pick: LanguagePick? { settings.languages.valid(own, settings.table) }

    func choose(_ pick: LanguagePick) { own = pick }

    /// What the language comes to, whether or not a transcript is wanted: audio only keeps it
    /// for later.
    var request: TranscriptionRequest? { settings.request(for: pick) }

    var options: RecordingOptions { RecordingOptions(audioOnly: audioOnly, transcription: request) }
}
