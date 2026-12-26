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
    let startRequests: RecordingStartRequests
    /// Shows the running recording on the Lock Screen and in the Dynamic Island.
    private let activity = RecordingActivityController()

    /// What the App Intents and the Live Activity's buttons act through. It uses
    /// the same recorder and the same hand-over to transcription as the Record screen.
    private(set) lazy var recordingActions = AppRecordingActions(services: services, requests: startRequests)

    /// The user's choices. One for the whole app.
    let preferences: AppPreferences

    /// What Settings, model setup and first launch need beyond `AppServices`.
    /// One for the whole app, so every window shares one lock.
    let settings: SettingsDependencies

    /// What the library found when it started (damage, imported recordings).
    private(set) var libraryReport: LibraryStartupReport?
    /// Kept captures and what the library found. One for the whole app, so that every
    /// window, the tab and the recovery sheet say the same.
    let needsAttention: NeedsAttentionModel
    /// The import that may be going on. One for the whole app.
    let imports: ImportModel
    private let launchSequence: LaunchSequence
    private let launchedAt = Date()
    private let memoryWarnings: MemoryWarnings

    private init() throws {
        let directories = try AppDirectories.standard()
        let library = FileRecordingLibrary(directories: directories)
        let decoder = AudioFileDecoder()
        let catalogue = try ModelCatalogue.bundled()
        let parakeetEncoder = try Self.parakeetEncoder(forVariant: catalogue[ModelCatalogue.parakeetV3]?.variant)
        let models = PinnedModelStore(directories: directories, catalogue: catalogue)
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
            directories: directories,
            parakeetEncoder: parakeetEncoder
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
        memoryWarnings = MemoryWarnings(handler: transcription)
        needsAttention = NeedsAttentionModel(services: services)

        let preferences = AppPreferences()
        let launchSequence = LaunchSequence()
        let appLock = AppLockController(preferences: preferences)
        let startRequests = RecordingStartRequests(access: {
            .current(
                isLoaded: launchSequence.isReadyToRecord,
                firstLaunchDone: preferences.firstLaunchDone,
                isLocked: appLock.isLocked
            )
        })
        appLock.onLeavingApp = { startRequests.userLeftApp() }
        // TODO(lead): build the real `FileImporter` here, for every configuration, and remove
        // this block. Until then nothing can be imported.
        #if DEBUG
        let importer: any MediaImporter = ScriptedImporter.notBuiltYet
        #else
        #error("Build the real MediaImporter here")
        #endif
        imports = ImportModel(importer: importer, services: services, preferences: preferences)
        self.preferences = preferences
        self.launchSequence = launchSequence
        self.startRequests = startRequests
        settings = SettingsDependencies(
            modelDetails: models,
            speech: speechAssets,
            backup: backup,
            storage: DeviceStorage(directories: directories, library: library),
            appLock: appLock
        )
    }

    /// The encoder for the variant the catalogue pins, which is the only place
    /// that names it. A variant this version cannot run stops the launch like any
    /// other broken catalogue: another encoder must never be used in its place.
    nonisolated static func parakeetEncoder(forVariant variant: String?) throws(ModelCatalogueError) -> ParakeetEncoder {
        guard let encoder = variant.flatMap(ParakeetEncoder.init(rawValue:)) else {
            throw .invalid("no engine for the Parakeet variant \(variant ?? "(none)")")
        }
        return encoder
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

    /// Follows the recorder whatever screen is open. Kept for the life of the app.
    private var alerts: RecordingAlerts?

    func launch() async {
        await launchSequence.run(LaunchSequence.Steps(
            startLibrary: { self.libraryReport = try? await self.library.start() },
            applyBackupChoice: { try? await self.backup.applyAtLaunch(self.preferences.includeRecordingsInDeviceBackup) },
            settleCaptures: { await self.recorder.housekeeping() },
            followRecorder: {
                self.activity.start(recorder: self.recorder, library: self.library)
                let alerts = RecordingAlerts(services: self.services, preferences: self.preferences)
                alerts.start()
                self.alerts = alerts
                self.needsAttention.follow()
                self.imports.follow()
            },
            settleImports: { await self.imports.settleLeftovers() },
            purgeRecentlyDeleted: { _ = try await self.library.purgeExpiredRecentlyDeleted() },
            tidyModels: {
                // A raw copy can be very large.
                ShareModel.removeLeftoversInBackground(in: ShareModel.defaultRoot, launchedAt: self.launchedAt)
                await self.models.performHousekeeping()
            },
            resumeTranscriptions: { await self.transcription.resumePending() }
        ))
    }

    /// Called whenever a window becomes active or leaves the screen.
    func sceneBecameActive(_ active: Bool) async {
        if active { await recorder.applicationDidBecomeActive() }
        await transcription.setAppActive(active)
        if active { await imports.appBecameActive() }
        // Before the launch sequence is that far, following starts with a first look.
        if active, needsAttention.isFollowing { await needsAttention.load() }
    }
}
