import AVCore
import Foundation

enum LanguageNames {
    static func name(_ code: String) -> String { Locale.current.localizedString(forIdentifier: code) ?? code }

    static func name(_ pick: LanguagePick?) -> String {
        switch pick {
        case .automatic?: String(localized: "Automatic")
        case .language(let code)?: name(code)
        case nil: String(localized: "Choose language")
        }
    }

    /// `en` for `en-GB`.
    static func base(_ code: String) -> String { EngineTable.base(code) }

    /// Every language that can be asked for: those with a two-letter code, the ones only
    /// some engine has, and the countries Apple's model tells apart.
    static func all(_ table: EngineTable) -> [String] {
        var codes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier)
            .filter { $0.count == 2 && Locale.current.localizedString(forLanguageCode: $0) != nil })
        codes.formUnion(table.tiny.map(\.language))
        // "English (United Kingdom)" and "English (United States)" replace "English".
        let regional = table.apple.filter { base($0) != $0 }
        let replaced = Dictionary(grouping: regional, by: base).filter { $0.value.count > 1 }
        codes.subtract(replaced.keys)
        codes.formUnion(replaced.values.joined())
        return codes.map { ($0, name($0)) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
            .map(\.0)
    }

    /// The name of one engine, as the app writes it.
    static func engine(_ engine: EngineID) -> String {
        switch engine {
        case .parakeetV3: "Parakeet v3"
        case .appleSpeech: "Apple Speech"
        case .tinyASR: "TinyASR"
        default: String(localized: "No engine")
        }
    }

    /// What has to be downloaded, by the languages the person chose and never by the model
    /// file's own list: `TinyASR · Greek`.
    static func asset(_ asset: SpeechAsset, languages: [String]) -> String {
        let listed = languages.map(name).formatted(.list(type: .and))
        return switch asset {
        case .parakeet: "Parakeet v3"
        case .tinyASR: languages.isEmpty ? "TinyASR" : "TinyASR · \(listed)"
        case .appleSpeech(let language): "Apple Speech · \(name(language))"
        }
    }

    /// The phone's languages, in its order, as they can be chosen here.
    static func ofPhone(_ preferred: [String], table: EngineTable) -> [String] {
        let known = Set(all(table))
        var found: [String] = []
        for identifier in preferred {
            let locale = Locale.Language(identifier: identifier)
            guard let code = locale.languageCode?.identifier else { continue }
            let written = [locale.script.map { "\(code)-\($0.identifier)" }, locale.region.map { "\(code)-\($0.identifier)" }]
            let language = written.compactMap(\.self).first(where: known.contains) ?? code
            if !found.contains(language) { found.append(language) }
        }
        return found
    }

    /// `Persian + 2` for the Settings row.
    static func summary(_ settings: LanguageSettings, table: EngineTable) -> String {
        guard let first = settings.usual else { return name(settings.start(table)) }
        let others = settings.languages.count - 1
        return others > 0 ? "\(name(first)) + \(others)" : name(first)
    }

    static var weak: String { String(localized: "Expect more mistakes in this language.") }

    static func waits(_ language: String, device: String) -> String {
        String(localized: "This \(device) can’t transcribe \(name(language)).")
    }
}

/// Questions can overtake each other: an answer is used only when no later question has been
/// answered yet. None waits for another, so one that hangs holds back nothing.
@MainActor
final class NewestAnswer {
    private var asked = 0
    private var answered = 0

    func ask<Answer>(_ question: @MainActor () async -> Answer, use: @MainActor (Answer) -> Void) async {
        asked += 1
        let turn = asked
        let answer = await question()
        guard turn > answered else { return }
        answered = turn
        use(answer)
    }
}
