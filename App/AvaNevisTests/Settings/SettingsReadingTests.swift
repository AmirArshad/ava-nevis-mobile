import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
private func makeModel(
    _ script: SettingsScript, details: (any ModelSetupDetailsProviding)? = nil, storage: (any StorageReporting)? = nil
) -> ModelSetupModel {
    ModelSetupModel(
        setup: script.models, details: details ?? script.models, storage: storage ?? script.storage,
        preferences: script.preferences, deviceName: "iPhone"
    )
}

/// The scripted store's facts, counting how often they are asked for.
private actor CountedDetails: ModelSetupDetailsProviding {
    private let store: ScriptedModelStore
    private(set) var factsReads = 0

    init(_ store: ScriptedModelStore) { self.store = store }

    func facts(for model: ModelID, deviceName: String) async -> ModelFacts? {
        factsReads += 1
        return await store.facts(for: model, deviceName: deviceName)
    }
    func progressDetails(of model: ModelID) async -> ModelProgressDetails? { await store.progressDetails(of: model) }
    func checkFiles(of model: ModelID) async throws(ModelSetupError) -> Bool { try await store.checkFiles(of: model) }
    func setMobileDataAllowed(_ allowed: Bool) async { await store.setMobileDataAllowed(allowed) }
}

/// Answers with what is true when asked. The first answer arrives only once released.
private actor SlowStorage: StorageReporting {
    private var bytes: Int64 = 1
    private var holds = true
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }

    func set(_ bytes: Int64) { self.bytes = bytes }
    func release() { held?.resume(); held = nil }
    private func answer() async -> Int64 {
        let answer = bytes
        if holds {
            holds = false
            await withCheckedContinuation { held = $0 }
        }
        return answer
    }

    func freeBytes() async -> Int64? { await answer() }
    func usage() async -> StorageUsage {
        StorageUsage(recordings: await answer(), recentlyDeleted: nil, models: 0, exports: 0, free: nil)
    }
    func prepareExports() {}
    func exportedFiles() -> ExportedFiles { ExportedFiles() }
    func deleteExportedFiles() {}
}

@MainActor private final class Flag { var isSet = false }

/// Asks while an older question is unanswered, then lets the older answer arrive.
@MainActor
private func overlap(_ storage: SlowStorage, _ ask: @escaping @MainActor () async -> Void) async {
    let older = Task { await ask() }
    #expect(await eventually { await storage.isHolding })
    await storage.set(2)
    let newerDone = Flag()
    let newer = Task { await ask(); newerDone.isSet = true }
    // Time for the newer question to be answered first, if nothing holds it back.
    _ = await eventually(within: .seconds(2)) { newerDone.isSet }
    await storage.release()
    await older.value
    await newer.value
}

@Suite @MainActor struct SettingsReadingTests {
    @Test func openingReadsTheFactsOnceAndComingBackReadsThemAgain() async {
        let script = SettingsScript()
        let details = CountedDetails(script.models)
        let model = makeModel(script, details: details)
        let first = Task { await model.observe() }
        #expect(await eventually { model.state == .notInstalled })
        #expect(await details.factsReads == 1)
        first.cancel()
        await first.value
        await script.storage.setFree(7)
        let again = Task { await model.observe() }
        #expect(await eventually { model.freeBytes == 7 })
        #expect(await details.factsReads == 2)
        again.cancel()
    }

    @Test func aNewKindOfStateReadsTheFactsAndProgressDoesNot() async {
        func downloading(_ bytes: Int64) -> ModelSetupState {
            .downloading(receivedBytes: bytes, totalBytes: 100, fraction: Double(bytes) / 100)
        }
        let script = SettingsScript(models: ScriptedModelStore(downloading(1)))
        let details = CountedDetails(script.models)
        let model = makeModel(script, details: details)
        let watching = Task { await model.observe() }
        #expect(await eventually { model.state == downloading(1) })
        await script.models.set(downloading(2))
        await script.models.set(downloading(3))
        #expect(await eventually { model.state == downloading(3) })
        #expect(await details.factsReads == 1)
        await script.models.set(.ready)
        #expect(await eventually { model.state == .ready })
        #expect(await details.factsReads == 2)
        watching.cancel()
    }

    @Test func anOlderReadingOfTheFactsDoesNotOverwriteANewerOne() async {
        let storage = SlowStorage()
        let model = makeModel(SettingsScript(), storage: storage)
        await overlap(storage) { await model.refresh() }
        #expect(model.freeBytes == 2)
    }

    @Test func anOlderMeasurementDoesNotOverwriteANewerOne() async {
        let storage = SlowStorage()
        let measured = StorageUsageModel()
        await overlap(storage) { await measured.refresh(storage) }
        #expect(measured.usage?.recordings == 2)
    }

    @Test func aFirstAnswerIsNoChange() {
        #expect(!StorageUsageModel.isChange(from: nil, to: false))
        #expect(!StorageUsageModel.isChange(from: nil, to: true))
        #expect(!StorageUsageModel.isChange(from: false, to: nil))
        #expect(StorageUsageModel.isChange(from: true, to: false))
        #expect(StorageUsageModel.isChange(from: false, to: true))
    }

    @Test func anOlderReadingOfTheEnginesDoesNotOverwriteANewerOne() async {
        let transcription = SlowEngines()
        let model = EngineChoiceModel(
            transcription: transcription, preferences: SettingsScript().preferences, deviceName: "iPhone",
            deviceLanguages: []
        )
        let older = Task { await model.load() }
        #expect(await eventually { await transcription.isHolding })
        await transcription.set(.ready)
        let newerDone = Flag()
        let newer = Task { await model.load(); newerDone.isSet = true }
        _ = await eventually(within: .seconds(2)) { newerDone.isSet }
        await transcription.release()
        await older.value
        await newer.value
        #expect(model.availability[.parakeetV3] == .ready)
    }
}

/// One engine. The first question about it is answered only once released, with
/// what was true when it was asked.
private actor SlowEngines: TranscriptionService {
    private var current = EngineAvailability.needsSetup
    private var holds = true
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }

    func set(_ availability: EngineAvailability) { current = availability }
    func release() { held?.resume(); held = nil }

    func engines() -> [EngineDescriptor] {
        [EngineDescriptor(id: .parakeetV3, name: "Parakeet v3", summary: "", languages: [], requiredModel: nil)]
    }
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability {
        let answer = current
        if holds {
            holds = false
            await withCheckedContinuation { held = $0 }
        }
        return answer
    }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {}
    func cancel(_ id: RecordingID) {}
    func dropJobIfDeleted(_ id: RecordingID) {}
    func resumePending() {}
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) -> TranscriptionJobState? { nil }
    func jobStates() -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> { AsyncStream { $0.finish() } }
}
