#if DEBUG
import AVCore
import AVModels
import SwiftUI

// Scripted stand-ins for previews, the debug host and the tests. They hold no
// audio, open no connection and are not part of a release build.

/// A model store that does what the script says and counts what it was asked.
actor ScriptedModelStore: ModelSetupService, ModelSetupDetailsProviding {
    /// The states an install passes through. The last one stays.
    var installScript: [ModelSetupState] = [.verifying, .ready]
    var installError: ModelSetupError?
    var removeError: ModelSetupError?
    var filesAreGood = true
    var checksInstalled = false
    private(set) var facts: ModelFacts?
    private(set) var details: ModelProgressDetails?
    private(set) var current: ModelSetupState
    /// What a cancelled download goes back to.
    private let idle: ModelSetupState
    /// An install that was asked for and has not said anything yet.
    var holdsInstall = false
    private(set) var installCalls = 0
    private(set) var cancelCalls = 0
    private(set) var removeCalls = 0
    private(set) var checkCalls = 0
    private(set) var mobileDataAllowed: Bool?
    private let broadcaster = Broadcaster<ModelSetupState>()
    /// With `separate`, each model has its own state.
    private var separate: [ModelID: ModelSetupState]?
    private var broadcasters: [ModelID: Broadcaster<ModelSetupState>] = [:]
    private(set) var installed: [ModelID] = []

    /// Without `separate`, one state for Parakeet and Community-1. The others are not set up.
    private func isShared(_ model: ModelID) -> Bool {
        separate == nil && (model == ModelCatalogue.parakeetV3 || model == ModelCatalogue.speakers)
    }

    private func broadcaster(of model: ModelID) -> Broadcaster<ModelSetupState> {
        if isShared(model) { return broadcaster }
        if let found = broadcasters[model] { return found }
        let made = Broadcaster<ModelSetupState>()
        broadcasters[model] = made
        return made
    }

    func set(_ state: ModelSetupState, of model: ModelID) {
        if isShared(model) { return set(state) }
        separate = (separate ?? [:]).merging([model: state]) { $1 }
        broadcaster(of: model).send(state)
    }

    init(_ state: ModelSetupState = .notInstalled, staged: Int64 = 0, separate: [ModelID: ModelSetupState]? = nil) {
        self.separate = separate
        current = state
        idle = state == .updateRequired ? .updateRequired : .notInstalled
        // The real catalogue's facts: reading it needs no connection.
        let pinned = (try? ModelCatalogue.bundled())?[ModelCatalogue.parakeetV3]
        if let pinned {
            let total = pinned.totalSizeBytes
            facts = ModelFacts(
                name: pinned.name, purpose: pinned.purpose, downloadBytes: total,
                source: pinned.sourceDescription, revision: String(pinned.revision.prefix(7)),
                license: pinned.license, attribution: pinned.attribution
            )
            details = ModelProgressDetails(
                stagedBytes: staged, totalBytes: total, neededBytes: total * 2 - staged + 200_000_000,
                installedRevision: state == .ready ? pinned.revision : nil
            )
        }
    }

    func script(install: [ModelSetupState], error: ModelSetupError? = nil) { installScript = install; installError = error }
    func setHoldsInstall(_ holds: Bool) { holdsInstall = holds }
    func setRemoveError(_ error: ModelSetupError?) { removeError = error }
    func setFacts(_ change: @Sendable (inout ModelFacts) -> Void) { if var facts { change(&facts); self.facts = facts } }
    func setDetails(_ change: @Sendable (inout ModelProgressDetails) -> Void) { if var details { change(&details); self.details = details } }
    func set(_ state: ModelSetupState) { current = state; broadcaster.send(state) }

    func setChecksInstalled(_ checks: Bool) { checksInstalled = checks }
    func isCheckingInstalled(_ model: ModelID) -> Bool { checksInstalled }
    func models() -> [ModelDescriptor] { (try? ModelCatalogue.bundled())?.models.map(\.descriptor) ?? [] }
    /// Every time the state of a model was asked for.
    private(set) var stateReads: [ModelID] = []
    func state(of model: ModelID) -> ModelSetupState {
        stateReads.append(model)
        return isShared(model) ? current : separate?[model] ?? .notInstalled
    }
    func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { broadcaster(of: model).stream(initial: state(of: model)) }
    func install(_ model: ModelID) async throws(ModelSetupError) {
        installCalls += 1
        installed.append(model)
        while holdsInstall { try? await Task.sleep(for: .milliseconds(5)) }
        for state in installScript { set(state, of: model) }
        if let installError { throw installError }
    }
    func cancel(_ model: ModelID) {
        cancelCalls += 1
        if !isShared(model), state(of: model).isUsable { return }
        set(idle, of: model)
    }
    func remove(_ model: ModelID) async throws(ModelSetupError) {
        removeCalls += 1
        if let removeError { throw removeError }
        removed.append(model)
        details?.stagedBytes = 0
        set(.notInstalled, of: model)
    }
    func installedLocation(of model: ModelID) -> URL? { nil }

    /// The script is about Parakeet. Another model has its own facts and shares the states.
    private func pinned(_ model: ModelID) -> PinnedModel? {
        model == ModelCatalogue.parakeetV3 ? nil : (try? ModelCatalogue.bundled())?[model]
    }
    func facts(for model: ModelID, deviceName: String) -> ModelFacts? {
        guard let pinned = pinned(model) else { return facts }
        return ModelFacts(
            name: pinned.name, purpose: pinned.purpose, downloadBytes: pinned.totalSizeBytes, source: pinned.sourceDescription,
            revision: String(pinned.revision.prefix(7)), license: pinned.license, attribution: pinned.attribution
        )
    }
    func progressDetails(of model: ModelID) -> ModelProgressDetails? {
        guard let pinned = pinned(model), var details else { return details }
        details.totalBytes = pinned.totalSizeBytes
        if let part = parts[model] { details.stagedBytes = part }
        details.neededBytes = pinned.totalSizeBytes * 2 + 200_000_000
        return details
    }
    func checkFiles(of model: ModelID) async throws(ModelSetupError) -> Bool {
        checkCalls += 1
        set(.verifying)
        set(filesAreGood ? .ready : .failed(code: "MODEL_VERIFICATION_FAILED", message: "A file is damaged."))
        if !filesAreGood { throw .verificationFailed(file: "file") }
        return true
    }
    func setMobileDataAllowed(_ allowed: Bool) { mobileDataAllowed = allowed }

    private(set) var deletedParts: [ModelID] = []
    private var parts: [ModelID: Int64] = [:]
    private(set) var removed: [ModelID] = []
    /// What is staged of a model that is not Parakeet.
    func set(staged: Int64, of model: ModelID) { parts[model] = staged }
    func deletePartial(of model: ModelID) async throws(ModelSetupError) {
        if let removeError { throw removeError }
        deletedParts.append(model)
        parts[model] = nil
        if model == ModelCatalogue.parakeetV3 { details?.stagedBytes = 0 }
    }
}

actor ScriptedSpeech: SpeechLanguageSetup {
    nonisolated let isDeviceSupported: Bool
    static let languages = ["de-DE", "en-GB", "en-US", "es-ES", "fr-FR", "it-IT", "ja-JP", "ko-KR", "pt-BR", "zh-CN"]
    private var installScript: [ModelSetupState]
    private(set) var current: ModelSetupState
    private(set) var installCalls: [String] = []
    private(set) var cancelCalls = 0
    private(set) var releaseCalls = 0
    private let broadcaster = Broadcaster<ModelSetupState>()

    private var reserved: [String] = []
    func set(reserved: [String]) { self.reserved = reserved }
    func reservedLanguages() -> [String] { reserved }

    init(_ state: ModelSetupState = .notInstalled, install: [ModelSetupState] = [.ready], isDeviceSupported: Bool = true) {
        current = state
        installScript = install
        self.isDeviceSupported = isDeviceSupported
    }

    static func has(_ language: String) -> Bool { languages.contains { LanguageNames.base($0) == LanguageNames.base(language) } }

    func descriptor(for language: String) -> ModelDescriptor? {
        guard Self.has(language) else { return nil }
        return ModelDescriptor(
            id: ModelID(rawValue: "apple-speech-\(language)"), name: "Apple Speech: \(LanguageNames.name(language))",
            purpose: "", kind: .systemAsset, downloadSize: nil, source: "Apple", revision: nil, license: nil, attribution: nil
        )
    }
    func stateStream(for language: String) -> AsyncStream<ModelSetupState> { broadcaster.stream(initial: current) }
    func set(_ state: ModelSetupState) { current = state; broadcaster.send(state) }
    func install(language: String) async throws(ModelSetupError) {
        installCalls.append(language)
        for state in installScript { set(state) }
        if case .failed(_, let message) = current { throw .downloadFailed(message) }
    }
    func cancel(language: String) { cancelCalls += 1; set(.notInstalled) }
    func release(language: String) { releaseCalls += 1; set(.notInstalled) }
}

actor ScriptedTranscription: TranscriptionService {
    /// Answers in place of the usual rules.
    private var overrides: [EngineID: EngineAvailability]
    private let models: ScriptedModelStore
    private let speech: ScriptedSpeech
    private(set) var enqueued = 0
    /// In place of what the scripted system offers.
    private var appleLanguages: [String]?

    init(models: ScriptedModelStore, speech: ScriptedSpeech, overrides: [EngineID: EngineAvailability] = [:]) {
        self.models = models
        self.speech = speech
        self.overrides = overrides
    }

    func set(_ availability: EngineAvailability?, for engine: EngineID) { overrides[engine] = availability }
    func setAppleLanguages(_ languages: [String]?) { appleLanguages = languages }

    func engines() -> [EngineDescriptor] {
        [
            EngineDescriptor(
                id: .appleSpeech, name: "Apple Speech",
                summary: "Apple's speech model, running on this device. Needs a language model from Apple once per language.",
                languages: speech.isDeviceSupported ? appleLanguages ?? ScriptedSpeech.languages : [], requiredModel: nil
            ),
            EngineDescriptor(
                id: .parakeetV3, name: "Parakeet v3",
                summary: "Runs on this device after a one-time download. Detects 25 European languages by itself.",
                languages: [], requiredModel: ModelCatalogue.parakeetV3
            ),
            EngineDescriptor(
                id: .tinyASR, name: "TinyASR", summary: "Runs on this device after a download for the language.",
                languages: TinyASRLanguage.offered.map(\.language), requiredModel: nil
            ),
        ]
    }

    func requiredModel(of engine: EngineID, language: String?) -> ModelID? {
        switch engine {
        case .parakeetV3: ModelCatalogue.parakeetV3
        case .tinyASR: TinyASRLanguage.entry(for: language)?.model
        default: nil
        }
    }

    func availability(of engine: EngineID, language: String?) async -> EngineAvailability {
        if let override = overrides[engine] { return override }
        if engine == .tinyASR {
            guard let entry = TinyASRLanguage.entry(for: language) else { return .unsupportedLanguage }
            return await models.state(of: entry.model) == .ready ? .ready : .needsSetup
        }
        if engine == .appleSpeech {
            guard speech.isDeviceSupported else {
                return .unsupportedDevice(reason: "This device cannot run Apple's on-device speech model.")
            }
            if let language, !ScriptedSpeech.has(language) { return .unsupportedLanguage }
            return await speech.current == .ready ? .ready : .needsSetup
        }
        let european: Set = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt",
                             "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
        if let language, !european.contains(LanguageNames.base(language)) { return .unsupportedLanguage }
        return await models.current == .ready ? .ready : .needsSetup
    }

    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) { enqueued += 1 }
    func cancel(_ id: RecordingID) {}
    func dropJobIfDeleted(_ id: RecordingID) {}
    func resumePending() {}
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) -> TranscriptionJobState? { nil }
    func jobStates() -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> { AsyncStream { $0.finish() } }
}

actor ScriptedBackup: BackupSettingApplying {
    private(set) var applied: [Bool] = []
    private var fails = false
    func setFails(_ fails: Bool) { self.fails = fails }
    func setIncludedInDeviceBackup(_ included: Bool) throws {
        if fails { throw LibraryError.writeFailed("scripted") }
        applied.append(included)
    }
}

actor ScriptedStorage: StorageReporting {
    private var free: Int64?
    private var exports = ExportedFiles(count: 3, bytes: 1_300_000)
    private var recentlyDeleted: Int64? = 84_600_000
    private var deletionFails = false
    private(set) var deletions = 0
    init(free: Int64? = 48_000_000_000) { self.free = free }
    func set(exports: ExportedFiles, deletionFails: Bool = false) { self.exports = exports; self.deletionFails = deletionFails }
    func exportedFiles() -> ExportedFiles { exports }
    func deleteExportedFiles() throws {
        deletions += 1
        if deletionFails { throw CocoaError(.fileWriteNoPermission) }
        exports = ExportedFiles()
    }
    func setFree(_ free: Int64?) { self.free = free }
    func usage() -> StorageUsage { StorageUsage(recordings: 212_400_000, recentlyDeleted: recentlyDeleted, models: 0, exports: exports.bytes, free: free) }
    func freeBytes() -> Int64? { free }
    func prepareExports() {}
}

@MainActor
final class ScriptedAuthenticator: DeviceOwnerAuthenticating {
    var available: AuthenticationMethod
    /// Answers in order. With none left, the prompt counts as cancelled.
    var answers: [AuthenticationOutcome]
    private(set) var asked: [AuthenticationPolicy] = []

    init(_ available: AuthenticationMethod = .biometrics(name: "Face ID"), answers: [AuthenticationOutcome] = []) {
        self.available = available
        self.answers = answers
    }

    func method() -> AuthenticationMethod { available }
    func authenticate(with policy: AuthenticationPolicy, reason: String) async -> AuthenticationOutcome {
        asked.append(policy)
        return answers.isEmpty ? .cancelled : answers.removeFirst()
    }
}

struct ScriptedRecorder: Recorder {
    var current = RecorderStatus.idle
    func status() async -> RecorderStatus { current }
    func statusStream() async -> AsyncStream<RecorderStatus> { AsyncStream { $0.yield(current) } }
    func levelStream() async -> AsyncStream<AudioLevel> { AsyncStream { $0.finish() } }
    func eventStream() async -> AsyncStream<RecorderEvent> { AsyncStream { $0.finish() } }
    func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID { throw .microphoneDenied }
    func pause() async throws(RecorderError) {}
    func resume() async throws(RecorderError) {}
    func addMarker() async {}
    func markIfRecording() async -> MarkResult { .notMarked(current.phase) }
    func stop() async throws(RecorderError) -> StoppedRecording { throw .noAudio }
    func discard() async throws(RecorderError) {}
    func recoverableCaptures() async -> [RecoverableCapture] { [] }
    func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording { throw .noAudio }
    func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {}
    func keptCaptures() async -> KeptCaptures { KeptCaptures() }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) async throws(RawAudioExportError) -> RawAudioExport { throw .notFound }
}

/// An empty library.
struct EmptyLibrary: RecordingLibrary {
    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState { .notSaved }
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws {}
    func recordings() async throws -> [Recording] { [] }
    func recording(_ id: RecordingID) async throws -> Recording? { nil }
    func changes() async -> AsyncStream<LibraryChange> {
        AsyncStream {
            $0.yield(.reloaded)
            $0.finish()
        }
    }
    func rename(_ id: RecordingID, to title: String) async throws { throw LibraryError.notFound(id) }
    func delete(_ id: RecordingID) async throws { throw LibraryError.notFound(id) }
    func recentlyDeleted() async throws -> [DeletedRecording] { [] }
    func restore(_ id: DeletedRecordingID) async throws -> RecordingID { throw LibraryError.notInRecentlyDeleted(id) }
    func deletePermanently(_ id: DeletedRecordingID) async throws { throw LibraryError.notInRecentlyDeleted(id) }
    func deletePermanently(_ ids: [DeletedRecordingID]) async throws {}
    func recentlyDeletedUnreadableCount() async throws -> Int { 0 }
    func purgeExpiredRecentlyDeleted() async throws -> Int { 0 }
    func recentlyDeletedByteCount() async throws -> Int64 { 0 }
    func setTag(_ tag: String?, for id: RecordingID) async throws { throw LibraryError.notFound(id) }
    func audioURL(for id: RecordingID) async throws -> URL { throw LibraryError.notFound(id) }
    func transcript(for id: RecordingID) async throws -> Transcript? { nil }
    func saveTranscript(_ transcript: Transcript, for id: RecordingID) async throws { throw LibraryError.notFound(id) }
    func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) async throws { throw LibraryError.notFound(id) }
    func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) async throws { throw LibraryError.notFound(id) }
    func search(_ query: String) async throws -> SearchResult { SearchResult(hits: []) }
    func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) async throws -> URL { throw LibraryError.notFound(id) }
    func commit(_ capture: FinishedCapture) async throws -> RecordingID { throw LibraryError.writeFailed("scripted") }
    func attention() async -> LibraryAttention { LibraryAttention() }
    func unreadableRecentlyDeleted() async throws -> [UnreadableDeletedEntry] { [] }
    func removeUnreadableDeleted(_ id: DeletedRecordingID) async throws { throw LibraryError.notInRecentlyDeleted(id) }
}

struct NoAudioDecoder: AudioFileDecoding {
    func openReader(for url: URL) throws -> any AudioFileReader { throw CocoaError(.fileNoSuchFile) }
}

/// Everything the screens need, scripted.
@MainActor
struct SettingsScript {
    let preferences: AppPreferences
    let models: ScriptedModelStore
    let speech: ScriptedSpeech
    let backup = ScriptedBackup()
    let storage: ScriptedStorage
    let services: AppServices
    let dependencies: SettingsDependencies

    init(
        models: ScriptedModelStore = ScriptedModelStore(),
        speech: ScriptedSpeech = ScriptedSpeech(),
        storage: ScriptedStorage = ScriptedStorage(),
        recorder: RecorderStatus = .idle,
        authenticator: ScriptedAuthenticator = ScriptedAuthenticator(),
        work: any WorkQueueService = NoWork(),
        prepare: (AppPreferences) -> Void = { _ in }
    ) {
        // Its own empty defaults, never the app's.
        let suite = "scripted-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        preferences = AppPreferences(defaults: defaults)
        prepare(preferences)
        self.models = models
        self.speech = speech
        self.storage = storage
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        services = AppServices(
            recorder: ScriptedRecorder(current: recorder), library: EmptyLibrary(),
            transcription: ScriptedTranscription(models: models, speech: speech), models: models,
            audioDecoder: NoAudioDecoder(), directories: AppDirectories(root: folder, exports: folder.appendingPathComponent("Exports")), work: work
        )
        dependencies = SettingsDependencies(
            modelDetails: models, speech: speech, backup: backup, storage: storage,
            appLock: AppLockController(preferences: preferences, authenticator: authenticator)
        )
    }
}
#endif
