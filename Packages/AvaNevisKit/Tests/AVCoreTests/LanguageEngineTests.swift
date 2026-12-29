import Testing
@testable import AVCore

private let apple = ["en-US", "en-GB", "de-DE", "fr-FR", "ja-JP", "zh-CN", "yue-CN", "ko-KR", "cs-CZ", "nb-NO"]
/// Stands for the longer list another lane makes.
private let tiny = [
    TinyASRLanguage("fa", model: "fa"), TinyASRLanguage("el", model: "el"), TinyASRLanguage("cs", model: "cs-sk"),
    TinyASRLanguage("sk", model: "cs-sk"), TinyASRLanguage("ja", model: "ja"),
]
private func table(_ preferred: EngineID = .parakeetV3, apple list: [String]? = apple) -> EngineTable {
    EngineTable(apple: list, preferred: preferred, tiny: tiny)
}

@Suite struct EngineTableTests {
    @Test(arguments: [
        ("ja", EngineID.appleSpeech), ("zh-Hans", .appleSpeech), ("yue", .appleSpeech), ("ko", .appleSpeech),
        ("fa-IR", .tinyASR), ("el", .tinyASR), ("cs", .tinyASR), ("en-GB", .parakeetV3), ("pt", .parakeetV3),
        ("ru", .parakeetV3), ("mt", .parakeetV3), ("nb", .appleSpeech),
    ]) func theTableNamesTheEngine(language: String, engine: EngineID) {
        #expect(table().engine(for: language) == engine)
        #expect(table().request(for: language) == TranscriptionRequest(engine: engine, language: language))
    }

    @Test func appleTiesFollowThePerson() {
        #expect(table(.appleSpeech).engine(for: "de") == .appleSpeech)
        // Only where the system has the language.
        #expect(table(.appleSpeech).engine(for: "it") == .parakeetV3)
        #expect(table(.appleSpeech).engine(for: "ru") == .parakeetV3)
        #expect(table(.appleSpeech).engine(for: "fa") == .tinyASR)
    }

    @Test func withoutAppleTheNextEngineTakesIt() {
        #expect(table(apple: []).engine(for: "ja") == .tinyASR)
        #expect(table(apple: []).engine(for: "ko") == nil)
        #expect(table(apple: []).request(for: "ko") == TranscriptionRequest(engine: .unassigned, language: "ko"))
    }

    /// No other engine in silence, and no "not supported", while the system has not answered.
    @Test func whatDependsOnTheSystemWaitsForItsAnswer() {
        #expect(table(apple: nil).engine(for: "ja") == nil)
        #expect(table(.appleSpeech, apple: nil).engine(for: "en") == nil)
        #expect(table(apple: nil).engine(for: "en") == .parakeetV3)
        #expect(table(.appleSpeech, apple: nil).engine(for: "fa") == .tinyASR)
        #expect(table(.appleSpeech, apple: nil).start(["en"], usual: "en") == .language("en"))
        #expect(!table(apple: nil).isUnsupported("nb"))
        #expect(table(apple: []).isUnsupported("nb"))
        #expect(!table().isUnsupported("nb"))
    }

    @Test func automaticOnlyWhenParakeetDoesAllOfThem() {
        #expect(table().start(["en", "ru"], usual: "ru") == .automatic)
        #expect(table().start(["en"], usual: "en") == .automatic)
        #expect(table().start(["en", "el"], usual: "en") == .language("en"))
        #expect(table().start(["cs"], usual: "cs") == .language("cs"))
        #expect(table(.appleSpeech).start(["en", "ru"], usual: "ru") == .language("ru"))
        #expect(table().start([], usual: nil) == nil)
    }

    /// The page offers the preferred engine only then.
    @Test func thePreferenceMattersOnlyWhereItChangesAnEngine() {
        let table = EngineTable(apple: ["de-DE", "ja-JP"])
        #expect(table.dependsOnPreference(["fa", "de"]))
        #expect(EngineTable(apple: ["de-DE"], preferred: .appleSpeech).dependsOnPreference(["de"]))
        #expect(!table.dependsOnPreference([]))
        // Persian, Japanese, and French where Apple does not have it.
        #expect(!table.dependsOnPreference(["fa", "ja", "fr"]))
        #expect(!EngineTable(apple: nil).dependsOnPreference(["de"]))
    }

    @Test func eachDownloadIsListedOnce() {
        let found = table().downloads(for: ["en", "cs", "fr", "sk", "fa", "ja", "xx"])
        #expect(found.map(\.asset) == [
            .parakeet, .tinyASR(ModelID(rawValue: "tinyasr-cs-sk")), .tinyASR(ModelID(rawValue: "tinyasr-fa")), .appleSpeech("ja"),
        ])
        #expect(found.map(\.languages) == [["en", "fr"], ["cs", "sk"], ["fa"], ["ja"]])
    }

    @Test func aLanguageIsNotWeakUnlessItsEntrySaysSo() {
        #expect(!table().isWeak("fa"))
        #expect(!table().isWeak("en"))
    }
}

@Suite struct LanguageSettingsTests {
    @Test func aNewPersonHasNoChoice() {
        let settings = LanguageSettings.reading(engine: nil, language: nil, firstLaunchDone: false)
        #expect(settings == LanguageSettings())
        #expect(settings.request(for: nil, table: table()) == nil)
    }

    @Test func aSavedEngineAndLanguageKeepWorkingAlsoAgainstTheTable() {
        let settings = LanguageSettings.reading(engine: .parakeetV3, language: "fa", firstLaunchDone: true)
        #expect(settings.languages == ["fa"] && settings.usual == "fa")
        #expect(settings.start(table()) == .language("fa"))
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .parakeetV3, language: "fa"))
        #expect(settings.request(for: .language("fa"), table: table()) == TranscriptionRequest(engine: .parakeetV3, language: "fa"))
        // Another language for one recording goes by the table.
        #expect(settings.request(for: .language("el"), table: table()) == TranscriptionRequest(engine: .tinyASR, language: "el"))
    }

    @Test func savedAutomaticStaysAutomatic() {
        let settings = LanguageSettings.reading(engine: .parakeetV3, language: nil, firstLaunchDone: true)
        #expect(settings.start(table()) == .automatic)
        #expect(settings.offersAutomatic(table()))
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .parakeetV3))
    }

    /// Chosen before a language was added that Parakeet does not find out.
    @Test func automaticIsNotTakenWhereItIsNoLongerOffered() {
        var settings = LanguageSettings()
        settings.add("en")
        #expect(settings.request(for: .automatic, table: table()) == TranscriptionRequest(engine: .parakeetV3))
        settings.add("fa")
        #expect(settings.valid(.automatic, table()) == .language("en"))
        #expect(settings.request(for: .automatic, table: table()) == TranscriptionRequest(engine: .parakeetV3, language: "en"))
        #expect(settings.valid(.language("ja"), table()) == .language("ja"))
    }

    @Test func aSavedAppleEngineIsThePreferredOne() {
        let settings = LanguageSettings.reading(engine: .appleSpeech, language: "de-DE", firstLaunchDone: true)
        #expect(settings.preferred == .appleSpeech)
        #expect(settings.request(for: nil, table: table(.appleSpeech)) == TranscriptionRequest(engine: .appleSpeech, language: "de-DE"))
    }

    @Test func noEngineStaysUntilTheLanguagesAreEdited() {
        var settings = LanguageSettings.reading(engine: nil, language: "en", firstLaunchDone: true)
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .unassigned, language: "en"))
        #expect(settings.request(for: .language("ru"), table: table())?.engine == .unassigned)
        settings.add("ru")
        #expect(settings.kept == nil)
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .parakeetV3))
    }

    @Test func editingDropsTheOldChoice() {
        var settings = LanguageSettings.reading(engine: .parakeetV3, language: "fa", firstLaunchDone: true)
        settings.add("en")
        #expect(settings.languages == ["fa", "en"] && settings.usual == "fa")
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .tinyASR, language: "fa"))
    }

    @Test func theUsualOneNeedsASuccessorBeforeItGoes() {
        var settings = LanguageSettings()
        settings.add("en")
        settings.add("de")
        settings.add("de")
        #expect(settings.languages == ["en", "de"])
        settings.remove("en")
        #expect(settings.languages == ["en", "de"])
        settings.setUsual("de")
        settings.remove("en")
        #expect(settings.languages == ["de"])
        settings.remove("de")
        #expect(settings.languages.isEmpty && settings.usual == nil)
    }
}
