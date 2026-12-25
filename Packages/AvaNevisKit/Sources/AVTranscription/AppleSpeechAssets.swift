import AVCore
import Foundation
import Speech

/// What the system says about a speech language asset.
enum SpeechAssetStatus: Sendable { case unsupported, notInstalled, downloading, installed }

/// The system calls behind `AppleSpeechAssets`, so its logic can be tested
/// without touching the real assets of the machine.
protocol SpeechAssetSystem: Sendable {
    var isAvailable: Bool { get }
    func supportedLocales() async -> [Locale]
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
    private var installs: [String: Task<Void, any Error>] = [:]
    /// What this object knows beyond the system's status: progress and failures.
    private var overrides: [String: ModelSetupState] = [:]
    private var broadcasters: [String: Broadcaster<ModelSetupState>] = [:]

    public init() { self.init(system: SystemSpeechAssets()) }

    init(system: any SpeechAssetSystem) { self.system = system }

    /// Whether this device can run Apple's on-device speech model at all.
    public nonisolated var isDeviceSupported: Bool { system.isAvailable }

    /// The languages the system offers on this device, as BCP 47 codes.
    public func supportedLanguages() async -> [String] {
        await system.supportedLocales().map { $0.identifier(.bcp47) }.sorted()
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
    /// is the consent point.
    public func install(language: String) async throws(ModelSetupError) {
        guard let locale = await locale(for: language) else {
            throw .unknownModel(ModelID(rawValue: "apple-speech-\(language)"))
        }
        let key = locale.identifier
        guard installs[key] == nil else { throw .busy }
        set(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0), for: locale)
        let task = Task { [system] in
            try await system.install(locale) { fraction in
                Task { await self.progressed(fraction, locale: locale) }
            }
            try Task.checkCancellation()
        }
        installs[key] = task
        let result = await task.result
        installs[key] = nil
        overrides[key] = nil
        do {
            try result.get()
        } catch {
            if task.isCancelled {
                broadcaster(locale).send(await state(of: locale))
                throw .cancelled
            }
            let message = Self.message(for: error)
            set(.failed(code: "APPLE_SPEECH_INSTALL_FAILED", message: message), for: locale)
            throw .downloadFailed(message)
        }
        broadcaster(locale).send(await state(of: locale))
    }

    /// Stops waiting for an install. The system may still finish a download that
    /// it shares with other apps.
    public func cancel(language: String) async {
        guard let locale = await locale(for: language) else { return }
        installs[locale.identifier]?.cancel()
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

    private func progressed(_ fraction: Double, locale: Locale) {
        guard installs[locale.identifier] != nil else { return }
        set(.downloading(receivedBytes: 0, totalBytes: nil, fraction: min(max(fraction, 0), 1)), for: locale)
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
