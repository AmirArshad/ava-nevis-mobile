import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct LanguageRowTests {
    private let table = EngineTable(apple: ["de-DE", "en-US"])

    private func settings(_ languages: [String]) -> LanguageSettings {
        var settings = LanguageSettings()
        for language in languages { settings.add(language) }
        return settings
    }

    @Test func theUsualLanguageStandsFirstAndTheRestAsSaved() {
        var chosen = settings(["fa", "de", "el"])
        #expect(LanguageRows.ordered(chosen) == ["fa", "de", "el"])
        chosen.setUsual("el")
        #expect(LanguageRows.ordered(chosen) == ["el", "fa", "de"])
        #expect(LanguageRows.ordered(LanguageSettings()).isEmpty)
    }

    @Test func aRowSaysWhatTheFilesAreDoingAndTheModelOnALineBelow() {
        let size = ImportWording.size(37_800_000)
        func line(_ state: ModelSetupState?, bytes: Int64? = 37_800_000) -> String? {
            LanguageRows.line(.tinyASR, state: state, bytes: bytes)
        }
        #expect(line(nil) == "TinyASR")
        #expect(line(.ready) == "TinyASR")
        #expect(line(.preparing) == "Loading model · slower the first time\nTinyASR")
        #expect(line(.notInstalled) == "Set up transcription · \(size)\nTinyASR")
        #expect(line(.notInstalled, bytes: nil) == "Set up transcription\nTinyASR")
        #expect(line(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.42)) == "Downloading · \(QueueWording.percent(0.42))\nTinyASR")
        #expect(line(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0)) == "Downloading\nTinyASR")
        #expect(line(.waiting(.waitingForWiFi)) == "Waiting for Wi-Fi · \(size)\nTinyASR")
        #expect(line(.verifying) == "Checking download…\nTinyASR")
        #expect(line(.updateRequired) == "Update transcription · \(size)\nTinyASR")
        #expect(line(.failed(code: "X", message: "Long.")) == "Download failed · Try again\nTinyASR")
        #expect(line(.failed(code: ModelSetupPresentation.removeFailedCode, message: "Long.")) == "Couldn’t remove\nTinyASR")
        #expect(LanguageRows.line(nil, state: nil, bytes: nil) == nil)
    }

    @Test func aRowSaysThatItsModelIsMadeReadyAfterTheDownload() async {
        let work = ScriptedWorkQueue(), script = SettingsScript(models: ScriptedModelStore(.ready), work: work), assets = AssetStates()
        let following = Task {
            await assets.follow([.parakeet], services: script.services, speech: script.speech, tracksPreparing: true)
        }
        defer { following.cancel() }
        #expect(await eventually { assets.shown(.parakeet) == .ready })
        var snapshot = WorkSnapshot()
        snapshot.isPreparingModel = true
        await work.show(snapshot)
        #expect(await eventually { assets.shown(.parakeet) == .preparing })
        // Whoever asks whether it is there hears no change.
        #expect(assets.states[.parakeet] == .ready)
        await work.show(WorkSnapshot())
        #expect(await eventually { assets.shown(.parakeet) == .ready })
    }

    @Test func aDownloadForALanguageSaysItsSizeWhenItIsKnown() {
        #expect(LanguageRows.downloadButton("Persian", bytes: 37_800_000)
            == "Download and use for Persian · \(ImportWording.size(37_800_000))")
        #expect(LanguageRows.downloadButton("Persian", bytes: nil) == "Download and use for Persian")
    }

    @Test func thePageNamesTheModelInUseAndTheOthersThatKnowTheLanguage() {
        var chosen = settings(["de"])
        var models = LanguageModels("de", settings: chosen, table: table)
        #expect(models.current == .init(engine: .parakeetV3, asset: .parakeet))
        #expect(models.others == [.init(engine: .appleSpeech, asset: .appleSpeech("de"))])
        // The person's choice counts, also one that is only in a draft.
        chosen.choose(.appleSpeech, for: "de", table: table)
        models = LanguageModels("de", settings: chosen, table: table)
        #expect(models.current?.engine == .appleSpeech)
        #expect(models.others.map(\.engine) == [.parakeetV3])
    }

    @Test func anEarlierChoiceIsShownAsTheModelInUse() throws {
        let persian = try #require(TinyASRLanguage.entry(for: "fa")).model
        let kept = LanguageSettings.reading(engine: .parakeetV3, language: "fa", firstLaunchDone: true)
        let models = LanguageModels("fa", settings: kept, table: table)
        #expect(models.current == .init(engine: .parakeetV3, asset: .parakeet))
        #expect(models.others == [.init(engine: .tinyASR, asset: .tinyASR(persian))])
        let none = LanguageSettings.reading(engine: nil, language: "fa", firstLaunchDone: true)
        #expect(LanguageModels("fa", settings: none, table: table).current == nil)
        #expect(LanguageModels("fa", settings: none, table: table).others.map(\.engine) == [.tinyASR])
    }

    @Test func aLanguageNobodyTakesHasNoModels() {
        let models = LanguageModels("zu", settings: settings(["zu"]), table: table)
        #expect(models.current == nil && models.others.isEmpty)
    }
}

/// "Use for Persian" with a model that has to be downloaded first.
@Suite @MainActor struct LanguageSwitchTests {
    private let persian = TinyASRLanguage.entry(for: "fa")?.model ?? ModelCatalogue.parakeetV3

    private final class Taken { var count = 0 }

    private func wait(_ switches: LanguageSwitches, _ store: ScriptedModelStore, _ taken: Taken, _ language: String = "fa") {
        let model = persian
        switches.wait(for: language, states: { await store.stateStream(of: model) }) { taken.count += 1 }
    }

    /// The stream has to be listening before the states change.
    private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }

    @Test func theModelIsUsedOnlyOnceItsFilesAreThere() async {
        let store = ScriptedModelStore(separate: [:])
        let taken = Taken()
        wait(LanguageSwitches(), store, taken)
        await settle()
        await store.set(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), of: persian)
        await store.set(.verifying, of: persian)
        await settle()
        #expect(taken.count == 0)
        await store.set(.ready, of: persian)
        #expect(await eventually { taken.count == 1 })
    }

    @Test(arguments: [ModelSetupState.notInstalled, .failed(code: "MODEL_DOWNLOAD_FAILED", message: "No.")])
    func aCancelledOrFailedDownloadLeavesTheOldChoice(end: ModelSetupState) async {
        let store = ScriptedModelStore(separate: [:])
        let taken = Taken()
        wait(LanguageSwitches(), store, taken)
        await settle()
        await store.set(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), of: persian)
        await store.set(end, of: persian)
        await settle()
        // Installed later by another way, it is not taken by itself.
        await store.set(.ready, of: persian)
        await settle()
        #expect(taken.count == 0)
    }

    @Test func aLaterChoiceForTheLanguageEndsTheEarlierOne() async {
        let store = ScriptedModelStore(separate: [:])
        let taken = Taken()
        let switches = LanguageSwitches()
        wait(switches, store, taken)
        await settle()
        switches.end("fa")
        await store.set(.ready, of: persian)
        await settle()
        #expect(taken.count == 0)
    }
}
