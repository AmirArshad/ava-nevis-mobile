import AVCapture
import AVCore
import AVEncoding
import AVImport
import AVIntents
import AVLibrary
import AVModels
import AVSharedFiles
import AVSpeakers
import AVSummaries
import AVTranscription
import AVWork
import Foundation
import SwiftUI
import UserNotifications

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
    let summaryService: DeviceSummaries
    let speakerService: DeviceSpeakers
    let speechAssets: AppleSpeechAssets
    let gate = HeavyWorkGate()
    /// The order of all model work.
    let work: WorkQueue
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
    let textSetup: TextSetup
    /// The import that may be going on. One for the whole app.
    let imports: ImportModel
    /// Files shared from other apps that wait to be imported. One for the whole app.
    let waitingFiles: WaitingFilesModel
    private let notificationTaps: NotificationTaps
    private let sharedFolder: SharedFileFolder?
    private let importsSettled = ReadinessBox()
    /// What works long and may only do so on screen.
    private let screenState: AppActivity
    private let launchSequence: LaunchSequence
    let downloads: DownloadsWhileAway
    private let launchedAt = Date()
    private let memoryWarnings: MemoryWarnings

    /// The name of the sessions in which the system fetches models for the app.
    static let downloadSession = "\(Bundle.main.bundleIdentifier ?? "com.avanevis.app").models"

    private init() throws {
        let directories = try AppDirectories.standard()
        let library = FileRecordingLibrary(directories: directories)
        let decoder = AudioFileDecoder()
        let catalogue = try ModelCatalogue.bundled()
        let parakeetEncoder = try Self.parakeetEncoder(forVariant: catalogue[ModelCatalogue.parakeetV3]?.variant)
        let preferences = AppPreferences()
        // Also at a launch without a window: the system may have started the app for a download.
        let models = PinnedModelStore(
            directories: directories,
            catalogue: catalogue,
            allowsCellular: preferences.allowCellularModelDownloads,
            backgroundSession: Self.downloadSession
        )
        downloads = DownloadsWhileAway(models: models)

        let speechAssets = AppleSpeechAssets()
        let recorder = CaptureRecorder(
            directories: directories,
            encoders: OpusFileEncoderFactory(),
            library: library,
            makeSource: Self.makeAudioSource,
            flag: gate.recording
        )
        let transcription = TranscriptionQueue(
            library: library,
            decoder: decoder,
            modelSetup: models,
            speechAssets: speechAssets,
            gate: gate,
            directories: directories,
            parakeetEncoder: parakeetEncoder,
            outstanding: LateLanguages(preferences: preferences, library: library)
        )
        let work = WorkQueue(gate: gate, directories: directories, scheduler: ModelWorkScheduler.live, mayWorkAway: preferences.allowsBackgroundWork) { id in
            do {
                guard let recording = try await library.recording(id) else { return .gone }
                if recording.transcription == .completed { return .withTranscript }
                // An earlier transcript stays while a new one is made.
                return try await library.transcript(for: id) == nil ? .withoutTranscript : .withTranscript
            } catch { return .unknown }
        }

        let sharedFolder: SharedFileFolder? = (Bundle.main.object(forInfoDictionaryKey: "AvaNevisAppGroup") as? String)
            .flatMap { SharedFileFolder(appGroup: $0) }
        self.sharedFolder = sharedFolder
        let shelf: any SharedFileShelf = sharedFolder ?? UnavailableSharedFileShelf()

        self.recorder = recorder
        self.library = library
        self.transcription = transcription
        self.work = work
        self.models = models
        self.speechAssets = speechAssets
        backup = DeviceBackupSetting(library: library, directories: directories, sharedFiles: sharedFolder)
        let environment = RunEnvironment.current()
        let device = SummaryDevice(
            model: environment.deviceModel, name: environment.deviceName, osVersion: environment.osVersion, appVersion: environment.appVersion
        )
        summaryService = DeviceSummaries(library: library, gate: gate, models: models, device: device)
        speakerService = DeviceSpeakers(library: library, gate: gate, models: models, decoder: decoder, device: device)
        screenState = AppActivity { [work, transcription] isActive in
            await work.setAppActive(isActive)
            await transcription.setAppActive(isActive)
        }
        services = AppServices(
            recorder: recorder,
            library: library,
            transcription: transcription,
            models: models,
            audioDecoder: decoder,
            directories: directories,
            summaries: library,
            summaryService: summaryService,
            speakers: library,
            speakerService: speakerService,
            work: work
        )
        memoryWarnings = MemoryWarnings(handlers: [work, library])
        needsAttention = NeedsAttentionModel(services: services)
        textSetup = TextSetup(services: services, preferences: preferences, speech: speechAssets)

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
        let importer = FileImporter(
            directories: directories, encoders: OpusFileEncoderFactory(), decoder: decoder, library: library, recorder: recorder
        )
        let imports = ImportModel(
            importer: importer,
            services: services,
            preferences: preferences,
            announce: {
                guard !appLock.isLocked else { return }
                AccessibilityNotification.Announcement($0).post()
            }
        )
        let importsSettled = self.importsSettled
        let waitingFiles = WaitingFilesModel(
            shelf: shelf,
            // Also when the person deleted the recording since: it must not come back.
            isAlreadyImported: { try await library.saveState(forImport: $0) != .notSaved },
            access: {
                .current(
                    isLoaded: launchSequence.isReadyToRecord && importsSettled.isReady,
                    firstLaunchDone: preferences.firstLaunchDone,
                    isLocked: appLock.isLocked
                )
            },
            isBusy: { imports.state.recorderIsBusy || imports.state.stage != .idle },
            // It would take away a notice that is told only once.
            hasUnreadNotice: { imports.hasUnreadNotice },
            openForConfirm: { imports.choose($0) },
            openStraight: { imports.openStraight($0) }
        )
        notificationTaps = NotificationTaps(onTap: { waitingFiles.openTapped($0) }, onRoute: { NotificationRoutes.shared.tapped($0) })
        UNUserNotificationCenter.current().delegate = notificationTaps
        NotificationRoutes.shared.access = {
            .current(isLoaded: launchSequence.isReadyToRecord, firstLaunchDone: preferences.firstLaunchDone, isLocked: appLock.isLocked)
        }
        imports.onSavedSharedFile = { await waitingFiles.tidyAfterSave() }
        appLock.onUnlock = { Task { await waitingFiles.actOnArrivals() } }
        self.imports = imports
        self.waitingFiles = waitingFiles
        self.preferences = preferences
        self.launchSequence = launchSequence
        self.startRequests = startRequests
        settings = SettingsDependencies(
            modelDetails: models,
            speech: speechAssets,
            backup: backup,
            storage: DeviceStorage(directories: directories, library: library, sharedFiles: sharedFolder),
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
    private var modelNotifications: ModelNotifications?

    private var hasLaunched = false

    func launch() async {
        // Every window calls this.
        guard !hasLaunched else { return }
        hasLaunched = true
        // Before anything can ask for work. Nothing runs until the order has been read.
        await work.connect(transcription, for: .transcription)
        await transcription.follow(work)
        await work.connect(speakerService, for: .speakers)
        await speakerService.follow(work)
        await work.connect(summaryService, for: .summary)
        await summaryService.follow(work)
        followPowerMode()
        Task { [preferences, work] in await preferences.followBackgroundWork { await work.setMayWorkAway($0) } }
        await launchSequence.run(LaunchSequence.Steps(
            startLibrary: { self.libraryReport = try? await self.library.start() },
            applyBackupChoice: { await self.backup.applyAtLaunch(self.preferences.includeRecordingsInDeviceBackup) },
            settleCaptures: { await self.recorder.housekeeping() },
            followRecorder: {
                self.activity.start(recorder: self.recorder, library: self.library)
                let alerts = RecordingAlerts(services: self.services)
                alerts.start()
                self.alerts = alerts
                self.modelNotifications = ModelNotifications(work: self.work, models: self.models)
                self.modelNotifications?.start()
                self.needsAttention.follow()
                Task { await self.textSetup.follow() }
                self.imports.follow()
                Task { [recorder = self.recorder, work = self.work] in
                    // A recording goes first, from its first moment to the last. The gate hears of it
                    // from the recorder itself; this is for the list and what it says.
                    for await status in await recorder.statusStream() {
                        await work.setRecording(status.phase != .idle)
                    }
                }
                Task { [preferences = self.preferences, models = self.models, speakerService = self.speakerService] in
                    // Can take long after a download whose files are still to be checked, and a
                    // recording must not wait for that. What finds speakers waits until it is told.
                    await ModelChoices.prepare(speakerService, preferences, models: models)
                    Task { await preferences.followSpeakerSwitch(speakerService) }
                    Task { await preferences.followSpeakerModel(speakerService) }
                    Task { await ModelChoices.followSpeakerDownloads(speakerService, preferences, models: models) }
                }
            },
            settleImports: {
                await self.waitingFiles.removeUnfinished()
                await self.waitingFiles.load()
                await self.imports.settleLeftovers(waiting: Set(self.waitingFiles.files.map(\.id)))
                self.importsSettled.isReady = true
                self.waitingFiles.follow()
                await self.waitingFiles.actOnArrivals()
            },
            purgeRecentlyDeleted: { _ = try await self.library.purgeExpiredRecentlyDeleted() },
            tidyModels: {
                // A raw copy can be very large.
                ShareModel.removeLeftoversInBackground(in: ShareModel.defaultRoot, launchedAt: self.launchedAt)
                await self.models.performHousekeeping()
                self.downloads.launchIsSettled()
            },
            resumeTranscriptions: {
                // Nobody waits for the system's answer: what depends on it starts once it is there.
                Task { [preferences = self.preferences, transcription = self.transcription] in
                    await preferences.readSystemLanguages(transcription)
                }
                Task { [preferences = self.preferences, transcription = self.transcription] in
                    await preferences.followLanguages(transcription)
                }
                await self.work.start()
                await self.transcription.resumePending()
            }
        ))
    }

    private func followPowerMode() {
        // Listens before it looks, so that no change falls in between.
        let changes = NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange).map { _ in () }
        Task { [work] in
            await work.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled)
            for await _ in changes { await work.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled) }
        }
    }

    /// Called whenever a window becomes active or leaves the screen.
    func sceneBecameActive(_ active: Bool) async {
        // Neither waits for the other: an interrupted recording gets its microphone at once, and a
        // recorder that hangs does not turn the order of these changes round.
        async let microphone: Void? = active ? recorder.applicationDidBecomeActive() : nil
        await screenState.changed(to: active)
        _ = await microphone
        if active { await imports.appBecameActive() }
        if active { ReadyBanner.remove() }
        if active, importsSettled.isReady {
            await waitingFiles.removeUnfinished()
            await waitingFiles.refreshAndAct()
        }
        // Before the launch sequence is that far, following starts with a first look.
        if active, needsAttention.isFollowing { await needsAttention.load() }
    }
}

@MainActor
private final class ReadinessBox {
    var isReady = false
}
