import Foundation

/// A language that TinyASR takes in this app, and the model for it.
public struct TinyASRLanguage: Hashable, Sendable {
    /// BCP 47, for the app and for people: `fa`, `nb`, `uz-Cyrl`.
    public var language: String
    /// The model file's own code for it, which can differ: `no-Bokmål`.
    public var code: String
    /// Several languages can share one.
    public var model: ModelID

    /// - Parameter code: `nil` where the model uses the same code.
    public init(_ language: String, code: String? = nil, model: String) {
        self.language = language
        self.code = code ?? language
        self.model = ModelID(rawValue: "tinyasr-" + model)
    }

    /// The one list of what is offered. The catalogue has more: `languages` of its models
    /// names every code. With more than one entry of a language, the first is the one for
    /// people who do not say which.
    public static let offered = [
        TinyASRLanguage("fa", model: "fa"),
    ]

    /// The entry for a language as the app or the system writes it: `fa-IR`, `uz_Latn_UZ`.
    /// `nil` when there is none. A language in another script is another one: its text could
    /// not be read by whoever asked. Nothing is ever guessed.
    public static func entry(for language: String?, in list: [TinyASRLanguage] = offered) -> TinyASRLanguage? {
        guard let language, !language.isEmpty, language != "auto" else { return nil }
        func plain(_ code: String) -> String { code.replacing("_", with: "-").lowercased() }
        if let same = list.first(where: { plain($0.language) == plain(language) || plain($0.code) == plain(language) }) { return same }
        // Without a script in the code this is the usual one of the language.
        func parts(_ code: String) -> Locale.Language { Locale.Language(identifier: code.replacing("_", with: "-")) }
        let wanted = parts(language)
        guard let code = wanted.languageCode else { return nil }
        let matches = list.filter {
            let own = parts($0.language)
            return own.languageCode == code && own.script == wanted.script
        }
        // An entry for one country is no answer for another.
        return matches.first { Locale.Language.Components(identifier: $0.language).region == nil }
    }
}
