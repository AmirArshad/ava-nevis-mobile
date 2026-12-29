import AVCore
import Foundation
import Testing
@testable import AvaNevis

/// What the queue is told about a recording before it makes a job for it.
@MainActor @Suite struct LateLanguagesTests {
    private let library = LibraryDouble()
    private let preferences = SettingsScript().preferences
    private var late: LateLanguages { LateLanguages(preferences: preferences, library: library) }
    private let french = TranscriptionRequest(engine: .parakeetV3, language: "fr")

    @Test func aChoiceMadeDuringSavingIsKnownUntilTheRecordingHasIt() async {
        let session = CaptureSessionID()
        let (recording, other) = (sample("a"), sample("b"))
        await library.set(items: [recording, other])
        await library.set(savedFrom: session, recording.id)
        preferences.lateLanguages = [session.rawValue: french, "elsewhere": TranscriptionRequest(engine: .parakeetV3, language: "it")]
        #expect(await late.request(for: recording) == french)
        #expect(await late.request(for: other) == nil)

        // Another choice came meanwhile, and that one is not delivered yet.
        await late.took(TranscriptionRequest(engine: .parakeetV3, language: "de"), for: recording.id)
        #expect(preferences.lateLanguages.count == 2)
        await late.took(french, for: recording.id)
        #expect(Array(preferences.lateLanguages.keys) == ["elsewhere"])
        #expect(await late.request(for: recording) == nil)
    }

    @Test func aLanguageWithoutAnEngineGetsOneOnceThereIsOne() async {
        let recording = sample("a", request: TranscriptionRequest(engine: .unassigned, language: "ja"))
        #expect(await late.request(for: recording) == nil)
        preferences.systemLanguages = ["ja-JP"]
        #expect(await late.request(for: recording) == TranscriptionRequest(engine: .appleSpeech, language: "ja"))
        #expect(await late.request(for: sample("b", request: french)) == nil)
    }

    @Test func aLateChoiceWithoutAnEngineGetsOneToo() async {
        let session = CaptureSessionID()
        let recording = sample("a")
        await library.set(items: [recording])
        await library.set(savedFrom: session, recording.id)
        preferences.lateLanguages = [session.rawValue: TranscriptionRequest(engine: .unassigned, language: "ja")]
        preferences.systemLanguages = ["ja-JP"]
        let japanese = TranscriptionRequest(engine: .appleSpeech, language: "ja")
        #expect(await late.request(for: recording) == japanese)
        await late.took(japanese, for: recording.id)
        #expect(preferences.lateLanguages.isEmpty)
    }

    @Test func whoWantedNoEngineGetsNoneUntilTheLanguagesAreEdited() async {
        preferences.keep(engine: nil, language: "de")
        preferences.systemLanguages = []
        let recording = sample("a", request: TranscriptionRequest(engine: .unassigned, language: "de"))
        #expect(await late.request(for: recording) == nil)
        preferences.languages.add("it")
        #expect(await late.request(for: recording) == TranscriptionRequest(engine: .parakeetV3, language: "de"))
    }
}
