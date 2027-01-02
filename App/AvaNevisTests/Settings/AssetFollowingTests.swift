import AVCore
import AVModels
import Foundation
import Observation
import Testing
@testable import AvaNevis

/// Apple's packs, telling which states were asked for and which are no longer listened to.
private actor ListenedSpeech: SpeechLanguageSetup {
    nonisolated let isDeviceSupported = true
    private(set) var asked: [String] = []
    private(set) var dropped: [String] = []
    private var open: [String: [AsyncStream<ModelSetupState>.Continuation]] = [:]

    func descriptor(for language: String) -> ModelDescriptor? { nil }

    func stateStream(for language: String) -> AsyncStream<ModelSetupState> {
        asked.append(language)
        let (stream, continuation) = AsyncStream.makeStream(of: ModelSetupState.self)
        continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason { Task { await self?.drop(language) } }
        }
        continuation.yield(.notInstalled)
        open[language, default: []].append(continuation)
        return stream
    }

    /// The states of `language` end.
    func finish(_ language: String) { open[language]?.forEach { $0.finish() } }
    func timesAsked(_ language: String) -> Int { asked.count { $0 == language } }
    private func drop(_ language: String) { dropped.append(language) }

    func install(language: String) async throws(ModelSetupError) {}
    func cancel(language: String) {}
    func release(language: String) {}
}

@Suite @MainActor struct TextSetupFollowingTests {
    private let speech = ListenedSpeech()
    private let script = SettingsScript()

    private func texts() -> TextSetup {
        TextSetup(services: script.services, preferences: script.preferences, speech: speech)
    }

    private func request(_ language: String) -> TranscriptionRequest {
        TranscriptionRequest(engine: .appleSpeech, language: language)
    }

    private func isKnown(_ language: String, _ texts: TextSetup) async -> Bool {
        await eventually { texts.assets.states[.appleSpeech(language)] == .notInstalled }
    }

    @Test func aNewLanguageLeavesTheOnesFollowedAsTheyAre() async {
        let texts = texts()
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        texts.need([request("de-DE")])
        #expect(await isKnown("de-DE", texts))
        texts.need([request("fr-FR")])
        #expect(await isKnown("fr-FR", texts))
        #expect(await speech.asked == ["de-DE", "fr-FR"])
        #expect(await speech.dropped.isEmpty)
        // All of them end with the one who follows.
        following.cancel()
        #expect(await eventually { await speech.dropped.sorted() == ["de-DE", "fr-FR"] })
    }

    @Test func aLanguageThatIsDroppedIsNoLongerListenedTo() async {
        script.preferences.systemLanguages = ["ja-JP", "ko-KR"]
        for language in ["ja", "ko"] { script.preferences.languages.add(language) }
        let texts = texts()
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        #expect(await isKnown("ja", texts))
        #expect(await isKnown("ko", texts))
        script.preferences.languages.remove("ja")
        #expect(await eventually { await speech.dropped == ["ja"] })
        #expect(await speech.asked.sorted() == ["ja", "ko"])
    }

    @Test func aLanguageWhoseStatesEndedIsAskedAgain() async {
        script.preferences.systemLanguages = ["ja-JP"]
        let texts = texts()
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        texts.need([request("de-DE")])
        #expect(await isKnown("de-DE", texts))
        await speech.finish("de-DE")
        // One change is enough, also when the end was not noticed before it.
        script.preferences.languages.add("ja")
        #expect(await eventually(within: .seconds(20)) { await speech.timesAsked("de-DE") == 2 })
    }

    @Test func aChangeBeforeTheStatesEndedIsNotMissed() async {
        script.preferences.systemLanguages = ["ja-JP"]
        let texts = texts()
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        texts.need([request("de-DE")])
        #expect(await isKnown("de-DE", texts))
        script.preferences.languages.add("ja")
        // The change was taken in while the states of the other one went on.
        #expect(await isKnown("ja", texts))
        #expect(await speech.timesAsked("de-DE") == 1)
        await speech.finish("de-DE")
        #expect(await eventually(within: .seconds(20)) { await speech.timesAsked("de-DE") == 2 })
    }

    /// The downloads stay the same ones, and only the system's list says that one is there now.
    @Test func aLanguageTheSystemNamesLaterIsAskedAgain() async {
        let texts = texts()
        let following = Task { await texts.follow() }
        defer { following.cancel() }
        texts.need([request("de-DE")])
        #expect(await isKnown("de-DE", texts))
        await speech.finish("de-DE")
        script.preferences.systemLanguages = ["de-DE"]
        #expect(await eventually(within: .seconds(20)) { await speech.timesAsked("de-DE") == 2 })
    }
}

/// A queue that counts who listens to it.
private actor CountedWork: WorkQueueService {
    private(set) var listeners = 0

    func snapshot() -> WorkSnapshot { WorkSnapshot() }
    func snapshots() -> AsyncStream<WorkSnapshot> {
        listeners += 1
        return AsyncStream { $0.finish() }
    }
    func endings() -> AsyncStream<WorkEnding> { AsyncStream { $0.finish() } }
    func doNext(_ id: WorkJobID) {}
    func pause(_ id: WorkJobID) {}
    func resume(_ id: WorkJobID) {}
    func cancel(_ id: WorkJobID) {}
    func retry(_ id: WorkJobID) {}
    func dismiss(_ id: WorkJobID) {}
    func continueInLowPower() {}
}

@Suite @MainActor struct PreparingFollowingTests {
    @Test(arguments: [false, true])
    func onlyWhoAsksListensToTheQueueForParakeet(tracks: Bool) async {
        let work = CountedWork(), script = SettingsScript(models: ScriptedModelStore(.ready), work: work), assets = AssetStates()
        let following = Task {
            await assets.follow([.parakeet], services: script.services, speech: script.speech, tracksPreparing: tracks)
        }
        #expect(await eventually { assets.states[.parakeet] == .ready })
        // Once it has ended, nothing more can start to listen.
        following.cancel()
        await following.value
        #expect(await work.listeners == (tracks ? 1 : 0))
    }
}

/// A wait that is over is not kept.
@Suite(.timeLimit(.minutes(1))) @MainActor struct LanguageSwitchEndTests {
    private func states() -> (AsyncStream<ModelSetupState>, AsyncStream<ModelSetupState>.Continuation) {
        AsyncStream.makeStream(of: ModelSetupState.self)
    }

    @Test(arguments: [ModelSetupState.ready, .failed(code: "X", message: "No.")])
    func aWaitThatEndedByItselfIsTakenOff(end: ModelSetupState) async {
        let switches = LanguageSwitches()
        let (stream, continuation) = states()
        let wait = switches.wait(for: "fa", states: { stream }) {}
        #expect(switches.isWaiting(for: "fa"))
        continuation.yield(.notInstalled)
        continuation.yield(end)
        await wait.value
        #expect(!switches.isWaiting(for: "fa"))
    }

    @Test func anEarlierWaitThatEndsLateLeavesTheNewerOne() async {
        let switches = LanguageSwitches()
        let (first, _) = states()
        let (second, continuation) = states()
        let earlier = switches.wait(for: "fa", states: { first }) {}
        let later = switches.wait(for: "fa", states: { second }) {}
        await earlier.value
        #expect(switches.isWaiting(for: "fa"))
        continuation.yield(.ready)
        await later.value
        #expect(!switches.isWaiting(for: "fa"))
    }
}
