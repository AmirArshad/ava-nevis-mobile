import AVCore
import SwiftUI

/// Where the first setup is. It holds no download and starts none.
@MainActor
@Observable
final class SetupFlow {
    /// The pages after the first one. The one on screen is kept, so that a new launch goes on
    /// there, with the earlier ones behind it.
    var path: [SetupStep] {
        didSet { if !preferences.firstLaunchDone, preferences.setupStep != step { preferences.setupStep = step } }
    }
    /// Tapped on the language page, and not saved yet.
    var pickedLanguage: String?

    /// One-recording override set by "Record without transcription" on Screen 2.
    /// Never changes global `preferences.recordAudioOnly`.
    var recordWithoutTranscription: Bool {
        get { preferences.setupRecordWithoutTranscription }
        set { preferences.setupRecordWithoutTranscription = newValue }
    }

    /// True while a legacy `.summaries` step is waiting for recorder status before finishing or
    /// revealing an open recording.
    private(set) var awaitsLegacyMigration: Bool

    private let preferences: AppPreferences
    private let onFinished: @MainActor (SetupDestination?) -> Void

    init(preferences: AppPreferences, onFinished: @escaping @MainActor (SetupDestination?) -> Void) {
        self.preferences = preferences
        self.onFinished = onFinished
        awaitsLegacyMigration = !preferences.firstLaunchDone && preferences.setupStep == .summaries
        path = Self.path(to: preferences.setupStep ?? .language)
    }

    convenience init(preferences: AppPreferences, onFinished: @escaping @MainActor () -> Void) {
        self.init(preferences: preferences) { _ in onFinished() }
    }

    var step: SetupStep { path.last ?? .language }

    /// Maps a stored step (including legacy 5-step values) onto the 3-step first-launch sequence.
    /// A stored `.summaries` completes onboarding once outside `View.body` when no recording is open.
    static func restoredStep(for stored: SetupStep?) -> SetupStep {
        switch stored {
        case nil, .language: .language
        case .speech: .speech
        case .speakers, .tryOut, .summaries: .tryOut
        }
    }

    static func path(to step: SetupStep) -> [SetupStep] {
        let target = restoredStep(for: step)
        guard let index = SetupStep.firstLaunchSteps.firstIndex(of: target) else { return [] }
        return Array(SetupStep.firstLaunchSteps.dropFirst().prefix(index))
    }

    /// Migrates legacy stored steps safely outside `View.body`.
    /// An open recording always takes precedence and shows `.tryOut`.
    func migrateIfNeeded(hasOpenRecording: Bool) {
        defer { awaitsLegacyMigration = false }
        guard !preferences.firstLaunchDone else { return }
        if hasOpenRecording {
            showRecording()
        } else if preferences.setupStep == .summaries {
            finish()
        } else if preferences.setupStep == .speakers {
            preferences.setupStep = .tryOut
        }
    }

    /// Goes on from `page`, done or skipped. A download's checks can end after the person went
    /// on, and a second tap can come while the next page slides in: neither skips a page or alters
    /// a choice made after leaving `page`.
    func next(from page: SetupStep, withoutTranscription: Bool? = nil) {
        guard page == step else { return }
        if let withoutTranscription { recordWithoutTranscription = withoutTranscription }
        if let next = page.nextFirstLaunch { path.append(next) } else { finish(opening: nil) }
    }

    /// A recording is open. It is never hidden behind another page.
    func showRecording() {
        guard !preferences.firstLaunchDone else { return }
        awaitsLegacyMigration = false
        if step != .tryOut {
            path = Self.path(to: .tryOut)
        } else if preferences.setupStep != .tryOut {
            preferences.setupStep = .tryOut
        }
    }

    /// From any page. Nothing is cancelled and nothing more is saved.
    func finish(opening destination: SetupDestination? = nil) {
        guard !preferences.firstLaunchDone else { return }
        preferences.firstLaunchDone = true
        preferences.setupStep = nil
        preferences.setupRecordWithoutTranscription = false
        onFinished(destination)
    }
}

/// Optional destination requested when finishing first-launch onboarding.
enum SetupDestination: Equatable {
    case library(HistorySelection)
    case importTab
}

/// Pure hand-off decision when first-launch onboarding finishes and its cover dismisses.
struct SetupFinishRoute: Equatable {
    enum Action: Equatable {
        case openLibrary(HistorySelection)
        case openImport
        case showRecord
        /// An external recording start request already owns the Record tab.
        case keepExternalStart
    }

    var action: Action
    /// Only check deferred shared-file arrivals when onboarding did not choose a Library or Import destination.
    var shouldActOnArrivals: Bool
    /// Clear any queued Import tab switch so arrivals stay badged or Import opens without double-switching.
    var shouldClearTabSwitch: Bool

    static func hasExternalStart(
        requestIsUnderWay: Bool, recordControls: RecordDisplay.Controls?, recordIsBeginning: Bool = false
    ) -> Bool {
        requestIsUnderWay || recordIsBeginning || (recordControls != nil && recordControls != .start)
    }

    static func canSwitchToImport(firstLaunchDone: Bool, didFinishSetup: Bool) -> Bool {
        firstLaunchDone && !didFinishSetup
    }

    static func resolve(destination: SetupDestination?, hasExternalStart: Bool) -> SetupFinishRoute {
        if hasExternalStart {
            return SetupFinishRoute(action: .keepExternalStart, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        }
        switch destination {
        case .library(let selection):
            return SetupFinishRoute(action: .openLibrary(selection), shouldActOnArrivals: false, shouldClearTabSwitch: true)
        case .importTab:
            return SetupFinishRoute(action: .openImport, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        case nil:
            return SetupFinishRoute(action: .showRecord, shouldActOnArrivals: true, shouldClearTabSwitch: false)
        }
    }
}

/// What the language page suggests and selects.
struct SetupLanguages: Equatable {
    /// `nil`: nothing supported fits yet, and the person can choose a language.
    var selected: String?

    /// Precedence: explicit pending pick, saved usual language, first supported preferred phone
    /// language, or `nil`.
    init(preferred: [String], picked: String?, settings: LanguageSettings, table: EngineTable) {
        selected = picked
            ?? settings.usual
            ?? LanguageNames.ofPhone(preferred, table: table).first { table.engine(for: $0) != nil }
    }

    /// Makes `language` the usual one. The others stay, and what was not changed goes on as it is.
    @MainActor static func save(_ language: String, in preferences: AppPreferences) {
        var settings = preferences.languages
        // An earlier version could keep a language without anything to transcribe it.
        let wantedNothing = settings.kept.map { $0.engine == nil } ?? false
        guard settings.usual != language || wantedNothing else { return }
        settings.add(language)
        settings.setUsual(language)
        preferences.languages = settings
    }
}
