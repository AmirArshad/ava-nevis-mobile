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
        /// What earlier versions chose: read once.
        static let engine = "transcriptionEngine"
        static let language = "transcriptionLanguage"
        static let languageSettings = "languageSettings"
        static let systemLanguages = "systemSpeechLanguages"
        static let speechPacks = "speechPackLanguages"
        static let lateLanguages = "lateLanguages"
        static let audioOnly = "recordAudioOnly"
        static let appLock = "appLockEnabled"
        static let look = "appearance"
        static let worksAway = "allowBackgroundWork"
        static let cellularDownloads = "allowCellularModelDownloads"
        static let speakerOfferDismissed = "speakerOfferDismissed"
        static let summaryOfferDismissed = "summaryOfferDismissed"
        static let speakersAutomatic = "findSpeakersAutomatically"
        static let speakerModel = "speakerModel"
        static let speakerChoiceSettled = "speakerChoiceSettled"
        static let summaryWriter = "summaryWriter"
        static let wantedSpeakerModel = "wantedSpeakerModel"
        static let wantedSummaryModel = "wantedSummaryModel"
        static let lateTags = "lateTags"
        static let setupStep = "setupStep"
        static let setupRecordWithoutTranscription = "setupRecordWithoutTranscription"
        static let tryOutRecording = "tryOutRecording"
        static let tryOutSession = "tryOutSession"
        static let backupQuestionSettled = "backupQuestionSettled"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// First launch has been completed (or skipped).
    var firstLaunchDone: Bool { didSet { defaults.set(firstLaunchDone, forKey: Key.firstLaunchDone) } }

    /// Where the first setup was left, so that a new launch goes on there. `nil`: at its start.
    var setupStep: SetupStep? { didSet { defaults.set(setupStep?.rawValue, forKey: Key.setupStep) } }

    /// One-recording flag set when choosing "Record without transcription" during first launch.
    /// Cleared when onboarding finishes or when transcription is chosen; never changes `recordAudioOnly`.
    var setupRecordWithoutTranscription: Bool {
        didSet { defaults.set(setupRecordWithoutTranscription, forKey: Key.setupRecordWithoutTranscription) }
    }

    /// The recording made on the setup's try-out page. It can have been deleted since.
    var tryOutRecording: RecordingID? {
        didSet { defaults.set(tryOutRecording?.rawValue, forKey: Key.tryOutRecording) }
    }

    /// The capture of a try-out that is not in the library yet. See `TryOutLink`.
    var tryOutSession: String? { didSet { defaults.set(tryOutSession, forKey: Key.tryOutSession) } }

    /// The question about backups was answered or put off, here or by a version that asked it at
    /// first launch. Library asks nobody again; Settings always has it.
    var backupQuestionSettled: Bool { didSet { defaults.set(backupQuestionSettled, forKey: Key.backupQuestionSettled) } }

    /// Whether recordings go into the device backup. `nil` until the user has
    /// answered the question. Until then the system includes them.
    var includeRecordingsInDeviceBackup: Bool? {
        didSet { defaults.set(includeRecordingsInDeviceBackup, forKey: Key.backupChoice) }
    }

    /// The one-time consent reminder shown before the first recording was seen.
    var recordingReminderSeen: Bool { didSet { defaults.set(recordingReminderSeen, forKey: Key.recordingReminderSeen) } }

    /// The languages the person speaks. Which engine takes each is `table`'s business.
    var languages: LanguageSettings { didSet { save(languages, as: Key.languageSettings) } }

    /// What the system offers Apple Speech here, as last known. `nil`: it has never said.
    var systemLanguages: [String]? { didSet { defaults.set(systemLanguages, forKey: Key.systemLanguages) } }

    /// Languages whose pack from Apple the person agreed to, so that it can be removed
    /// after the language is gone from the list.
    var speechPackLanguages: [String] { didSet { defaults.set(speechPackLanguages, forKey: Key.speechPacks) } }

    /// Languages chosen when their recording was already being saved, by its session.
    var lateLanguages: [String: TranscriptionRequest] { didSet { save(lateLanguages, as: Key.lateLanguages) } }

    /// "Record audio only" as the default for new recordings.
    var recordAudioOnly: Bool { didSet { defaults.set(recordAudioOnly, forKey: Key.audioOnly) } }

    /// Face ID lock. Off by default.
    var appLockEnabled: Bool { didSet { defaults.set(appLockEnabled, forKey: Key.appLock) } }

    /// Light, dark or as the system.
    var look: AppLook { didSet { defaults.set(look.rawValue, forKey: Key.look) } }

    /// Model work may go on after the app is left, where the system allows it. On by default.
    var allowsBackgroundWork: Bool { didSet { defaults.set(allowsBackgroundWork, forKey: Key.worksAway) } }

    /// Model downloads may use mobile data. Off by default.
    var allowCellularModelDownloads: Bool { didSet { defaults.set(allowCellularModelDownloads, forKey: Key.cellularDownloads) } }

    /// The suggestion to set up finding speakers was put away for good. Settings still has it.
    var speakerOfferDismissed: Bool { didSet { defaults.set(speakerOfferDismissed, forKey: Key.speakerOfferDismissed) } }

    /// The suggestion to set up or make summaries was put away or used. Settings and the Summary tab stay.
    var summaryOfferDismissed: Bool { didSet { defaults.set(summaryOfferDismissed, forKey: Key.summaryOfferDismissed) } }

    /// With the models set up, speakers are found after each new transcript. On until switched off.
    var findsSpeakersAutomatically: Bool { didSet { defaults.set(findsSpeakersAutomatically, forKey: Key.speakersAutomatic) } }

    /// The model that finds speakers. `nil`: nobody has chosen one yet.
    var speakerModel: ModelID? {
        didSet {
            defaults.set(speakerModel?.rawValue, forKey: Key.speakerModel)
            settleSpeakerChoice()
        }
    }

    /// Until build 5 Community-1 was the model without anybody having chosen it. Whether this
    /// person has it is known once its files were looked at (`ModelChoices.adopt`).
    @ObservationIgnored private(set) var hasEarlierSpeakerDefault: Bool

    private func settleSpeakerChoice() {
        hasEarlierSpeakerDefault = false
        defaults.set(true, forKey: Key.speakerChoiceSettled)
    }

    /// The model that writes summaries.
    var summaryWriter: SummaryWriter { didSet { defaults.set(summaryWriter.stored, forKey: Key.summaryWriter) } }

    /// "Download and use" was tapped and the download is not done yet. Kept, so that the
    /// choice is made also when the app was closed meanwhile.
    var wantedSpeakerModel: ModelID? { didSet { defaults.set(wantedSpeakerModel?.rawValue, forKey: Key.wantedSpeakerModel) } }
    var wantedSummaryModel: ModelID? { didSet { defaults.set(wantedSummaryModel?.rawValue, forKey: Key.wantedSummaryModel) } }

    /// Tags chosen when their recording was already being saved, by its session; an empty one
    /// takes the tag away. Each goes once the saved recording has it, or was discarded.
    var lateTags: [String: String] { didSet { defaults.set(lateTags, forKey: Key.lateTags) } }

    /// What was asked for the latest summary of a recording, and whether its writer only this
    /// once. The page says why it failed and asks again, also after it was left and opened again.
    @ObservationIgnored var askedSummaries: [RecordingID: (request: SummaryRequest, isOnce: Bool)] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        firstLaunchDone = defaults.bool(forKey: Key.firstLaunchDone)
        includeRecordingsInDeviceBackup = defaults.object(forKey: Key.backupChoice) as? Bool
        recordingReminderSeen = defaults.bool(forKey: Key.recordingReminderSeen)
        recordAudioOnly = defaults.bool(forKey: Key.audioOnly)
        appLockEnabled = defaults.bool(forKey: Key.appLock)
        look = defaults.string(forKey: Key.look).flatMap(AppLook.init) ?? .system
        allowsBackgroundWork = defaults.object(forKey: Key.worksAway) as? Bool ?? true
        allowCellularModelDownloads = defaults.bool(forKey: Key.cellularDownloads)
        speakerOfferDismissed = defaults.bool(forKey: Key.speakerOfferDismissed)
        summaryOfferDismissed = defaults.bool(forKey: Key.summaryOfferDismissed)
        findsSpeakersAutomatically = defaults.object(forKey: Key.speakersAutomatic) as? Bool ?? true
        let speakers = defaults.string(forKey: Key.speakerModel).map(ModelID.init(rawValue:))
        speakerModel = speakers
        hasEarlierSpeakerDefault = defaults.bool(forKey: Key.firstLaunchDone) && !defaults.bool(forKey: Key.speakerChoiceSettled)
            && (speakers == nil || speakers == ModelCatalogue.speakers)
        summaryWriter = SummaryWriter(stored: defaults.string(forKey: Key.summaryWriter))
        wantedSpeakerModel = defaults.string(forKey: Key.wantedSpeakerModel).map(ModelID.init(rawValue:))
        wantedSummaryModel = defaults.string(forKey: Key.wantedSummaryModel).map(ModelID.init(rawValue:))
        setupStep = defaults.string(forKey: Key.setupStep).flatMap(SetupStep.init)
        setupRecordWithoutTranscription = defaults.bool(forKey: Key.setupRecordWithoutTranscription)
        tryOutRecording = defaults.string(forKey: Key.tryOutRecording).map(RecordingID.init(rawValue:))
        tryOutSession = defaults.string(forKey: Key.tryOutSession)
        // Without a value an earlier version ran here, or none. The earlier one asked everybody
        // who finished its first launch.
        let isSettled = defaults.object(forKey: Key.backupQuestionSettled) as? Bool
            ?? (defaults.bool(forKey: Key.firstLaunchDone) || defaults.object(forKey: Key.backupChoice) != nil)
        backupQuestionSettled = isSettled
        lateTags = defaults.dictionary(forKey: Key.lateTags) as? [String: String] ?? [:]
        systemLanguages = defaults.stringArray(forKey: Key.systemLanguages)
        speechPackLanguages = defaults.stringArray(forKey: Key.speechPacks) ?? []
        lateLanguages = Self.read(Key.lateLanguages, from: defaults) ?? [:]
        if let stored: LanguageSettings = Self.read(Key.languageSettings, from: defaults) {
            languages = stored
        } else {
            languages = LanguageSettings.reading(
                engine: defaults.string(forKey: Key.engine).map(EngineID.init(rawValue:)),
                language: defaults.string(forKey: Key.language),
                firstLaunchDone: defaults.bool(forKey: Key.firstLaunchDone)
            )
            // Once: somebody who skips first launch today has not said "no engine".
            save(languages, as: Key.languageSettings)
        }
        if !hasEarlierSpeakerDefault { settleSpeakerChoice() }
        // Kept at once: after the new setup is done nothing would tell the two apart.
        defaults.set(isSettled, forKey: Key.backupQuestionSettled)
    }

    private func save(_ value: some Encodable, as key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func read<Value: Decodable>(_ key: String, from defaults: UserDefaults) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    /// Tells `service` about the switch, now and whenever it changes, until the task is cancelled.
    func followSpeakerSwitch(_ service: any SpeakerService) async {
        for await isOn in Observations({ self.findsSpeakersAutomatically }) { await service.setAutomatic(isOn) }
    }

    /// The same for the model.
    func followSpeakerModel(_ service: any SpeakerService) async {
        for await model in Observations({ self.speakerModel }) { await service.setModel(model) }
    }

    var table: EngineTable { EngineTable(apple: systemLanguages, chosen: languages.chosen) }

    /// Call when a screen about languages appears. The last known list stays when the system
    /// names no language: that can pass, and only a device without Apple Speech has none.
    func readSystemLanguages(_ transcription: any TranscriptionService) async {
        let engine = await transcription.engines().first { $0.id == .appleSpeech }
        let found = engine?.languages ?? []
        if engine != nil, found.isEmpty {
            guard case .unsupportedDevice = await transcription.availability(of: .appleSpeech, language: nil) else { return }
        }
        if systemLanguages != found { systemLanguages = found }
    }

    /// Recordings that wait for a language or for the system's list are looked at again
    /// whenever one of them changes, until the task is cancelled.
    func followLanguages(_ transcription: any TranscriptionService) async {
        for await _ in Observations({ (self.languages, self.systemLanguages) }) { await transcription.resumePending() }
    }

    /// Tells the queue of the switch whenever it is moved, until the task is cancelled.
    func followBackgroundWork(_ tell: (Bool) async -> Void) async {
        for await isOn in Observations({ self.allowsBackgroundWork }) { await tell(isOn) }
    }

    /// What a new recording starts on. `nil` without a chosen language.
    var startPick: LanguagePick? { languages.start(table) }

    /// What a recording asks the transcription queue for, also when it is audio only and
    /// keeps it for later. `nil`: nothing is chosen.
    /// - Parameter pick: chosen for this one recording.
    func request(for pick: LanguagePick?) -> TranscriptionRequest? { languages.request(for: pick, table: table) }

    /// A request that had no engine when it was made, with the one its language has now.
    func withEngine(_ request: TranscriptionRequest) -> TranscriptionRequest {
        guard request.engine == .unassigned, let language = request.language else { return request }
        return self.request(for: .language(language)) ?? request
    }

    /// The language to name for a request. Parakeet hears it by itself and is asked without one.
    func namedLanguage(of request: TranscriptionRequest?) -> String? { request.flatMap { $0.language ?? languages.usual } }

    /// What a new recording asks for, when a transcript is wanted.
    var transcriptionRequest: TranscriptionRequest? { recordAudioOnly ? nil : request(for: nil) }
}

#if DEBUG
extension AppPreferences {
    /// An engine and a language as an earlier version stored them, for tests and pictures.
    func keep(engine: EngineID?, language: String? = nil) {
        languages = LanguageSettings.reading(engine: engine, language: language, firstLaunchDone: true)
    }
}
#endif
