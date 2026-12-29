import AVCore
import Testing

@Suite struct TinyASRLanguageTests {
    private let list = [
        TinyASRLanguage("fa", model: "fa"), TinyASRLanguage("uz-Latn", model: "uz"), TinyASRLanguage("uz-Cyrl", model: "uz"),
        TinyASRLanguage("nb", code: "no-Bokmål", model: "nl-sv-no-da-is-af"), TinyASRLanguage("ar-EG", model: "ar"), TinyASRLanguage("ar", model: "ar"),
        TinyASRLanguage("sr", model: "bg-sr-hr-bs-sl-mk"), TinyASRLanguage("zh-Hans", model: "zh"), TinyASRLanguage("zh-Hant", model: "zh"),
        TinyASRLanguage("pt-BR", code: "pt", model: "en-es-it-pt"),
    ]

    @Test(arguments: [
        ("fa", "fa"), ("fa-IR", "fa"), ("fa_IR", "fa"), ("FA", "fa"), ("fa-AF", "fa"), ("fa-Arab-IR", "fa"),
        ("uz", "uz-Latn"), ("uz_Latn_UZ", "uz-Latn"), ("uz-Cyrl", "uz-Cyrl"), ("uz-Cyrl-UZ", "uz-Cyrl"),
        ("nb", "no-Bokmål"), ("nb-NO", "no-Bokmål"), ("no-Bokmål", "no-Bokmål"),
        ("ar", "ar"), ("ar-EG", "ar-EG"), ("ar-SA", "ar"),
        ("sr-RS", "sr"), ("zh-TW", "zh-Hant"), ("zh-CN", "zh-Hans"), ("zh-Hant-HK", "zh-Hant"), ("pt-BR", "pt"),
    ])
    func regionalCodesFindTheModelsOwn(language: String, code: String) {
        #expect(TinyASRLanguage.entry(for: language, in: list)?.code == code)
    }

    /// Nothing is guessed: not without a language, not in another script, not for another country.
    @Test(arguments: [nil, "", "auto", "en", "fa,en", "fa en", "sr-Latn", "fa-Latn", "pt-PT", "und", "x"] as [String?])
    func anythingElseHasNoModel(language: String?) {
        #expect(TinyASRLanguage.entry(for: language, in: list) == nil)
    }
}
