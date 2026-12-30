import AVCore
import AVModels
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
    func deletePartial(of model: ModelID) async throws(ModelSetupError) { try await store.deletePartial(of: model) }
}

private actor CountedStorage: StorageReporting {
    private(set) var measured = 0

    func usage() async -> StorageUsage {
        measured += 1
        return StorageUsage(recordings: 0, recentlyDeleted: nil, models: 0, exports: 0, free: nil)
    }
    func freeBytes() async -> Int64? { nil }
    func prepareExports() async throws {}
    func exportedFiles() async -> ExportedFiles { ExportedFiles() }
    func deleteExportedFiles() async throws {}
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

/// Asks while an older question is unanswered. The newer answer does not wait for it, and
/// the older one, when it arrives at last, changes nothing.
@MainActor
private func overlap(_ storage: SlowStorage, _ ask: @escaping @MainActor () async -> Void, _ check: @MainActor () -> Bool) async {
    let older = Task { await ask() }
    #expect(await eventually { await storage.isHolding })
    await storage.set(2)
    let newer = Task { await ask() }
    #expect(await eventually(check), "one that hangs holds back the next")
    await storage.release()
    await older.value
    await newer.value
    #expect(check())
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

    /// The first page of Settings shows neither free storage nor why a model has to stay.
    @Test func aRowAsksOnlyForWhatItShows() async {
        let script = SettingsScript()
        let model = ModelSetupModel(
            model: ModelCatalogue.summaryGemma, services: script.services, dependencies: script.dependencies, preferences: script.preferences
        )
        var asked = 0
        model.isAppleAvailable = { asked += 1; return true }
        let row = Task { await model.observe(forRow: true) }
        #expect(await eventually { model.state != nil })
        #expect(model.facts != nil && model.freeBytes == nil && asked == 0)
        row.cancel()
        await row.value
        let page = Task { await model.observe() }
        #expect(await eventually { model.freeBytes != nil })
        #expect(asked == 1)
        page.cancel()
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
        await overlap(storage) { await model.refresh() } _: { model.freeBytes == 2 }
    }

    @Test func openingMeasuresOnceAndOnlyAChangeOfFilesMeasuresAgain() async {
        let storage = CountedStorage()
        let measured = StorageUsageModel()
        await measured.refresh(storage)
        // The states arrive one after the other after the page has opened.
        var before: [String: Bool] = [:]
        for now in [["a": false], ["a": false, "b": false], ["a": false, "b": false, "c": true]] {
            await measured.refresh(storage, after: before, became: now)
            before = now
        }
        #expect(await storage.measured == 1)

        // One finishes, one begins to download, and one begins to be removed.
        for (count, now) in [
            (2, ["a": false, "b": false, "c": false]), (3, ["a": true, "b": false, "c": false]),
            (4, ["a": true, "b": true, "c": false]),
        ] {
            await measured.refresh(storage, after: before, became: now)
            before = now
            #expect(await storage.measured == count)
        }
        await measured.refresh(storage, after: before, became: before)
        #expect(await storage.measured == 4)
    }

    @Test func anOlderMeasurementDoesNotOverwriteANewerOne() async {
        let storage = SlowStorage()
        let measured = StorageUsageModel()
        await overlap(storage) { await measured.refresh(storage) } _: { measured.usage?.recordings == 2 }
    }

}
