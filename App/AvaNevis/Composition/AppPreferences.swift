import AVCore
import AVModels
import SwiftUI

/// The user's choices that are not part of a recording. Stored in the app's
/// own defaults, on this device only.
///
/// Screens read it from the environment (`@Environment(AppPreferences.self)`).
@MainActor
@Observable
final class AppPreferences {
    private enum Key {
        static let firstLaunchDone = "firstLaunchDone"
        static let backupChoice = "includeRecordingsInDeviceBackup"
        static let recordingReminderSeen = "recordingReminderSeen"
        static let engine = "transcriptionEngine"
        static let language = "transcriptionLanguage"
        static let audioOnly = "recordAudioOnly"
        static let appLock = "appLockEnabled"
        static let cellularDownloads = "allowCellularModelDownloads"
        static let speakerOfferDismissed = "speakerOfferDismissed"
        static let speakersAutomatic = "findSpeakersAutomatically"
        static let speakerModel = "speakerModel"
        static let summaryWriter = "summaryWriter"
        static let wantedSpeakerModel = "wantedSpeakerModel"
        static let wantedSummaryModel = "wantedSummaryModel"
        static let lateTags = "lateTags"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// First launch has been completed (or skipped).
    var firstLaunchDone: Bool { didSet { defaults.set(firstLaunchDone, forKey: Key.firstLaunchDone) } }

    /// Whether recordings go into the device backup. `nil` until the user has
    /// answered the question asked once at first launch.
    var includeRecordingsInDeviceBackup: Bool? {
        didSet { defaults.set(includeRecordingsInDeviceBackup, forKey: Key.backupChoice) }
    }

    /// The one-time consent reminder shown before the first recording was seen.
    var recordingReminderSeen: Bool { didSet { defaults.set(recordingReminderSeen, forKey: Key.recordingReminderSeen) } }

    /// The engine new recordings are transcribed with. `nil` until chosen:
    /// nothing is transcribed and nothing is picked silently.
    var transcriptionEngine: EngineID? {
        didSet { defaults.set(transcriptionEngine?.rawValue, forKey: Key.engine) }
    }

    /// BCP 47 code of the language for new recordings, when chosen.
    var transcriptionLanguage: String? { didSet { defaults.set(transcriptionLanguage, forKey: Key.language) } }

    /// "Record audio only" as the default for new recordings.
    var recordAudioOnly: Bool { didSet { defaults.set(recordAudioOnly, forKey: Key.audioOnly) } }

    /// Face ID lock. Off by default.
    var appLockEnabled: Bool { didSet { defaults.set(appLockEnabled, forKey: Key.appLock) } }

    /// Model downloads may use mobile data. Off by default.
    var allowCellularModelDownloads: Bool { didSet { defaults.set(allowCellularModelDownloads, forKey: Key.cellularDownloads) } }

    /// The suggestion to set up finding speakers was put away for good. Settings still has it.
    var speakerOfferDismissed: Bool { didSet { defaults.set(speakerOfferDismissed, forKey: Key.speakerOfferDismissed) } }

    /// With the models set up, speakers are found after each new transcript. On until switched off.
    var findsSpeakersAutomatically: Bool { didSet { defaults.set(findsSpeakersAutomatically, forKey: Key.speakersAutomatic) } }

    /// The model that finds speakers.
    var speakerModel: ModelID { didSet { defaults.set(speakerModel.rawValue, forKey: Key.speakerModel) } }

    /// The model that writes summaries.
    var summaryWriter: SummaryWriter { didSet { defaults.set(summaryWriter.stored, forKey: Key.summaryWriter) } }

    /// "Download and use" was tapped and the download is not done yet. Kept, so that the
    /// choice is made also when the app was closed meanwhile.
    var wantedSpeakerModel: ModelID? { didSet { defaults.set(wantedSpeakerModel?.rawValue, forKey: Key.wantedSpeakerModel) } }
    var wantedSummaryModel: ModelID? { didSet { defaults.set(wantedSummaryModel?.rawValue, forKey: Key.wantedSummaryModel) } }

    /// Tags chosen when their recording was already being saved, by its session; an empty one
    /// takes the tag away. Each goes once the saved recording has it, or was discarded.
    var lateTags: [String: String] { didSet { defaults.set(lateTags, forKey: Key.lateTags) } }

    /// Who was asked for the latest summary of a recording, and whether only this once.
    /// The page says why it failed, also after it was left and opened again.
    @ObservationIgnored var askedSummaries: [RecordingID: (writer: SummaryWriter, isOnce: Bool)] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        firstLaunchDone = defaults.bool(forKey: Key.firstLaunchDone)
        includeRecordingsInDeviceBackup = defaults.object(forKey: Key.backupChoice) as? Bool
        recordingReminderSeen = defaults.bool(forKey: Key.recordingReminderSeen)
        transcriptionEngine = defaults.string(forKey: Key.engine).map(EngineID.init(rawValue:))
        transcriptionLanguage = defaults.string(forKey: Key.language)
        recordAudioOnly = defaults.bool(forKey: Key.audioOnly)
        appLockEnabled = defaults.bool(forKey: Key.appLock)
        allowCellularModelDownloads = defaults.bool(forKey: Key.cellularDownloads)
        speakerOfferDismissed = defaults.bool(forKey: Key.speakerOfferDismissed)
        findsSpeakersAutomatically = defaults.object(forKey: Key.speakersAutomatic) as? Bool ?? true
        speakerModel = defaults.string(forKey: Key.speakerModel).map(ModelID.init(rawValue:)) ?? ModelCatalogue.speakers
        summaryWriter = SummaryWriter(stored: defaults.string(forKey: Key.summaryWriter))
        wantedSpeakerModel = defaults.string(forKey: Key.wantedSpeakerModel).map(ModelID.init(rawValue:))
        wantedSummaryModel = defaults.string(forKey: Key.wantedSummaryModel).map(ModelID.init(rawValue:))
        lateTags = defaults.dictionary(forKey: Key.lateTags) as? [String: String] ?? [:]
    }

    /// Tells `service` about the switch, now and whenever it changes, until the task is cancelled.
    func followSpeakerSwitch(_ service: any SpeakerService) async {
        for await isOn in Observations({ self.findsSpeakersAutomatically }) { await service.setAutomatic(isOn) }
    }

    /// The same for the model.
    func followSpeakerModel(_ service: any SpeakerService) async {
        for await model in Observations({ self.speakerModel }) { await service.setModel(model) }
    }

    /// What a new recording asks the transcription queue for. `nil` means the
    /// recording is saved and waits until the user chooses an engine.
    var transcriptionRequest: TranscriptionRequest? {
        guard !recordAudioOnly, let transcriptionEngine else { return nil }
        return TranscriptionRequest(engine: transcriptionEngine, language: transcriptionLanguage)
    }
}
