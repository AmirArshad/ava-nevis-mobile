import Foundation
import Testing
@testable import AVCore

private let apple = ["en-US", "en-GB", "de-DE", "fr-FR", "ja-JP", "zh-CN", "yue-CN", "ko-KR", "cs-CZ", "nb-NO"]
/// Stands for the longer list another lane makes.
private let tiny = [
    TinyASRLanguage("fa", model: "fa"), TinyASRLanguage("el", model: "el"), TinyASRLanguage("cs", model: "cs-sk"),
    TinyASRLanguage("sk", model: "cs-sk"), TinyASRLanguage("ja", model: "ja"),
]
private func table(_ chosen: [String: EngineID] = [:], apple list: [String]? = apple) -> EngineTable {
    EngineTable(apple: list, chosen: chosen, tiny: tiny)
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

    @Test func aChosenModelTakesItsLanguageAndNoOther() {
        let table = table(["de": .appleSpeech, "cs": .parakeetV3])
        #expect(table.engine(for: "de") == .appleSpeech && table.engine(for: "en") == .parakeetV3)
        #expect(table.engine(for: "cs") == .parakeetV3 && table.engine(for: "sk") == .tinyASR)
        // What the app would take is still known.
        #expect(table.standard(for: "de") == .parakeetV3 && table.standard(for: "cs") == .tinyASR)
        #expect(table.asset(for: "cs") == .parakeet && table.asset(for: "de") == .appleSpeech("de"))
    }

    /// The system can lose a language, and a list of files can change.
    @Test func aChosenModelCountsOnlyWhileItKnowsTheLanguage() {
        #expect(table(["it": .appleSpeech]).engine(for: "it") == .parakeetV3)
        #expect(table(["fa": .parakeetV3]).engine(for: "fa") == .tinyASR)
        #expect(table(["ru": .tinyASR]).engine(for: "ru") == .parakeetV3)
        #expect(table(["fa": .unassigned]).engine(for: "fa") == .tinyASR)
    }

    @Test func theModelsForALanguageStartWithTheOneTheAppWouldTake() {
        #expect(table().engines(for: "de") == [.parakeetV3, .appleSpeech])
        #expect(table().engines(for: "cs") == [.tinyASR, .parakeetV3, .appleSpeech])
        #expect(table().engines(for: "ja") == [.appleSpeech, .tinyASR])
        #expect(table().engines(for: "fa") == [.tinyASR])
        #expect(table().engines(for: "it") == [.parakeetV3])
        #expect(table().engines(for: "xx").isEmpty)
        // A choice changes what is used, not the list.
        #expect(table(["de": .appleSpeech]).engines(for: "de") == [.parakeetV3, .appleSpeech])
        #expect(table(apple: nil).engines(for: "de") == [.parakeetV3])
        #expect(table().asset(.parakeetV3, for: "cs") == .parakeet)
        #expect(table().asset(.parakeetV3, for: "fa") == nil)
    }

    @Test func withoutAppleTheNextEngineTakesIt() {
        #expect(table(apple: []).engine(for: "ja") == .tinyASR)
        #expect(table(apple: []).engine(for: "ko") == nil)
        #expect(table(apple: []).request(for: "ko") == TranscriptionRequest(engine: .unassigned, language: "ko"))
    }

    /// No other engine in silence, and no "not supported", while the system has not answered.
    @Test func whatDependsOnTheSystemWaitsForItsAnswer() {
        #expect(table(apple: nil).engine(for: "ja") == nil)
        #expect(table(["en": .appleSpeech], apple: nil).engine(for: "en") == nil)
        #expect(table(apple: nil).engine(for: "en") == .parakeetV3)
        #expect(table(["en": .appleSpeech], apple: nil).engine(for: "fa") == .tinyASR)
        #expect(table(["en": .appleSpeech], apple: nil).start(["en"], usual: "en") == .language("en"))
        #expect(!table(apple: nil).isUnsupported("nb"))
        #expect(table(apple: []).isUnsupported("nb"))
        #expect(!table().isUnsupported("nb"))
    }

    @Test func automaticOnlyWhenParakeetDoesAllOfThem() {
        #expect(table().start(["en", "ru"], usual: "ru") == .automatic)
        #expect(table().start(["en"], usual: "en") == .automatic)
        #expect(table().start(["en", "el"], usual: "en") == .language("en"))
        #expect(table().start(["cs"], usual: "cs") == .language("cs"))
        #expect(table(["en": .appleSpeech]).start(["en", "ru"], usual: "ru") == .language("ru"))
        #expect(table().start([], usual: nil) == nil)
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

    @Test func aSavedAppleEngineStaysWithItsLanguage() {
        var settings = LanguageSettings.reading(engine: .appleSpeech, language: "de-DE", firstLaunchDone: true)
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .appleSpeech, language: "de-DE"))
        settings.add("en")
        #expect(settings.kept == nil && settings.chosen == ["de-DE": .appleSpeech])
        #expect(table(settings.chosen).engine(for: "de-DE") == .appleSpeech)
        #expect(table(settings.chosen).engine(for: "en") == .parakeetV3)
    }

    /// The table may come without the choices.
    @Test func theChosenEngineCountsWhateverTableIsGiven() {
        var settings = LanguageSettings()
        settings.add("de")
        #expect(settings.start(table()) == .automatic)
        settings.choose(.appleSpeech, for: "de", table: table())
        #expect(settings.start(table()) == .language("de"))
        #expect(!settings.offersAutomatic(table()))
        #expect(settings.valid(.automatic, table()) == .language("de"))
        #expect(settings.request(for: nil, table: table()) == TranscriptionRequest(engine: .appleSpeech, language: "de"))
        #expect(settings.request(for: .language("de"), table: table()) == TranscriptionRequest(engine: .appleSpeech, language: "de"))
    }

    /// Exactly what build 5 wrote.
    @Test func thePreferredEngineOfBuild5BecomesAChoiceForTheLanguagesItTook() throws {
        func read(_ json: String) throws -> LanguageSettings { try JSONDecoder().decode(LanguageSettings.self, from: Data(json.utf8)) }
        let settings = try read(#"{"languages":["fa","de","en-GB","ru","ja"],"usual":"de","preferred":"apple-speech"}"#)
        #expect(settings.languages == ["fa", "de", "en-GB", "ru", "ja"] && settings.usual == "de" && settings.kept == nil)
        #expect(settings.chosen == ["de": .appleSpeech, "en-GB": .appleSpeech])
        #expect(table(settings.chosen, apple: ["en-GB"]).engine(for: "de") == .parakeetV3)

        #expect(try read(#"{"languages":["de"],"usual":"de","preferred":"parakeet-v3"}"#).chosen.isEmpty)
        let kept = try read(#"{"languages":["fa"],"usual":"fa","preferred":"parakeet-v3","kept":{"engine":"parakeet-v3","language":"fa"}}"#)
        #expect(kept.kept == LanguageSettings.Kept(engine: .parakeetV3, language: "fa"))
        // Written by this version, a choice taken back stays taken back.
        var next = settings
        next.choose(.parakeetV3, for: "de", table: table())
        let again = try JSONDecoder().decode(LanguageSettings.self, from: JSONEncoder().encode(next))
        #expect(again == next && again.chosen == ["en-GB": .appleSpeech])
    }

    @Test func aModelIsChosenForOneLanguage() {
        var settings = LanguageSettings()
        settings.add("de")
        settings.add("fa")
        settings.choose(.appleSpeech, for: "de", table: table())
        #expect(settings.chosen == ["de": .appleSpeech])
        // One that does not know the language, and a language that is not on the list.
        settings.choose(.parakeetV3, for: "fa", table: table())
        settings.choose(.appleSpeech, for: "en", table: table())
        #expect(settings.chosen == ["de": .appleSpeech])
        // The one the app takes anyway is no choice, so that it follows the app again.
        settings.choose(.parakeetV3, for: "de", table: table())
        #expect(settings.chosen.isEmpty)
        settings.choose(.appleSpeech, for: "de", table: table())
        settings.remove("de")
        #expect(settings.chosen.isEmpty)
    }

    /// Looking at a model is no edit; one that changes nothing leaves "no engine" as it is.
    @Test func choosingAModelEndsTheOldChoice() {
        var settings = LanguageSettings.reading(engine: nil, language: "de", firstLaunchDone: true)
        settings.choose(.tinyASR, for: "de", table: table())
        #expect(settings.kept != nil)
        settings.choose(.parakeetV3, for: "de", table: table())
        #expect(settings.kept == nil && settings.chosen.isEmpty)
        #expect(settings.request(for: .language("de"), table: table())?.engine == .parakeetV3)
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

    @Test func theNextLanguageTakesOverAsTheUsualOne() {
        var settings = LanguageSettings()
        for language in ["en", "de", "de", "fa"] { settings.add(language) }
        #expect(settings.languages == ["en", "de", "fa"])
        settings.remove("en")
        #expect(settings.languages == ["de", "fa"] && settings.usual == "de")
        settings.setUsual("fa")
        settings.remove("xx")
        settings.remove("fa")
        // It was the last of the list.
        #expect(settings.languages == ["de"] && settings.usual == "de")
        settings.remove("de")
        #expect(settings.languages.isEmpty && settings.usual == nil)
    }

    @Test func aModelIsFreeOnceNoLanguageNeedsIt() {
        var settings = LanguageSettings()
        for language in ["cs", "sk", "en", "ru", "fa", "ja", "xx"] { settings.add(language) }
        func freed(_ language: String) -> SpeechAsset? { settings.freed(byRemoving: language, table: table()) }
        // Shared with another language.
        #expect(freed("cs") == nil && freed("en") == nil)
        #expect(freed("fa") == .tinyASR(ModelID(rawValue: "tinyasr-fa")))
        #expect(freed("ja") == .appleSpeech("ja"))
        #expect(freed("xx") == nil)
        settings.remove("sk")
        #expect(freed("cs") == .tinyASR(ModelID(rawValue: "tinyasr-cs-sk")))
        // By the model chosen for it, not by the one the app would take.
        settings.choose(.parakeetV3, for: "cs", table: table())
        #expect(freed("cs") == nil)
        settings.remove("en")
        settings.choose(.appleSpeech, for: "cs", table: table())
        #expect(freed("ru") == .parakeet)
        #expect(freed("pl") == nil)
    }

    @Test func anOldChoiceNeedsItsOwnModel() {
        let settings = LanguageSettings.reading(engine: .parakeetV3, language: "fa", firstLaunchDone: true)
        #expect(settings.downloads(table()).map(\.asset) == [.parakeet])
        #expect(settings.freed(byRemoving: "fa", table: table()) == .parakeet)
        #expect(LanguageSettings.reading(engine: nil, language: "fa", firstLaunchDone: true).freed(byRemoving: "fa", table: table()) == nil)
    }
}
