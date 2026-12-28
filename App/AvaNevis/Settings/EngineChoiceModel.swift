import AVCore
import SwiftUI

enum LanguageNames {
    static func name(_ code: String) -> String { Locale.current.localizedString(forIdentifier: code) ?? code }

    /// `en` for `en-GB`.
    static func base(_ code: String) -> String {
        Locale(identifier: code).language.languageCode?.identifier ?? code
    }

    /// The chosen language, or what happens without one.
    @MainActor static func value(of choices: any EngineChoices) -> String {
        if let language = choices.transcriptionLanguage { return name(language) }
        return choices.transcriptionEngine == .parakeetV3
            ? String(localized: "Detected automatically") : String(localized: "Not chosen")
    }

    /// The languages with a two-letter code: the ones people look for.
    static let common: [String] = Locale.LanguageCode.isoLanguageCodes
        .map(\.identifier)
        .filter { $0.count == 2 && Locale.current.localizedString(forLanguageCode: $0) != nil }
}

/// How an engine's availability is said. One place, so every case has words.
struct AvailabilityWording: Hashable {
    var text: String
    var tone: StatusLine.Tone
    var symbol: String?

    init(_ availability: EngineAvailability?, engine: EngineID, language: String?, deviceName: String) {
        switch availability {
        case nil:
            text = String(localized: "Checking")
            tone = .neutral
            symbol = "hourglass"
        case _ where engine == .appleSpeech && language == nil && !Self.isDeviceProblem(availability):
            // Without a choice the engine would use the device's language.
            text = String(localized: "Choose a language first")
            tone = .neutral
            symbol = "globe"
        case .ready:
            text = String(localized: "Ready on this \(deviceName)")
            tone = .success
        case .needsSetup:
            text = engine == .appleSpeech
                ? String(localized: "Needs a language pack first")
                : String(localized: "Needs a download first")
            tone = .neutral
            symbol = "arrow.down.circle"
        case .unsupportedLanguage:
            text = language.map { String(localized: "Doesn’t support \(LanguageNames.name($0))") }
                ?? String(localized: "Doesn’t support this language")
            tone = .warning
        case .unsupportedDevice(let reason):
            text = reason
            tone = .warning
        }
    }

    private static func isDeviceProblem(_ availability: EngineAvailability?) -> Bool {
        if case .unsupportedDevice = availability { true } else { false }
    }
}

/// Where an engine and a language are chosen: Settings for new recordings, or one file that
/// is imported.
@MainActor
protocol EngineChoices: AnyObject {
    var transcriptionEngine: EngineID? { get set }
    /// `nil` lets the engine detect the language.
    var transcriptionLanguage: String? { get set }
    var recordAudioOnly: Bool { get }
}

extension AppPreferences: EngineChoices {}

/// Runs one at a time, in the order asked, so an older and slower answer never
/// overwrites a newer one. A caller returns once its own work is done.
@MainActor
final class InTurn {
    private var last: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            await work()
        }
        last = task
        await task.value
    }
}

/// Which engine and language new recordings use. It only ever changes on a tap
/// and never downloads.
@MainActor
@Observable
final class EngineChoiceModel {
    enum Outcome: Hashable {
        case chosen
        /// The engine is chosen and must be set up before it can work.
        case needsSetup
        /// Nothing was changed yet: the engine needs a language first.
        case needsLanguage
        case unavailable
    }

    struct LanguageLists: Hashable {
        var supported: [String] = []
        var others: [String] = []
    }

    let deviceName: String
    private let transcription: any TranscriptionService
    private let preferences: any EngineChoices
    private let deviceLanguages: [String]
    @ObservationIgnored private let loading = InTurn()

    private(set) var engines: [EngineDescriptor] = []
    private(set) var availability: [EngineID: EngineAvailability] = [:]
    /// A language no engine on this device has: the chosen one, or without a
    /// choice the device's first.
    private(set) var unsupportedLanguage: String?

    init(
        transcription: any TranscriptionService,
        preferences: any EngineChoices,
        deviceName: String,
        deviceLanguages: [String] = Locale.preferredLanguages
    ) {
        self.transcription = transcription
        self.preferences = preferences
        self.deviceName = deviceName
        self.deviceLanguages = deviceLanguages
    }

    var chosen: EngineDescriptor? { engines.first { $0.id == preferences.transcriptionEngine } }

    func load() async { await loading.run { await self.read() } }

    private func read() async {
        let engines = await transcription.engines()
        var found: [EngineID: EngineAvailability] = [:]
        for engine in engines {
            found[engine.id] = await transcription.availability(of: engine.id, language: preferences.transcriptionLanguage)
        }
        var missing: String?
        if let language = preferences.transcriptionLanguage ?? deviceLanguages.first {
            var supported = false
            for engine in engines where await has(engine.id, language) { supported = true }
            if !supported, !engines.isEmpty { missing = language }
        }
        self.engines = engines
        availability = found
        unsupportedLanguage = missing
    }

    func wording(for engine: EngineID) -> AvailabilityWording {
        AvailabilityWording(
            availability[engine], engine: engine, language: preferences.transcriptionLanguage, deviceName: deviceName
        )
    }

    var unsupportedLanguageMessage: String? {
        unsupportedLanguage.map {
            String(localized: "\(LanguageNames.name($0)) isn’t supported on this \(deviceName) yet. Recordings are kept. The AvaNevis desktop app transcribes more languages, but recordings can’t be moved between devices yet.")
        }
    }

    /// What happens to new recordings with the choices as they are.
    var summary: String {
        if preferences.recordAudioOnly {
            return String(localized: "New recordings are saved without a transcript.")
        }
        guard let engine = preferences.transcriptionEngine else {
            return String(localized: "No engine chosen. New recordings are saved and wait until you choose one.")
        }
        let name = chosen?.name ?? engine.rawValue
        return switch availability[engine] {
        case nil:
            String(localized: "Checking \(name)…")
        case .ready:
            String(localized: "New recordings are transcribed on this \(deviceName) with \(name).")
        case .needsSetup:
            String(localized: "New recordings are saved and wait until \(name) is set up.")
        case .unsupportedLanguage, .unsupportedDevice:
            String(localized: "\(name) can’t transcribe with these settings. Recordings are still saved.")
        }
    }

    func choose(_ engine: EngineID) async -> Outcome {
        let language = preferences.transcriptionLanguage
        let current = await transcription.availability(of: engine, language: language)
        availability[engine] = current
        if case .unsupportedDevice = current { return .unavailable }
        if engine == .appleSpeech, language == nil { return .needsLanguage }
        switch current {
        case .ready:
            preferences.transcriptionEngine = engine
            return .chosen
        case .needsSetup:
            preferences.transcriptionEngine = engine
            return .needsSetup
        case .unsupportedLanguage, .unsupportedDevice:
            return .unavailable
        }
    }

    /// "No engine for now": recordings wait again.
    func chooseNone() { preferences.transcriptionEngine = nil }

    /// `nil` lets the engine detect the language. Apple Speech cannot, so for it
    /// the choice is not offered and not taken.
    func chooseLanguage(_ language: String?) async {
        guard language != nil || preferences.transcriptionEngine != .appleSpeech else { return }
        preferences.transcriptionLanguage = language
        await load()
    }

    /// The languages of one engine, or of all. An engine that detects languages
    /// lists none, so it is asked about each.
    func languages(for engine: EngineID?) async -> LanguageLists {
        let all = await transcription.engines()
        var codes = Set<String>()
        for descriptor in all where engine == nil || descriptor.id == engine {
            if descriptor.languages.isEmpty {
                for code in LanguageNames.common where await has(descriptor.id, code) { codes.insert(code) }
            } else {
                codes.formUnion(descriptor.languages)
            }
        }
        // "English (United Kingdom)" and "English (United States)" replace "English".
        let regional = Set(codes.filter { LanguageNames.base($0) != $0 }.map(LanguageNames.base))
        let supported = codes.subtracting(regional)
        let bases = Set(supported.map(LanguageNames.base))
        return LanguageLists(
            supported: Self.sorted(supported),
            others: Self.sorted(LanguageNames.common.filter { !bases.contains($0) })
        )
    }

    private func has(_ engine: EngineID, _ language: String) async -> Bool {
        switch await transcription.availability(of: engine, language: language) {
        case .ready, .needsSetup: true
        case .unsupportedLanguage, .unsupportedDevice: false
        }
    }

    private static func sorted(_ codes: some Sequence<String>) -> [String] {
        codes.map { ($0, LanguageNames.name($0)) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
            .map(\.0)
    }
}
