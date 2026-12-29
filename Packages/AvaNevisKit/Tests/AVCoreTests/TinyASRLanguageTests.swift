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
        ("ar-Arab-EG", "ar-EG"), ("ar-Arab-SA", "ar"), ("pt-Latn-BR", "pt"), ("no", "no-Bokmål"), ("no-NO", "no-Bokmål"),
    ])
    func regionalCodesFindTheModelsOwn(language: String, code: String) {
        #expect(TinyASRLanguage.entry(for: language, in: list)?.code == code)
    }

    /// Nothing is guessed: not without a language, not in another script, not for another country.
    @Test(arguments: [nil, "", "auto", "en", "fa,en", "fa en", "sr-Latn", "fa-Latn", "pt-PT", "pt-Latn-PT", "nn", "nn-NO", "und", "x"] as [String?])
    func anythingElseHasNoModel(language: String?) {
        #expect(TinyASRLanguage.entry(for: language, in: list) == nil)
    }

    // MARK: What is offered

    @Test func theOfferedLanguagesAreTheTestedOnes() {
        let expected = "fa ar hi id mk ms th tr vi el lv lt et sk sl bg cs fi af am as az be bn bs ckb gu he hy is ka kk km kn ky lo ml mn mr my nb or pa sr sr-Latn ta te tg ur uz"
        #expect(Set(TinyASRLanguage.offered.map(\.language)) == Set(expected.split(separator: " ").map(String.init)))
        #expect(Set(TinyASRLanguage.offered.filter(\.isWeak).map(\.language)) == ["ta", "ckb", "am", "pa", "ml", "as", "or", "he"])
    }

    /// The file and the code each was tested with, where they are not simply the language.
    @Test(arguments: [
        ("bn", "tinyasr-bn", "bn"), ("ckb", "tinyasr-ku", "ku-Sorani"), ("nb", "tinyasr-nl-sv-no-da-is-af", "no-Bokmål"),
        ("uz", "tinyasr-uz", "uz-Latn"), ("sr", "tinyasr-bg-sr-hr-bs-sl-mk", "sr"), ("sr-Latn", "tinyasr-bg-sr-hr-bs-sl-mk", "sr_latn"),
        ("pa", "tinyasr-gu-bn-pa-si-or-as", "pa"), ("km", "tinyasr-en-km", "km"),
    ])
    func theTestedModelIsUsed(language: String, model: String, code: String) throws {
        let entry = try #require(TinyASRLanguage.entry(for: language))
        #expect(entry.model.rawValue == model && entry.code == code)
    }

    /// As an iPhone writes them, with its older codes.
    @Test(arguments: [
        ("nb-NO", "nb"), ("no", "nb"), ("no-NO", "nb"), ("he-IL", "he"), ("iw", "he"), ("iw-IL", "he"), ("id-ID", "id"), ("in-ID", "id"),
        ("sr", "sr"), ("sr-RS", "sr"), ("sr-Cyrl-RS", "sr"), ("sr-Latn-RS", "sr-Latn"), ("sr_Latn", "sr-Latn"), ("sr-ME", "sr-Latn"),
        ("uz", "uz"), ("uz-UZ", "uz"), ("uz-Latn", "uz"), ("uz-Latn-UZ", "uz"), ("ckb-IQ", "ckb"), ("ckb-IR", "ckb"), ("ckb-Arab-IQ", "ckb"),
        ("pa", "pa"), ("pa-IN", "pa"), ("pa-Guru", "pa"), ("pa-Guru-IN", "pa"), ("ur-PK", "ur"), ("ur-IN", "ur"), ("ur-Arab-PK", "ur"),
        ("ar-SA", "ar"), ("ar-001", "ar"), ("az-Latn-AZ", "az"), ("bs-Latn-BA", "bs"), ("bn-IN", "bn"), ("bn-BD", "bn"), ("hi-IN", "hi"), ("el-CY", "el"),
        ("kk-Cyrl-KZ", "kk"), ("mn-Cyrl-MN", "mn"), ("ms-Latn-MY", "ms"), ("ta-LK", "ta"), ("tr-TR", "tr"), ("fa-AF", "fa"),
    ])
    func theCodesOfThePhoneFindThem(code: String, language: String) {
        #expect(TinyASRLanguage.entry(for: code)?.language == language)
    }

    @Test(arguments: ["en", "de-DE", "ja", "ko", "zh-Hans", "yue", "hr", "hu", "nn-NO", "ku", "si", "sq", "pa-Arab-PK", "pa-PK", "uz-Cyrl", "uz-Arab", "bs-Cyrl", "hi-Latn", "kk-CN", "mn-Mong", "az-IR"])
    func whatIsNotOfferedFindsNothing(code: String) {
        #expect(TinyASRLanguage.entry(for: code) == nil)
    }
}
