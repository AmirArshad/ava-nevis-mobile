import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct WaitingFilesModelTests {
    private let file = ScriptedShelf.sample()

    @Test func unknownLibraryKeepsCopyAndDefersArrival() async throws {
        let shelf = ScriptedShelf([file])
        let unknown = ImportSystem.Value(true)
        var opened: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, isAlreadyImported: { _ in
            if unknown.value { throw ScriptedShelf.Unreadable() }
            return false
        }, openForConfirm: { opened.append($0.id) })
        await waiting.refreshAndAct()
        #expect(try await shelf.files() == [file])
        #expect(opened.isEmpty)
        #expect(!waiting.takeTabSwitch())
        unknown.value = false
        await waiting.refreshAndAct()
        #expect(opened == [file.id])
    }

    @Test func savedCopyWithFailedCleanupStaysVisibleAndNeverReopens() async {
        let shelf = ScriptedShelf([file], canRemove: false)
        var opened: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, isAlreadyImported: { _ in true },
                                        openForConfirm: { opened.append($0.id) })
        await waiting.refreshAndAct()
        #expect(waiting.files.map(\.id) == [file.id])
        #expect(waiting.notRemoved == file.title)
        #expect(!waiting.takeTabSwitch())
        #expect(opened.isEmpty)
        await shelf.set(canRemove: true)
        await waiting.refreshAndAct()
        #expect(waiting.files.isEmpty)
        #expect(await shelf.removed == [file.id])
        #expect(waiting.notRemoved == nil)
    }

    @Test func onlyUnlockedWindowMayClaimArrival() async {
        let shelf = ScriptedShelf([file])
        let access = ImportSystem.Value(RecordingStartAccess.loading)
        var opened: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, access: { access.value }, openForConfirm: { opened.append($0.id) })
        for state in [RecordingStartAccess.loading, .needsSetup, .locked] {
            access.value = state
            await waiting.refreshAndAct()
            #expect(opened.isEmpty)
            #expect(await shelf.shown.isEmpty)
        }
        access.value = .open
        async let first: Void = waiting.refreshAndAct()
        async let second: Void = waiting.refreshAndAct()
        _ = await (first, second)
        #expect(opened == [file.id])
        access.value = .locked
        #expect(!waiting.takeTabSwitch())
        access.value = .open
        #expect(waiting.takeTabSwitch())
        #expect(!waiting.takeTabSwitch())
        await waiting.refreshAndAct()
        #expect(opened == [file.id])
    }

    @Test func busyArrivalWaitsWithoutInterruptingOrOpeningLater() async {
        let shelf = ScriptedShelf([file])
        let busy = ImportSystem.Value(true)
        var opened: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, isBusy: { busy.value }, openForConfirm: { opened.append($0.id) })
        await waiting.refreshAndAct()
        busy.value = false
        await waiting.refreshAndAct()
        #expect(waiting.files.map(\.id) == [file.id])
        #expect(opened.isEmpty)
        #expect(!waiting.takeTabSwitch())
        #expect(await shelf.shown == [file.id])
    }

    @Test func aNoticeThatIsToldOnceIsNotTakenAway() async {
        let bench = ImportBench(ScriptedImporter(.success(ScriptedImporter.sample()), leftovers: ["Interview"]))
        defer { bench.removeDefaults() }
        await bench.model.settleLeftovers()
        #expect(bench.model.hasUnreadNotice)
        let waiting = WaitingFilesModel(
            shelf: ScriptedShelf([file]), hasUnreadNotice: { bench.model.hasUnreadNotice }, openForConfirm: { bench.model.choose($0) }
        )
        await waiting.refreshAndAct()
        #expect(waiting.takeTabSwitch())
        #expect(bench.model.result == .unfinished(["Interview"]))
        #expect(waiting.files.map(\.id) == [file.id])
    }

    @Test func batchOpensListOnlyOnce() async {
        let other = ScriptedShelf.sample(id: ImportID().rawValue)
        let shelf = ScriptedShelf([file, other])
        let waiting = WaitingFilesModel(shelf: shelf, openForConfirm: { _ in Issue.record("Unexpected confirmation") })
        await waiting.refreshAndAct()
        #expect(waiting.takeTabSwitch())
        #expect(!waiting.takeTabSwitch())
        #expect(await shelf.shown == [file.id, other.id])
    }

    @Test func watcherCatchesArrivalBetweenLaunchScanAndSubscription() async {
        let shelf = ScriptedShelf()
        let waiting = WaitingFilesModel(shelf: shelf)
        await waiting.load()
        await shelf.arrive(file)
        waiting.follow()
        #expect(await eventually { waiting.tabSwitchToken != nil })
    }

    @Test func aLockBeforeTheTabSwitchOnlyDelaysIt() async {
        let access = ImportSystem.Value(RecordingStartAccess.open)
        let waiting = WaitingFilesModel(shelf: ScriptedShelf([file]), access: { access.value })
        await waiting.refreshAndAct()
        let before = waiting.tabSwitchToken
        access.value = .locked
        #expect(!waiting.takeTabSwitch())
        access.value = .open
        await waiting.actOnArrivals()
        // The windows look when the token changes.
        #expect(waiting.tabSwitchToken != before)
        #expect(waiting.takeTabSwitch())
    }

    @Test func aSlowOlderReadingNeverReplacesANewerOne() async throws {
        let shelf = ScriptedShelf([file])
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let asked = ImportSystem.Value(0)
        let waiting = WaitingFilesModel(shelf: shelf, isAlreadyImported: { _ in
            asked.value += 1
            if asked.value == 1 { for await _ in gate {} }
            return false
        })
        let older = Task { await waiting.load() }
        #expect(await eventually { asked.value == 1 })
        try await shelf.remove(file.id)
        let newer = Task { await waiting.load() }
        for _ in 0..<50 { await Task.yield() }
        open.finish()
        await older.value
        await newer.value
        #expect(waiting.files.isEmpty)
    }

    @Test func anUncheckedOrSavedFileCannotBeImported() async {
        let other = ScriptedShelf.sample(id: ImportID().rawValue), third = ScriptedShelf.sample(id: ImportID().rawValue)
        let saved = other.id, unknown = third.id
        let waiting = WaitingFilesModel(shelf: ScriptedShelf([file, other, third], canRemove: false), isAlreadyImported: {
            if $0 == unknown { throw ScriptedShelf.Unreadable() }
            return $0 == saved
        })
        await waiting.load()
        #expect(waiting.files.count == 3)
        #expect(waiting.canImport(file.id) && !waiting.canImport(saved) && !waiting.canImport(unknown))
        let display = WaitingFilesDisplay(files: waiting.files, alreadySaved: waiting.alreadySaved, unchecked: waiting.unchecked)
        #expect(display.canImport(file) && !display.canImport(other) && !display.canImport(third))
        #expect(display.canRemove(other) && display.canRemove(third))
        #expect(display.importedFiles == [other] && display.badgeCount == 2 && display.isLibraryUnknown)
        // Dismissed, it is not said again with every look at the folder.
        waiting.dismissNotRemoved()
        await waiting.load()
        #expect(waiting.notRemoved == nil)
    }

    @Test func aTappedFileWaitsForTheUnlockAndOpensOnce() async {
        let other = ScriptedShelf.sample()
        let shelf = ScriptedShelf([file, other])
        let access = ImportSystem.Value(RecordingStartAccess.locked)
        var straight: [ImportID] = [], confirmed: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, access: { access.value },
                                        openForConfirm: { confirmed.append($0.id) }, openStraight: { straight.append($0.id) })
        await waiting.openTapped(file.id)?.value
        await waiting.refreshAndAct()
        #expect(straight.isEmpty)
        access.value = .open
        await waiting.actOnArrivals()
        await waiting.refreshAndAct()
        #expect(straight == [file.id])
        #expect(confirmed.isEmpty)
        #expect(waiting.takeTabSwitch())
        // Also one that was shown before.
        await waiting.openTapped(other.id)?.value
        #expect(straight == [file.id, other.id])
    }

    /// An import begun by the tap would take the notice away unread.
    @Test func aTapLeavesAnUnreadNotice() async {
        var straight: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: ScriptedShelf([file]), hasUnreadNotice: { true }, openStraight: { straight.append($0.id) })
        await waiting.openTapped(file.id)?.value
        #expect(straight.isEmpty)
        #expect(waiting.takeTabSwitch())
        #expect(waiting.canImport(file.id))
    }

    @Test func aTapOnAFileThatIsGoneOpensNothing() async {
        let shelf = ScriptedShelf([])
        var straight: [ImportID] = []
        let waiting = WaitingFilesModel(shelf: shelf, openStraight: { straight.append($0.id) })
        await waiting.openTapped(file.id)?.value
        #expect(straight.isEmpty)
        #expect(!waiting.takeTabSwitch())
    }
}

/// A waiting file in the import itself.
@MainActor
@Suite struct SharedImportTests {
    private let file = ScriptedShelf.sample()

    private func bench(_ importer: ScriptedImporter) -> (ImportBench, ImportSystem.Value<Int>) {
        let bench = ImportBench(importer), tidied = ImportSystem.Value(0)
        bench.model.onSavedSharedFile = { if !Task.isCancelled { tidied.value += 1 } }
        return (bench, tidied)
    }

    @Test func aSavedFileKeepsItsIDAndItsCopyGoesOnce() async {
        let (bench, tidied) = bench(ScriptedImporter(.success(ScriptedImporter.sample())))
        defer { bench.removeDefaults() }
        bench.model.choose(file)
        #expect(await eventually { bench.model.state.stage == .confirming })
        #expect(bench.model.currentSharedID == file.id)
        bench.model.start()
        #expect(await eventually { bench.saved != nil })
        #expect(await bench.importer.ids == [file.id])
        #expect(tidied.value == 1)
        #expect(bench.model.currentSharedID == nil)
        // It is AvaNevis's own: no access to open, no folder to clear.
        await bench.expectEverythingGivenBack(opened: 0)
    }

    @Test func aCancelThatComesTooLateStillRemovesTheCopy() async {
        let (bench, tidied) = bench(ScriptedImporter(.success(ScriptedImporter.sample()), steps: [.converting(seconds: 1, total: 2)], holdsRun: true))
        defer { bench.removeDefaults() }
        bench.model.choose(file)
        #expect(await eventually { bench.model.state.stage == .confirming })
        bench.model.start()
        #expect(await eventually { await bench.importer.isHolding && bench.model.state.fraction != nil })
        bench.model.cancel()
        // The engine had begun to save when the Cancel arrived.
        await bench.importer.report(.saving)
        await bench.importer.release()
        #expect(await eventually { bench.model.state.stage == .idle })
        #expect(tidied.value == (bench.saved == nil ? 0 : 1))
    }

    @Test func cancelRefusalAnotherFileAndARecordingLeaveItWaiting() async {
        let (bench, tidied) = bench(ScriptedImporter(.success(ScriptedImporter.sample()), result: .failure(.noSound)))
        defer { bench.removeDefaults() }
        await bench.follow()
        let model = bench.model
        model.choose(file)
        #expect(await eventually { model.state.stage == .confirming })
        model.cancel()
        #expect(model.currentSharedID == nil)
        model.choose(file)
        #expect(await eventually { model.state.stage == .confirming })
        model.start()
        #expect(await eventually { bench.refusal != nil })
        model.choose(file)
        #expect(await eventually { model.state.stage == .confirming })
        await bench.choose()
        #expect(model.currentSharedID == nil)
        model.cancel()
        await bench.record()
        model.choose(file)
        #expect(model.currentSharedID == nil)
        #expect(bench.refusal != nil)
        #expect(tidied.value == 0)
    }

    @Test func aTappedFileIsImportedAndItsRecordingOpenedOnce() async {
        for isOpenAlready in [false, true] {
            let (bench, _) = bench(ScriptedImporter(.success(ScriptedImporter.sample())))
            if isOpenAlready {
                bench.model.choose(file)
                #expect(await eventually { bench.model.state.stage == .confirming })
            }
            bench.model.openStraight(file)
            #expect(await eventually { bench.model.recordingToOpen != nil })
            #expect(bench.model.hasSavedSharedFile)
            #expect(await bench.importer.ids == [file.id])
            #expect(bench.model.takeRecordingToOpen() == ScriptedImporter.sampleRecording.recordingID)
            #expect(bench.model.takeRecordingToOpen() == nil)
            bench.removeDefaults()
        }
    }

    @Test func aTappedFileStopsAtTheQuestionWithoutAnEngine() async {
        let bench = ImportBench(engine: nil)
        defer { bench.removeDefaults() }
        bench.model.openStraight(file)
        #expect(await eventually { bench.model.state.stage == .confirming })
        await bench.model.refresh()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(bench.model.state.stage == .confirming)
        #expect(await bench.importer.ids.isEmpty)
        // Started by hand after that, it goes the usual way.
        bench.model.start()
        #expect(await eventually { bench.saved != nil })
        #expect(bench.model.recordingToOpen == nil)
    }

    @Test func aTappedFileDisturbsNothing() async {
        let (bench, _) = bench(ScriptedImporter(.success(ScriptedImporter.sample())))
        defer { bench.removeDefaults() }
        await bench.follow()
        await bench.choose()
        bench.model.openStraight(file)
        #expect(bench.model.currentSharedID == nil)
        #expect(bench.model.state.stage == .confirming)
        bench.model.cancel()
        await bench.record()
        bench.model.openStraight(file)
        #expect(bench.model.currentSharedID == nil)
        #expect(bench.refusal == nil)
    }
}
