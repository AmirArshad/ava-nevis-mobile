import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor @Suite struct RecentlyDeletedModelTests {
    private let library = LibraryDouble()
    private let jobs = TranscriptionDouble()
    private let first = deletedSample("a", title: "First", bytes: 2_000)
    private let second = deletedSample("b", title: "Second", bytes: 3_000)

    private func loaded(_ entries: [DeletedRecording]? = nil) async -> RecentlyDeletedModel {
        await library.set(entries: entries ?? [first, second])
        let model = RecentlyDeletedModel(library: library, transcription: jobs)
        await model.load()
        return model
    }

    private func problem(_ model: RecentlyDeletedModel) -> String? {
        if case .problem(_, let message) = model.question { message } else { nil }
    }

    @Test func theListKeepsTheLibrarysOrderAndFollowsIt() async {
        await library.set(entries: [first, second])
        let model = RecentlyDeletedModel(library: library, transcription: jobs)
        #expect(model.phase == .loading)
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.phase == .ready })
        #expect(model.entries == [first, second])
        #expect(model.byteCount == 5_000)

        let third = deletedSample("c")
        await library.set(entries: [third, first, second])
        await library.send(.recentlyDeletedChanged)
        #expect(await eventually { model.entries == [third, first, second] })

        await library.set(entries: [])
        await library.send(.reloaded)
        #expect(await eventually { model.entries.isEmpty && model.byteCount == 0 })
    }

    @Test func aListThatCannotBeReadSaysWhyAndRecovers() async {
        await library.set(failure: .writeFailed("No access"))
        let model = await loaded()
        #expect(model.phase == .failed("No access"))
        await library.set(failure: nil)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.entries.count == 2)
    }

    @Test func theScreenIsReadInOneLook() async {
        await library.set(unreadableEntries: [UnreadableDeletedEntry(id: DeletedRecordingID("bad"))])
        await library.set(extraBytes: 500)
        let model = await loaded()
        #expect(model.entries == [first, second])
        #expect(model.unreadableCount == 1)
        #expect(model.unreadable.map(\.id.rawValue) == ["bad"])
        #expect(model.byteCount == 5_500, "the library's own figure")
        #expect(await library.deletedReads == 1)
    }

    @Test func withoutTheLibrarysFigureTheEntriesAreAddedUp() async {
        await library.set(extraBytes: 500)
        await library.set(byteCountFailure: .writeFailed("No access"))
        let model = await loaded()
        #expect(model.phase == .ready)
        #expect(model.byteCount == 5_000)
    }

    @Test func restoreBringsItBackThenWakesTheQueue() async {
        let log = CallLog()
        await library.set(log: log)
        await jobs.set(log: log)
        let model = await loaded()
        await model.restore(first)
        #expect(await log.calls == ["library restore entry-a", "queue resume"])
        #expect(await library.items.map(\.id.rawValue) == ["a"])
        #expect(model.entries == [second])
        #expect(model.question == nil)
    }

    @Test func aFailedRestoreIsReportedAndWakesNothing() async {
        let model = await loaded()
        await library.set(failure: .writeFailed("Full"))
        await model.restore(first)
        #expect(problem(model) == "Full")
        #expect(await jobs.resumes == 0)

        // Gone meanwhile: the user asked for something that did not happen.
        await library.set(failure: nil)
        await model.restore(deletedSample("gone"))
        #expect(problem(model) == "This recording is no longer in Recently Deleted.")
        #expect(model.entries.count == 2)
    }

    @Test func deleteNowRemovesOneAndReportsFailure() async {
        let model = await loaded()
        await library.set(failure: .writeFailed("No access"))
        await model.deleteNow(first)
        #expect(problem(model) == "No access")
        await library.set(failure: nil)
        model.question = nil

        await model.deleteNow(first)
        #expect(await library.calls == ["delete now entry-a", "delete now entry-a"])
        #expect(model.entries == [second])
        // Already gone is what was asked for.
        await model.deleteNow(first)
        #expect(model.question == nil)
        #expect(await jobs.calls.isEmpty)
    }

    @Test func deleteAllAsksWithTheNumberAsOfNow() async {
        let model = await loaded()
        // Another window has restored one since.
        await library.set(entries: [second])
        await model.askDeleteAll()
        #expect(model.question == .deleteAll([second.id]))
        #expect(await library.calls.isEmpty, "asking deletes nothing")

        // One comes in while the question is open. It was not asked about.
        await library.set(entries: [first, second])
        await library.set(failure: .writeFailed("No access"))
        await model.deleteAll([second.id])
        #expect(problem(model) == "No access")
        await library.set(failure: nil)
        await model.deleteAll([second.id])
        #expect(model.entries == [first])
        #expect(await library.calls == ["delete all entry-b", "delete all entry-b"])

        model.question = nil
        await library.set(entries: [])
        await model.askDeleteAll()
        #expect(model.question == nil, "nothing to ask about")
    }

    @Test func whatCannotBeReadIsCounted() async {
        await library.set(unreadable: 2)
        let model = await loaded([])
        #expect(model.phase == .ready && model.entries.isEmpty)
        #expect(model.unreadableCount == 2)
        // There is nothing that could be deleted.
        await model.askDeleteAll()
        #expect(model.question == nil)
        await library.set(unreadable: 0)
        await model.load()
        #expect(model.unreadableCount == 0)
    }

    /// The library throws, and the recording is back all the same.
    @Test func aRestoreInDoubtThatHappenedIsNotCalledFailed() async {
        let model = await loaded()
        await library.set(doubt: .writeFailed("Full"))
        await model.restore(first)
        #expect(model.question == nil)
        #expect(model.entries == [second])
        #expect(await jobs.resumes == 1)
    }

    /// Another entry could not be read before, and still cannot.
    @Test func anUnreadableEntryDoesNotMakeARestoreInDoubtFailed() async {
        await library.set(unreadable: 1)
        let model = await loaded()
        await library.set(doubt: .writeFailed("Full"))
        await model.restore(first)
        #expect(model.question == nil)
        #expect(model.entries == [second])
        #expect(model.unreadableCount == 1)
        #expect(await jobs.resumes == 1)
    }

    @Test func aDeleteInDoubtThatHappenedIsNotCalledFailed() async {
        await library.set(items: [sample("x")])
        await library.set(doubt: .writeFailed("Full"))
        let actions = RecordingActions(library: library, transcription: jobs)
        await actions.delete(sample("x"))
        #expect(actions.question == nil)
        #expect(await jobs.calls == ["drop x"])
    }

    @Test(arguments: [
        (0.0, "30 days left"), (0.5, "30 days left"), (1, "29 days left"), (28, "2 days left"), (28.9, "2 days left"),
        (29, "1 day left"), (29.99, "1 day left"), (30, "Due to be deleted"), (45, "Due to be deleted"),
        // The clock was set back.
        (-400, "30 days left"),
    ])
    func theTimeLeftIsInWholeDays(daysAgo: Double, text: String) {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(HistoryText.timeLeft(for: deletedSample("a", at: now.addingTimeInterval(-daysAgo * 86_400)), now: now) == text)
    }

    @Test func whatTheLibraryCallsDueIsDue() {
        #expect(HistoryText.timeLeft(for: deletedSample("a", isDue: true), now: .now) == "Due to be deleted")
    }

    @Test func theWordsNameTheRule() {
        #expect(HistoryText.deleteMessage.contains("Moves to Recently Deleted"))
        #expect(HistoryText.deleteMessage.contains("30 days"))
        #expect(HistoryText.deleteMessage.contains("using storage until deleted permanently"))
        #expect(HistoryText.deleteAllMessage(count: 1) == "This deletes 1 recording for good. This cannot be undone.")
        #expect(HistoryText.deleteAllMessage(count: 12) == "This deletes 12 recordings for good. This cannot be undone.")
        #expect(HistoryText.unreadableEntries(count: 1) == "1 recording here cannot be read right now. It is kept.")
        #expect(HistoryText.unreadableEntries(count: 3) == "3 recordings here cannot be read right now. They are kept.")
        let rule = HistoryText.recentlyDeletedRule(bytes: 5_000_000)
        #expect(rule.contains("30 days") && rule.contains(Int64(5_000_000).formatted(.byteCount(style: .file))))
    }
}

@MainActor @Suite struct HistoryAndRecentlyDeletedTests {
    @Test func historyPurgesEachTimeItOpensAndCounts() async {
        let library = LibraryDouble([sample("a")])
        await library.set(entries: [deletedSample("b"), deletedSample("c", isDue: true)])
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        let opened = Task { await model.run() }
        #expect(await eventually { model.deletedCount == 1 })
        #expect(await library.purges == 1)
        opened.cancel()
        await opened.value

        let again = Task { await model.run() }
        defer { again.cancel() }
        #expect(await eventually { await library.purges == 2 })
    }

    @Test func aFailingPurgeIsNotShown() async {
        let library = LibraryDouble([sample("a")])
        await library.set(purgeFailure: .writeFailed("No access"))
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { await library.purges == 1 })
        #expect(model.phase == .ready)
        #expect(model.rows.count == 1)
        // The list still follows the library.
        try? await library.delete(RecordingID("a"))
        #expect(await eventually { model.rows.isEmpty && model.deletedCount == 1 })
    }

    /// The way there stays, also when nothing there can be read.
    @Test func whatCannotBeReadCountsToo() async {
        let library = LibraryDouble()
        await library.set(unreadable: 1)
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        await model.apply(.recentlyDeletedChanged)
        #expect(model.deletedCount == 1)
    }

    @Test func anUnknownNumberIsNotZero() async {
        let library = LibraryDouble()
        let model = HistoryModel(library: library, transcription: TranscriptionDouble())
        await library.set(failure: .writeFailed("No access"))
        await model.apply(.recentlyDeletedChanged)
        #expect(model.deletedCount == nil)
    }
}
