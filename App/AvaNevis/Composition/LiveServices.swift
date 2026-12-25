import AVCapture
import AVCore
import AVEncoding
import AVIntents
import AVLibrary
import AVModels
import AVTranscription
import Foundation

/// The one place that builds the real services, once per process.
///
/// There is exactly one recorder however many windows the app has open: a
/// second one on the same folders would mistake a running capture for a
/// crashed one.
@MainActor
final class LiveServices {
    static let shared: Result<LiveServices, Error> = Result { try LiveServices() }

    let services: AppServices
    let recorder: CaptureRecorder
    let library: FileRecordingLibrary
    let transcription: TranscriptionQueue
    let models: PinnedModelStore
    let speechAssets: AppleSpeechAssets
    let gate = HeavyWorkGate()
    let backup: DeviceBackupSetting

    /// Starts asked for by Siri, a shortcut, the Action Button or Control Center,
    /// on their way to the Record screen.
    let startRequests = RecordingStartRequests()
    /// Shows the running recording on the Lock Screen and in the Dynamic Island.
    private let activity = RecordingActivityController()

    /// What the App Intents and the Live Activity's buttons act through. It uses
    /// the same recorder and the same hand-over to transcription as the Record screen.
    private(set) lazy var recordingActions = AppRecordingActions(
        recorder: recorder,
        requests: startRequests,
        queueTranscription: { [library, transcription] stopped in
            _ = await TranscriptionHandoff(library: library, transcription: transcription).run(stopped.recordingID)
        }
    )

    /// The user's choices. One for the whole app.
    let preferences = AppPreferences()

    /// What Settings, model setup and first launch need beyond `AppServices`.
    /// One for the whole app, so every window shares one lock.
    private(set) lazy var settings = SettingsDependencies(
        modelDetails: models,
        speech: speechAssets,
        backup: backup,
        storage: DeviceStorage(directories: services.directories),
        appLock: AppLockController(preferences: preferences)
    )

    /// What the library found when it started (damage, imported recordings).
    private(set) var libraryReport: LibraryStartupReport?
    private var launched = false

    private init() throws {
        let directories = try AppDirectories.standard()
        let library = FileRecordingLibrary(directories: directories)
        let decoder = AudioFileDecoder()
        let models = PinnedModelStore(directories: directories, catalogue: try ModelCatalogue.bundled())
        let speechAssets = AppleSpeechAssets()
        let recorder = CaptureRecorder(
            directories: directories,
            encoders: OpusFileEncoderFactory(),
            library: library,
            makeSource: Self.makeAudioSource
        )
        let transcription = TranscriptionQueue(
            library: library,
            decoder: decoder,
            modelSetup: models,
            speechAssets: speechAssets,
            gate: gate,
            directories: directories
        )
        self.recorder = recorder
        self.library = library
        self.transcription = transcription
        self.models = models
        self.speechAssets = speechAssets
        backup = DeviceBackupSetting(library: library, directories: directories)
        services = AppServices(
            recorder: recorder,
            library: library,
            transcription: transcription,
            models: models,
            audioDecoder: decoder,
            directories: directories
        )
    }

    /// The audio a capture records.
    ///
    /// A simulator has no microphone of its own: it would record the Mac's,
    /// after a permission prompt on the Mac. So simulator builds record a
    /// generated test signal and nothing else. A device always records its
    /// microphone.
    private static let makeAudioSource: @Sendable () -> any AudioSource = {
        #if targetEnvironment(simulator)
        SyntheticAudioSource.continuous()
        #else
        MicrophoneAudioSource()
        #endif
    }

    /// True when captures record a generated test signal, not a microphone.
    static var recordsTestSignal: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// Captures that are kept on disk but cannot be recovered.
    static let damagedCaptureCount: @Sendable () async -> Int = {
        guard case .success(let live) = await shared else { return 0 }
        return await live.recorder.damagedCaptures().count
    }

    /// Follows the recorder whatever screen is open. Kept for the life of the app.
    private var alerts: RecordingAlerts?

    /// Start-up work, in the order that keeps recordings safe: the library
    /// first, so the recorder can ask it which captures it already holds.
    /// Nothing here opens a network connection.
    func launch() async {
        guard !launched else { return }
        launched = true
        libraryReport = try? await library.start()
        // Re-applied at every launch: the system can reset the setting, and
        // unfinished captures and transcription jobs must stay out of backups.
        try? await backup.applyAtLaunch(preferences.includeRecordingsInDeviceBackup)
        await recorder.housekeeping()
        activity.start(recorder: recorder, library: library)
        let alerts = RecordingAlerts(services: services, preferences: preferences)
        alerts.start()
        self.alerts = alerts
        await models.performHousekeeping()
        await transcription.resumePending()
    }

    /// Called whenever a window becomes active or leaves the screen.
    func sceneBecameActive(_ active: Bool) async {
        if active { await recorder.applicationDidBecomeActive() }
        await transcription.setAppActive(active)
    }
}
