import AVCore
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
    }

    /// Tells `service` about the switch, now and whenever it changes, until the task is cancelled.
    func followSpeakerSwitch(_ service: any SpeakerService) async {
        for await isOn in Observations({ self.findsSpeakersAutomatically }) { await service.setAutomatic(isOn) }
    }

    /// What a new recording asks the transcription queue for. `nil` means the
    /// recording is saved and waits until the user chooses an engine.
    var transcriptionRequest: TranscriptionRequest? {
        guard !recordAudioOnly, let transcriptionEngine else { return nil }
        return TranscriptionRequest(engine: transcriptionEngine, language: transcriptionLanguage)
    }
}
