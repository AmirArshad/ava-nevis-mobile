import AVCore
import AVModels
import Foundation
import SwiftUI
import Testing
@testable import AvaNevis

private actor SpeakersDouble: SpeakerLibrary, SpeakerService {
    var found: RecordingSpeakers?
    var isLabelable = true
    /// Of the text as it is now.
    var hash = "hash"
    var state = SpeakerAvailability.ready
    var job: SpeakerJobState?
    var failure: SpeakerSaveError?
    private(set) var calls: [String] = []
    private(set) var requests: [SpeakerRequest] = []
    /// How often the whole source was read, with its timings.
    private(set) var sourceReads = 0
    private(set) var availabilityReads = 0
    private var listeners: [AsyncStream<SpeakerJobUpdate>.Continuation] = []

    func set(found: RecordingSpeakers?) { self.found = found }
    func set(hash: String) { self.hash = hash }
    func set(state: SpeakerAvailability) { self.state = state }
    func set(failure: SpeakerSaveError?) { self.failure = failure }
    func set(isLabelable: Bool) { self.isLabelable = isLabelable }
    func send(_ state: SpeakerJobState?, for id: RecordingID) {
        job = state == .completed ? nil : state
        listeners.forEach { $0.yield(SpeakerJobUpdate(recordingID: id, state: state)) }
    }

    func speakers(for id: RecordingID) -> RecordingSpeakers? { found }
    func speakerSource(for id: RecordingID) throws -> SpeakerSource? {
        sourceReads += 1
        return SpeakerSource(audio: URL(filePath: "/a.opus"), hash: try labelableHash())
    }
    func speakerSourceHash(for id: RecordingID) throws -> String? { try labelableHash() }
    private func labelableHash() throws -> String {
        guard isLabelable else { throw SpeakerSaveError.notLabelable }
        return hash
    }
    func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) {}
    func speakersAreSaved(by job: WorkJobID, for id: RecordingID) -> Bool { false }
    func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) throws {
        calls.append("name \(label) \(name) \(hash)")
        if let failure { throw failure }
    }
    func removeSpeakers(from id: RecordingID, stamp: String) throws {
        calls.append("remove \(stamp)")
        if let failure { throw failure }
    }
    func availability() -> SpeakerAvailability { availabilityReads += 1; return state }
    func start(_ id: RecordingID, _ request: SpeakerRequest) { requests.append(request) }
    func setAutomatic(_ isOn: Bool) async {}
    /// Every choice it was told.
    private(set) var chosen: [ModelID?] = []
    func setModel(_ model: ModelID?) { chosen.append(model) }
    func cancel(_ id: RecordingID) { calls.append("cancel") }
    func dropAfterSetup(of models: [ModelID]) { calls.append("drop") }
    func jobState(for id: RecordingID) -> SpeakerJobState? { job }
    func jobStates() -> [RecordingID: SpeakerJobState] { job.map { [RecordingID("job"): $0] } ?? [:] }
    func jobUpdates() -> AsyncStream<SpeakerJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: SpeakerJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
}

private func speakers(_ names: [String?], lines: [String?], count: Int? = nil, model: String = SpeakerEngineName.model) -> RecordingSpeakers {
    RecordingSpeakers(
        speakers: names.enumerated().map { RecordingSpeaker(label: "Speaker \($0.offset + 1)", name: $0.element, sample: 0...5) },
        lines: lines, hash: "hash",
        handwork: TranscriptHandwork(speakerNames: names.compactMap(\.self), textEdited: false, stamp: "stamp"),
        result: count.map { RecordingSpeakers.Result(model: model, speakerCount: $0, completedAt: nil) }
    )
}

@MainActor @Suite struct RecordingSpeakersModelTests {
    private let id = RecordingID("1")
    private let double = SpeakersDouble()
    private let library = LibraryDouble([sample("1", status: .completed)])
    private let spoken = RecordBench.Spoken()
    private let page: RecordingDetailModel
    private let model: RecordingSpeakersModel

    init() async {
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: ScriptedModelStore(.ready),
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        page = RecordingDetailModel(id: id, library: library, transcription: services.transcription, speakers: double)
        model = RecordingSpeakersModel(page: page, services: services) { [spoken] in spoken.texts.append($0) }
        await library.set(Transcript(segments: [
            TranscriptSegment(start: 0, end: 5, text: "Secret words", speaker: nil), TranscriptSegment(start: 5, end: 9, text: "More", speaker: nil),
        ], language: "en", duration: 9, engineRun: HistoryFixture.run), for: id)
        await double.set(found: speakers([], lines: [nil, nil]))
        await page.load()
    }

    private func following(_ body: () async throws -> Void) async throws {
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability != nil })
        try await body()
    }

    @Test func labelsComeWithTheEndOfTheWork() async throws {
        #expect(model.isNew && page.canFindSpeakers)
        try await following {
            await double.send(.running(fraction: 0.5), for: id)
            #expect(await eventually { model.isWorking })
            // Of another recording.
            await double.send(.failed(.notLabelable), for: RecordingID("2"))
            await double.set(found: speakers(["Sara", nil], lines: ["Speaker 1", "Speaker 2"], count: 2))
            await double.send(.completed, for: id)
            #expect(await eventually { !model.isWorking && spoken.texts == ["2 speakers found"] })
            #expect(page.timeline.voices == ["Speaker 1", "Speaker 2"])
            #expect(!model.isNew && model.outcome == nil)
        }
    }

    /// Nothing is left to see in the text, so the page says it once where it was asked for.
    @Test(arguments: [0, 1]) func oneOrNoneIsSaidWhereItWasAsked(count: Int) async throws {
        try await following {
            await double.set(found: speakers([], lines: [nil, nil], count: count))
            await double.send(.completed, for: id)
            #expect(await eventually { model.found?.result?.speakerCount == count })
            #expect(model.outcome == nil)
            model.find()
            await double.send(.completed, for: id)
            #expect(await eventually { model.outcome == (count == 1 ? "One speaker found" : "No speakers found") })
        }
    }

    @Test func aCancelIsSaidWhenItHappened() async throws {
        try await following {
            await double.send(.running(fraction: 0.1), for: id)
            #expect(await eventually { model.isWorking })
            model.cancel()
            #expect(await eventually { await double.calls == ["cancel"] })
            #expect(spoken.texts.isEmpty)
            await double.send(nil, for: id)
            #expect(await eventually { spoken.texts == ["Finding speakers cancelled"] })
            // One that nobody asked for ended by itself: no news.
            await double.send(.preparing, for: id)
            #expect(await eventually { model.isWorking })
            await double.send(nil, for: id)
            #expect(await eventually { !model.isWorking })
            #expect(spoken.texts.count == 1)
        }
    }

    @Test func whatIsAskedFirst() async throws {
        try await following {
            model.find()
            #expect(await eventually { await double.requests == [SpeakerRequest()] })
            await double.set(found: speakers(["Sara", nil], lines: ["Speaker 1", "Speaker 2"], count: 2))
            await page.load()
            model.find(4)
            let handwork = TranscriptHandwork(speakerNames: ["Sara"], textEdited: false, stamp: "stamp")
            #expect(model.question == .findAgain(4, handwork))
            #expect(await double.requests.count == 1)
            model.find(4, replacing: handwork, .keepAlongside)
            #expect(await eventually {
                await double.requests.last == SpeakerRequest(speakers: 4, replacement: ReplacementAnswer(choice: .keepAlongside, stamp: "stamp"))
            })
        }
        // Without the models there is nothing to start.
        await double.set(state: .needsSetup)
        try await following {
            #expect(await eventually { model.availability == .needsSetup })
            model.question = nil
            model.find()
            #expect(model.isSettingUp && model.question == nil)
            #expect(await double.requests.count == 2)
        }
    }

    /// The timings of a long recording take a while to read, and the page has no use for them.
    @Test func thePageAsksOnlyForTheHashOfTheSource() async throws {
        #expect(page.canFindSpeakers)
        await page.load()
        #expect(await double.sourceReads == 0)
        await double.set(isLabelable: false)
        await page.load()
        #expect(!page.canFindSpeakers)
    }

    /// Each stream starts with the state that is there already, which is no news.
    @Test func openingAPageAsksAboutTheModelsOnce() async {
        let store = FirstStateStore()
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { await store.dealtWith == SpeakerModels.all.count })
        #expect(await double.availabilityReads == 1)
    }

    /// One of the two arrives while the transcript stays open and the other one fails.
    @Test func theOfferedSizeFollowsBothInstallations() async throws {
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let communitySize = try #require(try ModelCatalogue.bundled()[community]).totalSizeBytes
        let nemotronSize = try #require(try ModelCatalogue.bundled()[nemotron]).totalSizeBytes
        let store = ScriptedModelStore(separate: [:])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        preferences.speakerModel = nemotron
        let running = Task { await model.run() }
        defer { running.cancel() }
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(communitySize + nemotronSize))
        })
        await store.set(.ready, of: community)
        await store.set(.failed(code: "X", message: "No."), of: nemotron)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(nemotronSize))
        })
        await store.set(.ready, of: nemotron)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .noDownloadNeeded)
        })
    }

    @Test func withNothingChosenTheOfferIsTheRecommendedModel() async throws {
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let communitySize = try #require(try ModelCatalogue.bundled()[community]).totalSizeBytes
        let nemotronSize = try #require(try ModelCatalogue.bundled()[nemotron]).totalSizeBytes
        let store = ScriptedModelStore(separate: [:])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        preferences.speakerModel = community
        let running = Task { await model.run() }
        defer { running.cancel() }
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: community, size: .bytes(communitySize))
        })
        preferences.speakerModel = nil
        preferences.wantedSpeakerModel = nil
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(communitySize + nemotronSize))
        })
        #expect(preferences.speakerModel == nil && preferences.wantedSpeakerModel == nil)
        #expect(model.availability == .needsSetup)
        model.find()
        #expect(model.isSettingUp)
    }

    @Test func whatIsHereComesBeforeADownloadAndAWishBeforeBoth() async throws {
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let c = try #require(try ModelCatalogue.bundled()[community]).totalSizeBytes
        let n = try #require(try ModelCatalogue.bundled()[nemotron]).totalSizeBytes
        let store = ScriptedModelStore(separate: [community: .ready])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        let running = Task { await model.run() }
        defer { running.cancel() }

        // Who has Community-1 is offered it, and no download.
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: community, size: .noDownloadNeeded)
        })

        // Nemotron 3 alone still needs Community-1.
        await store.set(.notInstalled, of: community)
        await store.set(.ready, of: nemotron)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(c))
        })

        await store.set(.ready, of: community)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .noDownloadNeeded)
        })

        // Wanted model while setup is outstanding: show it, without setting speakerModel.
        await store.set(.notInstalled, of: community)
        await store.set(.notInstalled, of: nemotron)
        preferences.wantedSpeakerModel = nemotron
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(c + n))
        })
        #expect(preferences.speakerModel == nil)
    }

    @Test func missingCatalogueSizeIsUnavailableNeverZeroOrPartial() async throws {
        struct MissingSizeStore: ModelSetupService {
            let descriptors: [ModelDescriptor]
            func models() async -> [ModelDescriptor] { descriptors }
            func state(of model: ModelID) async -> ModelSetupState { .notInstalled }
            func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> {
                AsyncStream { $0.yield(.notInstalled) }
            }
            func install(_ model: ModelID) async throws(ModelSetupError) { throw .unknownModel(model) }
            func cancel(_ model: ModelID) async {}
            func remove(_ model: ModelID) async throws(ModelSetupError) {}
            func installedLocation(of model: ModelID) async -> URL? { nil }
        }
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let store = MissingSizeStore(descriptors: [
            ModelDescriptor(id: community, name: "Community-1", purpose: "", kind: .pinnedDownload, downloadSize: nil,
                            source: nil, revision: "rev", license: nil, attribution: nil),
            ModelDescriptor(id: nemotron, name: "Nemotron 3", purpose: "", kind: .pinnedDownload, downloadSize: 123_456,
                            source: nil, revision: "rev", license: nil, attribution: nil),
        ])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        await model.follow(preferences)
        #expect(model.download == SpeakerDownload(id: nemotron, size: .unavailable))
        #expect(model.download?.text == "Size unavailable")
    }

    @Test(arguments: [
        ModelSetupState.waiting(.waitingForWiFi),
        .downloading(receivedBytes: 10, totalBytes: 100, fraction: 0.1),
        .verifying,
    ])
    func activeSpeakerDownloadSuppressesOfferIndependently(active: ModelSetupState) async throws {
        let community = ModelCatalogue.speakers
        let store = ScriptedModelStore(separate: [:])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability == .needsSetup && !model.hasActiveSpeakerDownload })

        await store.set(active, of: community)
        #expect(await eventually { model.hasActiveSpeakerDownload })

        await store.set(.failed(code: "X", message: "No."), of: community)
        #expect(await eventually { !model.hasActiveSpeakerDownload })
    }

    @Test func alreadyRunningDownloadSuppressesOfferBeforeRunStarts() async throws {
        let community = ModelCatalogue.speakers
        let store = ScriptedModelStore(separate: [community: .downloading(receivedBytes: 25, totalBytes: 100, fraction: 0.25)])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability == .needsSetup && model.hasActiveSpeakerDownload })
    }

    @Test(.timeLimit(.minutes(1))) func finishingDownloadNeverClearsSuppressionBeforeFreshSizesArrive() async throws {
        actor DelayedStore: ModelSetupService {
            let descriptors: [ModelDescriptor]
            var states: [ModelID: ModelSetupState] = [:]
            private var continuations: [ModelID: [AsyncStream<ModelSetupState>.Continuation]] = [:]
            private var holdCatalogReads = false
            private var didEnterHold = false
            private var modelsGates: [CheckedContinuation<Void, Never>] = []
            private var modelsEntered: CheckedContinuation<Void, Never>?
            private var subscribedWaiter: CheckedContinuation<Void, Never>?

            init(descriptors: [ModelDescriptor]) { self.descriptors = descriptors }

            func waitForStreamsSubscribed(expected: Int) async {
                if continuations.count >= expected { return }
                await withCheckedContinuation { subscribedWaiter = $0 }
            }

            func holdNextCatalogRead() {
                holdCatalogReads = true
                didEnterHold = false
            }
            func waitForHeldCatalogRead() async {
                if didEnterHold { return }
                await withCheckedContinuation { modelsEntered = $0 }
            }
            func releaseHeldCatalogRead() {
                holdCatalogReads = false
                let gates = modelsGates
                modelsGates.removeAll()
                gates.forEach { $0.resume() }
            }
            func set(_ state: ModelSetupState, of model: ModelID) {
                states[model] = state
                continuations[model]?.forEach { $0.yield(state) }
            }

            func models() async -> [ModelDescriptor] {
                if holdCatalogReads, states[ModelCatalogue.speakers] == .ready {
                    didEnterHold = true
                    modelsEntered?.resume()
                    modelsEntered = nil
                    await withCheckedContinuation { modelsGates.append($0) }
                }
                return descriptors
            }
            func state(of model: ModelID) async -> ModelSetupState { states[model] ?? .notInstalled }
            func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> {
                let (stream, continuation) = AsyncStream.makeStream(of: ModelSetupState.self)
                continuations[model, default: []].append(continuation)
                continuation.yield(states[model] ?? .notInstalled)
                if continuations.count >= SpeakerModels.all.count {
                    subscribedWaiter?.resume()
                    subscribedWaiter = nil
                }
                return stream
            }
            func install(_ model: ModelID) async throws(ModelSetupError) { throw .unknownModel(model) }
            func cancel(_ model: ModelID) async {}
            func remove(_ model: ModelID) async throws(ModelSetupError) {}
            func installedLocation(of model: ModelID) async -> URL? { nil }
        }

        let community = ModelCatalogue.speakers
        let bundled = try #require(try ModelCatalogue.bundled()[community])
        let store = DelayedStore(descriptors: [
            ModelDescriptor(
                id: community, name: "Community-1", purpose: "", kind: .pinnedDownload,
                downloadSize: bundled.totalSizeBytes, source: nil, revision: "rev", license: nil, attribution: nil
            ),
        ])
        await store.set(.downloading(receivedBytes: 10, totalBytes: 100, fraction: 0.1), of: community)
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let preferences = SettingsScript().preferences
        preferences.speakerModel = community
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let running = Task { await model.run() }
        defer { running.cancel() }
        await model.follow(preferences)
        #expect(await eventually {
            model.hasActiveSpeakerDownload
                && model.availability == .needsSetup
                && model.download == SpeakerDownload(id: community, size: .bytes(bundled.totalSizeBytes))
        })

        // Ensure run() has subscribed to every speaker state stream before finishing the download.
        await store.waitForStreamsSubscribed(expected: SpeakerModels.all.count)

        // Finish download while holding the refresh catalogue read: suppression must stay on while sizes are stale.
        await store.holdNextCatalogRead()
        let entered = Task { await store.waitForHeldCatalogRead() }
        await double.set(state: .ready)
        await store.set(.ready, of: community)
        await entered.value
        #expect(model.hasActiveSpeakerDownload, "must stay suppressed until refreshed sizes and availability publish")
        #expect(model.download == SpeakerDownload(id: community, size: .bytes(bundled.totalSizeBytes)))

        await store.releaseHeldCatalogRead()
        #expect(await eventually {
            !model.hasActiveSpeakerDownload
                && model.availability == .ready
                && model.download == SpeakerDownload(id: community, size: .noDownloadNeeded)
        })
    }

    @Test func speakerOptionChangeDuringReadingRefreshesDownloadOptions() async throws {
        let community = ModelCatalogue.speakers
        let nemotron = ModelCatalogue.speakersNemotron
        let communitySize = try #require(try ModelCatalogue.bundled()[community]).totalSizeBytes
        let nemotronSize = try #require(try ModelCatalogue.bundled()[nemotron]).totalSizeBytes
        let store = ScriptedModelStore(separate: [:])
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let preferences = SettingsScript().preferences
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let running = Task { await model.run() }
        defer { running.cancel() }

        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(communitySize + nemotronSize))
        })

        preferences.wantedSpeakerModel = community
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: community, size: .bytes(communitySize))
        })

        preferences.speakerModel = nemotron
        await model.follow(preferences)
        #expect(await eventually {
            model.download == SpeakerDownload(id: nemotron, size: .bytes(communitySize + nemotronSize))
        })
    }

    /// The model was removed while it waited: the way to the setup is there, and the job stays.
    @Test func waitingForTheModelIsWork() async throws {
        let id = page.id
        let following = Task { await model.run() }
        defer { following.cancel() }
        #expect(await eventually { model.availability != nil })
        await double.send(.waiting(.needsSetup), for: id)
        #expect(await eventually { model.job == .waiting(.needsSetup) })
        #expect(model.isWorking && model.failure == nil)
    }

    /// The setup was opened from here. What comes of it is said, as after a tap on "Find speakers".
    @Test func thisTranscriptFollowsTheSetup() async throws {
        await double.set(state: .needsSetup)
        let store = ScriptedModelStore(separate: [:])
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let model = RecordingSpeakersModel(page: page, services: services) { [spoken] in spoken.texts.append($0) }
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability == .needsSetup })
        #expect(model.recordingToLabel == id)
        model.isSettingUp = true
        await double.send(.waiting(.needsSetup), for: id)
        #expect(await eventually { model.isWorking })
        #expect(!model.followsDownload && spoken.texts.isEmpty, "the setup above says it")
        await store.set(.waiting(.waitingForWiFi), of: ModelCatalogue.speakersNemotron)
        #expect(await eventually { model.followsDownload })
        model.isSettingUp = false
        await double.set(found: speakers([], lines: [nil, nil], count: 1))
        await double.send(.completed, for: id)
        #expect(await eventually { model.outcome == "One speaker found" })
        #expect(model.recordingToLabel == nil)
    }

    @Test func aTranscriptThatCannotHaveSpeakersIsNotPromisedAny() async throws {
        await double.set(state: .needsSetup)
        try await following {
            #expect(await eventually { model.recordingToLabel == id })
            await double.set(isLabelable: false)
            await page.load()
            #expect(model.recordingToLabel == nil)
            await double.set(isLabelable: true)
            await double.set(found: speakers(["Sara"], lines: ["Speaker 1", nil]))
            await page.load()
            #expect(model.recordingToLabel == nil, "it has some")
        }
    }

    @Test func aNameIsForTheTranscriptItWasGivenIn() async throws {
        await double.set(found: speakers([nil, nil], lines: ["Speaker 1", "Speaker 2"], count: 2))
        await page.load()
        model.askName("Speaker 9")
        #expect(model.naming == nil)
        model.askName("Speaker 2")
        let naming = try #require(model.naming)
        #expect(await model.save("سارا", for: naming) == nil)
        #expect(await double.calls == ["name Speaker 2 سارا hash"])
        await double.set(failure: .transcriptChanged)
        #expect(await model.save("Sara", for: naming) == "The transcript has changed. Try again.")

        model.askToRemove()
        await model.remove(try #require(model.found).handwork)
        #expect(await double.calls.last == "remove stamp")
        guard case .problem = model.question else { return #expect(Bool(false), "\(String(describing: model.question))") }
    }

    @Test func nothingIsOfferedWhereNothingCanBeDone() async throws {
        await double.set(isLabelable: false)
        await page.load()
        #expect(!page.canFindSpeakers)
    }

    @Test func everyReasonHasItsWords() {
        let failures: [SpeakerFailure] = [.noTranscript, .transcriptChanged, .notLabelable, .engine("Broken."), .storage("Full.")]
        #expect(Set(failures.map(SpeakerWording.failure)).count == failures.count)
        let reasons: [SpeakerWaitReason] = [
            .transcript, .transcription, .summary, .speakers, .recording, .appNotActive, .needsSetup, .deviceTooHot, .lowMemory, .paused,
        ]
        #expect(Set(reasons.map(SpeakerWording.waiting)).count == reasons.count)
        // A result of the app and one of the desktop are told apart, and both say they can be wrong.
        let own = SpeakerWording.source(.init(model: SpeakerEngineName.model, speakerCount: 2, completedAt: nil))
        let desktop = SpeakerWording.source(.init(model: "speakrs-community1-vbx", speakerCount: 2, completedAt: nil))
        #expect(own.contains("FluidAudio") && !desktop.contains("FluidAudio"))
        #expect([own, desktop, SpeakerWording.source(nil)].allSatisfy { $0.contains("Speakers can be mixed up.") })
    }
}

@MainActor @Suite struct SpeakersAndTextTests {
    /// The text is replaced between the two questions, by one with as many lines.
    @Test(.timeLimit(.minutes(1))) func newSpeakersAreNeverShownOnTheOldText() async throws {
        let id = RecordingID("a")
        func text(_ words: String) -> Transcript {
            Transcript(segments: [TranscriptSegment(start: 0, end: 1, text: words)], language: nil, duration: 1, engineRun: HistoryFixture.run)
        }
        let library = LibraryDouble([sample("a", status: .completed)])
        await library.set(text("old"), for: id)
        let store = SpeakersDouble()
        await store.set(found: speakers([nil], lines: ["Speaker 1"]))
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble(), speakers: store)
        var held = await library.holdNextTranscript().makeAsyncIterator()
        let load = Task { await model.load() }
        let answer = try #require(await held.next())
        await library.set(text("new"), for: id)
        var found = speakers([nil, nil], lines: ["Speaker 2"])
        found.hash = "other"
        await store.set(found: found)
        await store.set(hash: "other")
        answer.resume()
        await load.value
        #expect(model.timeline.lines.map(\.text) == ["new"])
        #expect(model.timeline.voices == ["Speaker 2"])
        #expect(model.canFindSpeakers)
        #expect(await library.transcriptReads == 2)
    }

    /// The text is replaced during both looks, each time by one with as many lines.
    @Test(.timeLimit(.minutes(1))) func twoReplacementsInARowLeaveNoOldLabels() async throws {
        let id = RecordingID("a")
        func text(_ words: String) -> Transcript {
            Transcript(segments: [TranscriptSegment(start: 0, end: 1, text: words)], language: nil, duration: 1, engineRun: HistoryFixture.run)
        }
        func labelled(_ label: String, _ hash: String) -> RecordingSpeakers {
            var found = speakers([nil, nil, nil], lines: [label])
            found.hash = hash
            return found
        }
        let library = LibraryDouble([sample("a", status: .completed)])
        await library.set(text("first"), for: id)
        let store = SpeakersDouble()
        await store.set(found: labelled("Speaker 1", "first"))
        await store.set(hash: "first")
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble(), speakers: store)

        var held = await library.holdNextTranscript().makeAsyncIterator()
        let load = Task { await model.load() }
        let firstLook = try #require(await held.next())
        // The second look gets the speakers of the second text, and the third text.
        await store.set(found: labelled("Speaker 2", "second"))
        await store.set(hash: "second")
        await library.set(text("third"), for: id)
        held = await library.holdNextTranscript().makeAsyncIterator()
        firstLook.resume()
        let secondLook = try #require(await held.next())
        await store.set(found: labelled("Speaker 3", "third"))
        await store.set(hash: "third")
        secondLook.resume()
        await load.value
        #expect(model.timeline.lines.map(\.text) == ["third"])
        #expect(model.timeline.voices == [nil])
        #expect(model.speakers == nil)

        // The update for the last change.
        await model.load(isUpdate: true)
        #expect(model.timeline.lines.map(\.text) == ["third"])
        #expect(model.timeline.voices == ["Speaker 3"])
    }
}

@Suite struct TranscriptAndSpeakerDiscoveryTests {
    private func segment(_ text: String, speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(start: 0, end: 1, text: text, speaker: speaker)
    }

    @Test func enoughSpeechCountsLettersAndDigitsAcrossScripts() {
        #expect(!TranscriptDiscovery.hasEnoughSpeech([segment(String(repeating: "a", count: 79))]))
        #expect(TranscriptDiscovery.hasEnoughSpeech([segment(String(repeating: "a", count: 80))]))
        // Whitespace, punctuation, and speaker names do not count.
        let padded = segment(String(repeating: "a", count: 79) + " ... ! — \n\t ", speaker: "Speaker With A Very Long Name")
        #expect(!TranscriptDiscovery.hasEnoughSpeech([padded]))
        // Persian letters and digits count equally.
        #expect(!TranscriptDiscovery.hasEnoughSpeech([segment(String(repeating: "آ", count: 79))]))
        #expect(TranscriptDiscovery.hasEnoughSpeech([segment(String(repeating: "آ", count: 75) + "۱۲۳۴۵")]))
    }

    @Test func speakerOfferRequiresAllEligibilityConditions() {
        let enough = [segment(String(repeating: "a", count: 80))]
        let short = [segment(String(repeating: "a", count: 79))]
        func show(
            phase: RecordingDetailModel.Phase = .ready,
            problem: String? = nil,
            recordingTranscription: TranscriptionStatus? = .completed,
            canFind: Bool = true,
            isNew: Bool = true,
            segments: [TranscriptSegment]? = nil,
            availability: SpeakerAvailability? = .needsSetup,
            isWorking: Bool = false,
            hasFailure: Bool = false,
            hasOutcome: Bool = false,
            hasActiveDownload: Bool = false,
            dismissed: Bool = false
        ) -> Bool {
            SpeakerDiscovery.shouldShowOffer(
                phase: phase, transcriptProblem: problem, recordingTranscription: recordingTranscription,
                canFindSpeakers: canFind, isNew: isNew,
                segments: segments ?? enough, availability: availability, isWorking: isWorking,
                hasFailure: hasFailure, hasOutcome: hasOutcome, hasActiveSpeakerDownload: hasActiveDownload,
                offerDismissed: dismissed
            )
        }
        #expect(show())
        #expect(!show(segments: short))
        #expect(!show(dismissed: true))
        #expect(!show(phase: .loading))
        #expect(!show(problem: "Unreadable"))
        #expect(!show(recordingTranscription: nil))
        #expect(!show(recordingTranscription: .pending))
        #expect(!show(recordingTranscription: .failed(code: "ENGINE_FAILED", message: "Failed.")))
        #expect(!show(canFind: false))
        #expect(!show(isNew: false))
        #expect(!show(availability: .ready))
        #expect(!show(availability: nil))
        #expect(!show(isWorking: true))
        #expect(!show(hasFailure: true))
        #expect(!show(hasOutcome: true))
        #expect(!show(hasActiveDownload: true))
    }

    @MainActor @Test func failedReplacementWithReadableTranscriptSuppressesOfferButKeepsManualButton() async throws {
        let id = RecordingID("replaced-failed")
        let enough = segment(String(repeating: "a", count: 80))
        let library = LibraryDouble([sample("replaced-failed", status: .failed(code: "ENGINE_FAILED", message: "Failed."))])
        await library.set(Transcript(segments: [enough], language: "en", duration: 10, engineRun: HistoryFixture.run), for: id)
        let double = SpeakersDouble()
        await double.set(found: speakers([], lines: [nil]))
        await double.set(state: .needsSetup)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: ScriptedModelStore(separate: [:]),
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let page = RecordingDetailModel(id: id, library: library, transcription: services.transcription, speakers: double)
        await page.load()
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability == .needsSetup })
        #expect(page.canFindSpeakers)
        #expect(!model.showsOffer(preferences: preferences))

        // Manual Find speakers button remains available when ready regardless of recordingTranscription.
        await double.set(state: .ready)
        await model.follow(preferences)
        #expect(await eventually { model.availability == .ready })
        #expect(model.showsReadyButton)
        #expect(!model.showsOffer(preferences: preferences))
    }

    @MainActor @Test func readyButtonIgnoresDismissalAndShortTranscript() async throws {
        let id = RecordingID("short")
        let library = LibraryDouble([sample("short", status: .completed)])
        await library.set(Transcript(segments: [segment("Hi")], language: "en", duration: 1, engineRun: HistoryFixture.run), for: id)
        let double = SpeakersDouble()
        await double.set(found: speakers([], lines: [nil]))
        await double.set(state: .ready)
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: ScriptedModelStore(.ready),
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let page = RecordingDetailModel(id: id, library: library, transcription: services.transcription, speakers: double)
        await page.load()
        let model = RecordingSpeakersModel(page: page, services: services) { _ in }
        let preferences = SettingsScript().preferences
        preferences.speakerOfferDismissed = true
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability == .ready })
        #expect(model.showsReadyButton)
        #expect(!model.showsOffer(preferences: preferences))
    }
}

@Suite struct SpeakerTimelineTests {
    /// Two people can have the same name, and the lines are put in order.
    @Test func voicesFollowTheLabelsAndNotTheNames() {
        let segments = [(4.0, "Robin"), (0, "Robin"), (8, "Sara")].map { TranscriptSegment(start: $0.0, end: $0.0 + 2, text: "x", speaker: $0.1) }
        let timeline = ReadingTimeline(segments: segments, gaps: [], markers: [], labels: ["Speaker 2", "Speaker 1", "Speaker 3"])
        #expect(timeline.voices == ["Speaker 1", "Speaker 2", "Speaker 3"])
        #expect(timeline.speakers == ["Speaker 1", "Speaker 2", "Speaker 3"])
        #expect(timeline.color(of: "Speaker 1") != timeline.color(of: "Speaker 2"))
        // The desktop's six colours, and from the seventh on again.
        let seven = (1...7).map { TranscriptSegment(start: Double($0), end: Double($0) + 1, text: "x", speaker: "Speaker \($0)") }
        let many = ReadingTimeline(segments: seven, gaps: [], markers: [], labels: seven.map(\.speaker))
        #expect((1...7).map { many.color(of: "Speaker \($0)") } == AvaTheme.speakers + [AvaTheme.speakers[0]])
        // Labels of another transcript are no help.
        #expect(ReadingTimeline(segments: segments, gaps: [], markers: [], labels: ["Speaker 1"]).speakers == ["Robin", "Sara"])
    }
}

@MainActor @Suite struct ExcerptTests {
    private func ready() async -> (PlayerModel, Task<Void, Never>) {
        let player = PlayerModel { AudioPlayerEngine(decoder: CountingDecoder(frameCount: 1), recorder: RecorderDouble()) }
        let running = Task { await player.run { URL(filePath: "/a.opus") } }
        _ = await eventually { player.isReady }
        player.apply(PlaybackSnapshot(position: 0, duration: 60, seek: 0))
        player.show([0.0, 10, 20].map { TranscriptSegment(start: $0, end: $0 + 5, text: "line") })
        return (player, running)
    }

    @Test func thePageKeepsItsPlaceMeanwhile() async throws {
        let (player, running) = await ready()
        defer { running.cancel() }
        player.seek(to: 11)
        let place = player.cursor
        player.playExcerpt(20...24)
        #expect(player.isPlayingExcerpt && !player.isPlaying)
        player.apply(PlaybackSnapshot(phase: .playing, position: 21, duration: 60, seek: 2))
        #expect(player.isPlayingExcerpt && !player.isPlaying && player.position == 11 && player.cursor == place)
        player.apply(PlaybackSnapshot(phase: .playing, position: 24.1, duration: 60, seek: 2))
        #expect(!player.isPlayingExcerpt && !player.isPlaying && player.position == 11 && player.cursor == place)
        // From before the way back.
        player.apply(PlaybackSnapshot(phase: .paused, position: 24.2, duration: 60, seek: 2))
        #expect(player.position == 11)
    }

    @Test func whatPlayedGoesOn() async throws {
        let (player, running) = await ready()
        defer { running.cancel() }
        player.apply(PlaybackSnapshot(phase: .playing, position: 12, duration: 60, seek: 0))
        player.playExcerpt(20...24)
        #expect(player.isPlaying)
        player.endExcerpt()
        #expect(player.isPlaying && player.position == 12)
        // A recording starts while the piece plays: nothing goes on.
        player.playExcerpt(20...24)
        player.apply(PlaybackSnapshot(phase: .playing, position: 21, duration: 60, seek: 3))
        player.apply(PlaybackSnapshot(phase: .paused, position: 21, duration: 60, problem: .recordingInProgress, seek: 3))
        #expect(!player.isPlayingExcerpt && !player.isPlaying && player.position == 12)
    }
}

@MainActor @Suite(.oneAtATimeOnScreen) struct SpeakersOnScreenTests {
    @MainActor @Observable final class Page {
        var timeline = Page.timeline(split: false)
        var extra: CGFloat = 0
        /// Sixty lines of two sentences; later each is two lines with a speaker.
        static func timeline(split: Bool) -> ReadingTimeline {
            let segments = (0..<60).flatMap { index -> [TranscriptSegment] in
                let start = Double(index) * 10
                let first = "Sentence \(index) goes on for a while, so that it takes more than one row on the page of a phone."
                return split
                    ? [TranscriptSegment(start: start, end: start + 5, text: first, speaker: "Speaker 1"),
                       TranscriptSegment(start: start + 5, end: start + 9, text: "Yes.", speaker: "Speaker 2")]
                    : [TranscriptSegment(start: start, end: start + 9, text: first + " Yes.")]
            }
            return ReadingTimeline(segments: segments, gaps: [], markers: [])
        }
    }

    private struct Reader: View {
        let page: Page
        let player: PlayerModel
        let place: ReadingPlace
        var body: some View {
            TranscriptReader(timeline: page.timeline, player: player, openAt: nil, news: page.extra, place: place) {
                Color.red.frame(height: 200 + page.extra)
            }
        }
    }

    /// Until the page is no longer being held and nothing has moved for ten looks in a row.
    private func atRest(_ scroll: UIScrollView, _ place: ReadingPlace) async {
        var last: [CGFloat] = [], same = 0
        #expect(await eventually {
            let now = [scroll.contentOffset.y, scroll.contentSize.height, place.top?.1.minY ?? 0]
            same = now == last && !place.isKept ? same + 1 : 0
            last = now
            return same >= 10
        })
    }

    /// Speakers arrive while the person reads: the passage at the top stays there.
    @Test func thePassageStaysWhereItIs() async throws {
        let page = Page()
        let place = ReadingPlace()
        let player = PlayerModel { AudioPlayerEngine(decoder: CountingDecoder(frameCount: 1), recorder: RecorderDouble()) }
        let hosted = try Hosted(Reader(page: page, player: player, place: place), takesFocus: false)
        #expect(await eventually { hosted.first(UIScrollView.self) != nil && place.height > 0 })
        let scroll = try #require(hosted.first(UIScrollView.self))

        // With the header in view, what is new is meant to be seen.
        let height = scroll.contentSize.height
        page.extra = 60
        #expect(await eventually { scroll.contentSize.height != height })
        #expect(await eventually { abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 2 })

        scroll.contentOffset.y = 1_700
        #expect(await eventually { place.top != nil })
        await atRest(scroll, place)
        let (line, frame) = try #require(place.top)
        let start = page.timeline.lines[line].start

        page.extra = 0
        page.timeline = Page.timeline(split: true)
        #expect(await eventually {
            guard let (now, moved) = place.top else { return false }
            return page.timeline.lines[now].start == start && abs(moved.minY - frame.minY) < 12
        })
        await atRest(scroll, place)
        let (now, moved) = try #require(place.top)
        #expect(page.timeline.lines[now].start == start)
        #expect(abs(moved.minY - frame.minY) < 12, "\(frame) \(moved)")

        // The work has ended or failed: only the header changes.
        let offset = scroll.contentOffset.y
        page.extra = 120
        // What is above the passage grew, so the page has moved under it.
        #expect(await eventually { scroll.contentOffset.y > offset + 60 })
        await atRest(scroll, place)
        let (last, after) = try #require(place.top)
        #expect(last == now)
        #expect(abs(after.minY - moved.minY) < 2, "\(moved) \(after)")
    }

    /// The real page, with everything that it starts when it appears.
    @Test func thePageAsksAboutTheModelsOnceAndAgainForAnotherChoice() async throws {
        let double = SpeakersDouble()
        let store = FirstStateStore()
        let bench = RecordBench()
        let services = AppServices(
            recorder: RecorderDouble(), library: LibraryDouble([sample("a", status: .completed)]), transcription: TranscriptionDouble(),
            models: store, audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let hosted = try Hosted(
            NavigationStack { RecordingDetail(id: RecordingID("a")) }.environment(services).environment(bench.preferences),
            takesFocus: false
        )
        // Every first state has been dealt with, of the summary models too.
        #expect(await eventually { await store.dealtWith == SpeakerModels.all.count + ModelCatalogue.summaryModels.count })
        #expect(await double.availabilityReads == 1)
        #expect(await double.chosen == [nil])

        bench.preferences.speakerModel = ModelCatalogue.speakersNemotron
        #expect(await eventually { await double.availabilityReads == 2 })
        #expect(await double.chosen == [nil, ModelCatalogue.speakersNemotron])
        withExtendedLifetime(hosted) {}
    }

    /// Names, the question about them and the sheet are below the lock's window, and
    /// nothing is said meanwhile.
    @Test func theLockCoversSpeakers() async throws {
        let double = SpeakersDouble()
        await double.set(found: speakers(["Sara", nil], lines: ["Speaker 1", "Speaker 2"], count: 2))
        let library = LibraryDouble([sample("a", status: .completed)])
        await library.set(Transcript(segments: [
            TranscriptSegment(start: 0, end: 5, text: "One", speaker: "Sara"), TranscriptSegment(start: 5, end: 9, text: "Two", speaker: "Speaker 2"),
        ], language: "en", duration: 9, engineRun: HistoryFixture.run), for: RecordingID("a"))
        let script = SettingsScript { $0.appLockEnabled = true }
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: script.models,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), speakers: double, speakerService: double
        )
        let spoken = RecordBench.Spoken()
        let page = RecordingDetailModel(id: RecordingID("a"), library: library, transcription: services.transcription, speakers: double)
        let model = RecordingSpeakersModel(page: page, services: services) { spoken.texts.append($0) }
        model.isLocked = { script.dependencies.appLock.isLocked }
        let player = PlayerModel(services: services)
        await page.load()
        let hosted = try Hosted(
            SpeakersSection(model: model) { _ in .red }
                .task { await model.run() }
                .speakerQuestions(model, player: player)
                .appLock()
                .environment(services)
                .environment(script.dependencies)
                .environment(script.preferences)
        )
        #expect(await eventually { model.availability != nil && hosted.cover != nil })
        model.askName("Speaker 1")
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        #expect(hosted.cover?.isKeyWindow == true && hosted.cover?.isOpaque == true)
        #expect(hosted.cover?.frame == hosted.window.frame)
        await double.send(.running(fraction: 0.5), for: RecordingID("a"))
        #expect(await eventually { model.isWorking })
        await double.send(.completed, for: RecordingID("a"))
        #expect(await eventually { !model.isWorking })
        #expect(spoken.texts.isEmpty)
    }
}
