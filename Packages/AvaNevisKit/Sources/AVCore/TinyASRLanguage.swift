import Foundation

/// A language that TinyASR takes in this app, and the model for it.
public struct TinyASRLanguage: Hashable, Sendable {
    /// BCP 47, for the app and for people: `fa`, `nb`, `uz-Cyrl`.
    public var language: String
    /// The model file's own code for it, which can differ: `no-Bokmål`.
    public var code: String
    /// Several languages can share one.
    public var model: ModelID

    /// 15 % or more wrong words in the test of the languages.
    public var isWeak: Bool
    /// The names of the two pinned files in the model's folder.
    public var modelFile: String { model.rawValue.dropFirst("tinyasr-".count) + ".tzf" }
    public static let voiceFile = "silero_vad.onnx"

    /// - Parameter code: `nil` where the model uses the same code.
    public init(_ language: String, code: String? = nil, model: String, isWeak: Bool = false) {
        self.language = language
        self.code = code ?? language
        self.model = ModelID(rawValue: "tinyasr-" + model)
        self.isWeak = isWeak
    }

    /// The one list of what is offered. The catalogue has more: `languages` of its models
    /// names every code. With more than one entry of a language, the first is the one for
    /// people who do not say which.
    ///
    /// Only what was tested, with the model file it was tested with, and where no other engine
    /// of the app is better. Bengali is in two files; its own one was tested.
    public static let offered = [
        TinyASRLanguage("fa", model: "fa"),
        // Better than Parakeet, or not in it.
        TinyASRLanguage("ar", model: "ar"),
        TinyASRLanguage("bg", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("cs", model: "pl-cs-sk"),
        TinyASRLanguage("el", model: "el"),
        TinyASRLanguage("et", model: "hu-fi-et"),
        TinyASRLanguage("fi", model: "hu-fi-et"),
        TinyASRLanguage("hi", model: "hi-mr-ur"),
        TinyASRLanguage("id", model: "id-ms"),
        TinyASRLanguage("lt", model: "lt-lv"),
        TinyASRLanguage("lv", model: "lt-lv"),
        TinyASRLanguage("mk", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("ms", model: "id-ms"),
        TinyASRLanguage("sk", model: "pl-cs-sk"),
        TinyASRLanguage("sl", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("th", model: "th-lo"),
        TinyASRLanguage("tr", model: "tr-az"),
        TinyASRLanguage("vi", model: "vi"),
        // In no other engine of the app or the desktop.
        TinyASRLanguage("af", model: "nl-sv-no-da-is-af"),
        TinyASRLanguage("am", model: "am", isWeak: true),
        TinyASRLanguage("as", model: "gu-bn-pa-si-or-as", isWeak: true),
        TinyASRLanguage("az", model: "tr-az"),
        TinyASRLanguage("be", model: "be"),
        TinyASRLanguage("bn", model: "bn"),
        TinyASRLanguage("bs", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("ckb", code: "ku-Sorani", model: "ku", isWeak: true),
        TinyASRLanguage("gu", model: "gu-bn-pa-si-or-as"),
        TinyASRLanguage("he", model: "he", isWeak: true),
        TinyASRLanguage("hy", model: "ka-hy"),
        TinyASRLanguage("is", model: "nl-sv-no-da-is-af"),
        TinyASRLanguage("ka", model: "ka-hy"),
        TinyASRLanguage("kk", model: "kk-ky"),
        TinyASRLanguage("km", model: "en-km"),
        TinyASRLanguage("kn", model: "ta-te-kn-ml"),
        TinyASRLanguage("ky", model: "kk-ky"),
        TinyASRLanguage("lo", model: "th-lo"),
        TinyASRLanguage("ml", model: "ta-te-kn-ml", isWeak: true),
        TinyASRLanguage("mn", model: "mn"),
        TinyASRLanguage("mr", model: "hi-mr-ur"),
        TinyASRLanguage("my", model: "my"),
        TinyASRLanguage("nb", code: "no-Bokmål", model: "nl-sv-no-da-is-af"),
        TinyASRLanguage("or", model: "gu-bn-pa-si-or-as", isWeak: true),
        TinyASRLanguage("pa", model: "gu-bn-pa-si-or-as", isWeak: true),
        TinyASRLanguage("sr", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("sr-Latn", code: "sr_latn", model: "bg-sr-hr-bs-sl-mk"),
        TinyASRLanguage("ta", model: "ta-te-kn-ml", isWeak: true),
        TinyASRLanguage("te", model: "ta-te-kn-ml"),
        TinyASRLanguage("tg", model: "tg"),
        TinyASRLanguage("ur", model: "hi-mr-ur"),
        TinyASRLanguage("uz", code: "uz-Latn", model: "uz"),
    ]

    /// Codes that a system still writes for a language with a newer one. `no` is written for
    /// the Norwegian that most people write.
    private static let olderCodes = ["no": "nb", "iw": "he", "in": "id"]

    /// The entry for a language as the app or the system writes it: `fa-IR`, `uz_Latn_UZ`.
    /// `nil` when there is none. A language in another script is another one: its text could
    /// not be read by whoever asked. Nothing is ever guessed.
    public static func entry(for language: String?, in list: [TinyASRLanguage] = offered) -> TinyASRLanguage? {
        guard let language, !language.isEmpty, language != "auto" else { return nil }
        func plain(_ code: String) -> String { code.replacing("_", with: "-").lowercased() }
        if let same = list.first(where: { plain($0.language) == plain(language) || plain($0.code) == plain(language) }) { return same }
        // Without a script in the code this is the usual one of the language, and of the
        // country in the code: Serbian is written in Latin letters in Montenegro.
        func parts(_ code: String) -> (code: String, script: String?, region: Locale.Region?)? {
            let all = Locale.Language(identifier: code.replacing("_", with: "-"))
            guard let own = all.languageCode?.identifier else { return nil }
            // Two styles of the same letters.
            let script = all.script?.identifier == "Aran" ? "Arab" : all.script?.identifier
            return (olderCodes[own] ?? own, script, Locale.Language.Components(identifier: code.replacing("_", with: "-")).region)
        }
        guard let wanted = parts(language) else { return nil }
        let matches = list.compactMap { entry in parts(entry.language).map { (entry, $0) } }
            .filter { $0.1.code == wanted.code && $0.1.script == wanted.script }
        // The country asked for, or else no country: an entry for one is no answer for another.
        return (matches.first { $0.1.region == wanted.region } ?? matches.first { $0.1.region == nil })?.0
    }
}
