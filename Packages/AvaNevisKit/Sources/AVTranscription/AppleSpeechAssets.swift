import AVCore
import Foundation
import Speech
import Synchronization

/// What the system says about a speech language asset.
enum SpeechAssetStatus: Sendable { case unsupported, notInstalled, downloading, installed }

/// The system calls behind `AppleSpeechAssets`, so its logic can be tested
/// without touching the real assets of the machine.
protocol SpeechAssetSystem: Sendable {
    var isAvailable: Bool { get }
    func supportedLocales() async -> [Locale]
    /// The languages this app has a claim on.
    func reservedLocales() async -> [Locale]
    func supportedLocale(for language: String?) async -> Locale?
    func status(of locale: Locale) async -> SpeechAssetStatus
    /// Downloads and installs. The only call here that opens a connection.
    func install(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws
    func release(_ locale: Locale) async
}

/// Setup of Apple's speech language models: the same states as a downloaded
/// model, for an asset that iOS downloads and manages.
///
/// Nothing is downloaded unless `install(language:)` is called, and the app calls
/// that only after the user agreed. Asking for a state or transcribing never
/// starts an install.
public actor AppleSpeechAssets {
    private let system: any SpeechAssetSystem
    /// The install running for each language. Its `id` tells its late progress
    /// reports from those of a newer one.
    private var installs: [String: (id: UUID, turn: Int, task: Task<Void, any Error>)] = [:]
    /// What this object knows beyond the system's status: progress and failures.
    private var overrides: [String: ModelSetupState] = [:]
    private var broadcasters: [String: Broadcaster<ModelSetupState>] = [:]
    /// Installs and cancels are counted when they are asked for, and finding the language can hold
    /// one up. A cancel ends only what was asked for before it.
    private var lastTurn = 0
    /// The last cancel of each language, as asked for and as found.
    private var cancels: [String: Int] = [:]

    public init() { self.init(system: SystemSpeechAssets()) }

    init(system: any SpeechAssetSystem) { self.system = system }

    /// Whether this device can run Apple's on-device speech model at all.
    public nonisolated var isDeviceSupported: Bool { system.isAvailable }

    /// The languages the system offers on this device, as BCP 47 codes.
    public func supportedLanguages() async -> [String] {
        await system.supportedLocales().map { $0.identifier(.bcp47) }.sorted()
    }

    /// The languages whose pack this app has claimed, also in an earlier version, as BCP 47
    /// codes.
    public func reservedLanguages() async -> [String] {
        await system.reservedLocales().map { $0.identifier(.bcp47) }.sorted()
    }

    /// For the consent screen. `nil` when the system does not have the language.
    public func descriptor(for language: String) async -> ModelDescriptor? {
        guard let locale = await system.supportedLocale(for: language) else { return nil }
        let code = locale.identifier(.bcp47)
        let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? code
        return ModelDescriptor(
            id: ModelID(rawValue: "apple-speech-\(code)"),
            name: "Apple Speech: \(name)",
            purpose: "Transcribes \(name) on this device. Apple provides the language pack and does not state its size. Once it is installed, the system keeps it up to date by itself.",
            kind: .systemAsset,
            downloadSize: nil,
            source: "Apple",
            revision: nil,
            license: nil,
            attribution: nil
        )
    }

    public func state(for language: String) async -> ModelSetupState {
        guard let locale = await locale(for: language) else { return Self.unsupported }
        return await state(of: locale)
    }

    /// A new stream for each caller. It starts with the current state.
    public func stateStream(for language: String) async -> AsyncStream<ModelSetupState> {
        guard let locale = await locale(for: language) else {
            return AsyncStream { $0.yield(Self.unsupported); $0.finish() }
        }
        // Subscribe before asking, so no change falls in between.
        let changes = broadcaster(locale).stream()
        let initial = await state(of: locale)
        return AsyncStream { continuation in
            continuation.yield(initial)
            let task = Task {
                for await state in changes { continuation.yield(state) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Downloads and installs the language. Call only after the user agreed: this
    /// is the consent point. Cancelling the calling task cancels the install, so a
    /// caller that only shows the progress must not be the one that waits here.
    public func install(language: String) async throws(ModelSetupError) {
        let turn = nextTurn()
        guard let locale = await locale(for: language) else {
            throw .unknownModel(ModelID(rawValue: "apple-speech-\(language)"))
        }
        let key = locale.identifier
        guard installs[key] == nil else { throw .busy }
        // Nothing may start for a caller that has already given up.
        guard !Task.isCancelled, [Self.code(language), key].allSatisfy({ cancels[$0, default: 0] < turn }) else { throw .cancelled }
        set(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0), for: locale)
        let id = UUID()
        let steps = ProgressSteps()
        let task = Task { [system] in
            try await system.install(locale) { fraction in
                guard let fraction = steps.next(fraction) else { return }
                Task { await self.progressed(fraction, locale: locale, install: id) }
            }
            try Task.checkCancellation()
        }
        installs[key] = (id, turn, task)
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        if case .failure(let error) = result, !task.isCancelled {
            let message = Self.message(for: error)
            installs[key] = nil
            set(.failed(code: "APPLE_SPEECH_INSTALL_FAILED", message: message), for: locale)
            throw .downloadFailed(message)
        }
        // Over only when its last state is known, or that could be sent after the first one
        // of a newer install.
        let last = await systemState(of: locale)
        installs[key] = nil
        overrides[key] = nil
        broadcaster(locale).send(last)
        if case .failure = result { throw .cancelled }
    }

    /// Stops waiting for an install. The system may still finish a download that
    /// it shares with other apps.
    public func cancel(language: String) async {
        let turn = nextTurn()
        cancels[Self.code(language)] = turn
        guard let locale = await locale(for: language) else { return }
        let key = locale.identifier
        // An install may still be looking for the same pack under another name.
        cancels[key] = max(turn, cancels[key, default: 0])
        if let install = installs[key], install.turn < turn { install.task.cancel() }
    }

    private func nextTurn() -> Int {
        lastTurn += 1
        return lastTurn
    }

    /// Gives up this app's claim on the language. The system deletes the files
    /// later, when no other app uses them, so the state may stay `ready` for a while.
    public func release(language: String) async {
        guard let locale = await locale(for: language) else { return }
        await system.release(locale)
        overrides[locale.identifier] = nil
        broadcaster(locale).send(await state(of: locale))
    }

    // MARK: For the engine

    func locale(for language: String?) async -> Locale? { await system.supportedLocale(for: language) }

    func state(of locale: Locale) async -> ModelSetupState {
        if let override = overrides[locale.identifier] { return override }
        let state = await systemState(of: locale)
        // An install may have begun in the meantime.
        return overrides[locale.identifier] ?? state
    }

    private func systemState(of locale: Locale) async -> ModelSetupState {
        switch await system.status(of: locale) {
        case .installed: return .ready
        case .downloading: return .downloading(receivedBytes: 0, totalBytes: nil, fraction: 0)
        case .notInstalled: return .notInstalled
        case .unsupported: return Self.unsupported
        }
    }

    /// The system refused the asset although it called it installed. The app can
    /// lose its claim on an asset that was not used for a while. The user sets it
    /// up again; nothing is installed behind their back.
    func assetWasRefused(_ locale: Locale) { set(.notInstalled, for: locale) }

    private func progressed(_ fraction: Double, locale: Locale, install id: UUID) {
        guard installs[locale.identifier]?.id == id else { return }
        // Reports can arrive out of order; the bar never goes back.
        if case .downloading(_, _, let shown)? = overrides[locale.identifier], fraction <= shown { return }
        set(.downloading(receivedBytes: 0, totalBytes: nil, fraction: fraction), for: locale)
    }

    private func set(_ state: ModelSetupState, for locale: Locale) {
        overrides[locale.identifier] = state
        broadcaster(locale).send(state)
    }

    private func broadcaster(_ locale: Locale) -> Broadcaster<ModelSetupState> {
        if let existing = broadcasters[locale.identifier] { return existing }
        let new = Broadcaster<ModelSetupState>()
        broadcasters[locale.identifier] = new
        return new
    }

    /// "en_US" and "en-US" are one language.
    private static func code(_ language: String) -> String { Locale(identifier: language).identifier(.bcp47) }

    private static let unsupported = ModelSetupState.failed(
        code: "APPLE_SPEECH_UNSUPPORTED", message: "Apple’s speech model does not support this language on this device."
    )

    private static func message(for error: any Error) -> String {
        if (error as? SFSpeechError)?.code == .tooManyAssetLocalesAllocated {
            return "The system allows only a few languages per app. Remove one and try again."
        }
        return "The language pack could not be installed. Check your connection and free storage, then try again."
    }
}

/// Picks the progress reports of one install that are worth passing on: real
/// numbers, a visible step further than the last one, and the end.
final class ProgressSteps: Sendable {
    private let last = Mutex(0.0)

    func next(_ fraction: Double) -> Double? {
        guard fraction.isFinite else { return nil }
        let value = min(max(fraction, 0), 1)
        return last.withLock { last in
            guard value >= last + 0.01 || (value == 1 && last < 1) else { return nil }
            last = value
            return value
        }
    }
}

/// The calls that change what the app holds of the system's speech assets. Apart
/// from `SystemSpeechAssets` so that their order can be tested.
protocol SpeechAssetInventory: Sendable {
    /// The languages this app has a claim on. The system allows only a few per app.
    func reservedLocales() async -> [Locale]
    func reserve(_ locale: Locale) async throws
    /// Returns at once when the asset is already on the device.
    func downloadAndInstall(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws
    func release(_ locale: Locale) async
}

/// The real system. The order of the calls in `install` is tested with a fake
/// inventory. The rest is NOT PROVEN: never run, because a status or install call
/// may make the system fetch an asset.
///
/// API as in the iOS 27.3 SDK interface and Apple's documentation for
/// `AssetInventory` and `SpeechTranscriber`.
struct SystemSpeechAssets: SpeechAssetSystem {
    var inventory: any SpeechAssetInventory = SystemSpeechInventory()

    var isAvailable: Bool { SpeechTranscriber.isAvailable }

    func supportedLocales() async -> [Locale] { await SpeechTranscriber.supportedLocales }

    func reservedLocales() async -> [Locale] { await inventory.reservedLocales() }

    func supportedLocale(for language: String?) async -> Locale? {
        let locale = language.map { Locale(identifier: $0) } ?? .current
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    func status(of locale: Locale) async -> SpeechAssetStatus {
        switch await AssetInventory.status(forModules: [AppleSpeechEngine.transcriber(for: locale)]) {
        case .unsupported: .unsupported
        case .supported: .notInstalled
        case .downloading: .downloading
        case .installed: .installed
        @unknown default: .notInstalled
        }
    }

    func install(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        // A claim from an earlier install is the user's, and stays whatever happens here.
        let code = locale.identifier(.bcp47)
        let wasReserved = await inventory.reservedLocales().contains { $0.identifier(.bcp47) == code }
        // The app's claim on the language. The install request makes it too, but not
        // when another app has already installed the asset.
        try await inventory.reserve(locale)
        do {
            try Task.checkCancellation()
            try await inventory.downloadAndInstall(locale, progress: progress)
        } catch {
            // Only an installed language can be removed in Settings, so a claim left
            // behind here would use up one of the few places for good. In a task of
            // its own, because this one may be cancelled.
            if !wasReserved { await Task { [inventory] in await inventory.release(locale) }.value }
            throw error
        }
    }

    func release(_ locale: Locale) async { await inventory.release(locale) }
}

/// NOT PROVEN, as above: nothing here has run.
private struct SystemSpeechInventory: SpeechAssetInventory {
    func reservedLocales() async -> [Locale] { await AssetInventory.reservedLocales }

    func reserve(_ locale: Locale) async throws { try await AssetInventory.reserve(locale: locale) }

    func downloadAndInstall(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(
            supporting: [AppleSpeechEngine.transcriber(for: locale)]
        ) else { return }
        let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
            progress(value.fractionCompleted)
        }
        defer { observation.invalidate() }
        try await withTaskCancellationHandler {
            try await request.downloadAndInstall()
        } onCancel: {
            request.progress.cancel()
        }
    }

    func release(_ locale: Locale) async { await AssetInventory.release(reservedLocale: locale) }
}
