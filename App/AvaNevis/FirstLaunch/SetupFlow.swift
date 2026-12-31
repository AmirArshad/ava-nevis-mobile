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

    private let preferences: AppPreferences
    private let onFinished: @MainActor () -> Void

    init(preferences: AppPreferences, onFinished: @escaping @MainActor () -> Void) {
        self.preferences = preferences
        self.onFinished = onFinished
        path = Self.path(to: preferences.setupStep ?? .language)
    }

    var step: SetupStep { path.last ?? .language }

    static func path(to step: SetupStep) -> [SetupStep] { Array(SetupStep.allCases.dropFirst().prefix(step.number - 1)) }

    /// Goes on from `page`, done or skipped. A download's checks can end after the person went
    /// on, and a second tap can come while the next page slides in: neither skips a page.
    func next(from page: SetupStep) {
        guard page == step else { return }
        if let next = page.next { path.append(next) } else { finish() }
    }

    /// A recording is open. It is never hidden behind another page.
    func showRecording() {
        guard step != .tryOut, !preferences.firstLaunchDone else { return }
        path = Self.path(to: .tryOut)
    }

    /// From any page. Nothing is cancelled and nothing more is saved.
    func finish() {
        guard !preferences.firstLaunchDone else { return }
        preferences.firstLaunchDone = true
        preferences.setupStep = nil
        onFinished()
    }
}

/// What the language page offers, and the one that is checked.
struct SetupLanguages: Equatable {
    /// The phone's languages that can be transcribed here, in its order, then any other choice.
    var rows: [String]
    /// `nil`: nothing fits, and the person has to look for a language.
    var checked: String?

    /// - Parameter picked: tapped on the page.
    init(preferred: [String], picked: String?, settings: LanguageSettings, table: EngineTable) {
        rows = LanguageNames.ofPhone(preferred, table: table).filter { !table.isUnsupported($0) }
        checked = picked ?? settings.usual ?? rows.first
        for language in [settings.usual, picked].compactMap(\.self) where !rows.contains(language) { rows.append(language) }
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
