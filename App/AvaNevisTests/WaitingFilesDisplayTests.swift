import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite struct WaitingFilesDisplayTests {
    private let firstID = ImportID(rawValue: "10000000-0000-0000-0000-000000000001")
    private let secondID = ImportID(rawValue: "20000000-0000-0000-0000-000000000002")
    private let thirdID = ImportID(rawValue: "30000000-0000-0000-0000-000000000003")

    private func file(
        _ id: ImportID,
        name: String = "Planning call.m4a",
        byteCount: Int64 = 41_200_000,
        receivedAt: Date = Date(timeIntervalSince1970: 1_798_300_000)
    ) -> SharedFile {
        ScriptedShelf.sample(name, id: id.rawValue, byteCount: byteCount, receivedAt: receivedAt)
    }

    // MARK: Visibility & headings

    @Test func emptyReadableListHidesSectionAndBadge() {
        let display = WaitingFilesDisplay(files: [])
        #expect(!display.showsSection)
        #expect(display.badgeCount == 0)
        #expect(display.badgeCount == 0)
        #expect(display.otherWaitingText == nil)
        #expect(!display.showsLastKnownLabel)
        #expect(display.heading == "Waiting to import (0)")
    }

    @Test func unreadableFolderShowsSectionWithoutCountAndMarksLastKnownRows() {
        let empty = WaitingFilesDisplay(files: [], isUnreadable: true)
        #expect(empty.showsSection)
        #expect(empty.heading == "Waiting to import")
        #expect(!empty.showsLastKnownLabel)

        let stale = WaitingFilesDisplay(files: [file(firstID)], isUnreadable: true)
        #expect(stale.showsSection)
        #expect(stale.heading == "Waiting to import")
        #expect(stale.showsLastKnownLabel)
    }

    @Test func copiesOfImportedFilesDoNotCountAsWaiting() {
        let waiting = file(firstID, name: "A.m4a", receivedAt: .distantPast), imported = file(secondID, name: "B.m4a", receivedAt: .distantPast)
        let both = WaitingFilesDisplay(files: [waiting, imported], alreadySaved: [secondID])
        #expect(both.waitingFiles == [waiting] && both.importedFiles == [imported])
        #expect(both.badgeCount == 1 && both.heading == ImportWording.waitingHeading(count: 1) && both.showsWaitingHeading)
        let one = WaitingFilesDisplay(files: [imported], alreadySaved: [secondID])
        #expect(one.badgeCount == 0 && !one.showsWaitingHeading && one.showsSection)
        #expect(!one.canImport(imported) && one.canRemove(imported))
    }

    @Test func noNumberWhileTheFolderCannotBeRead() {
        let display = WaitingFilesDisplay(files: [file(firstID, name: "A.m4a", receivedAt: .distantPast)], isUnreadable: true)
        #expect(display.badgeCount == 0 && display.otherWaitingText == nil && display.hasError)
    }

    @Test func failedRemovalKeepsSectionVisibleEvenIfListEmpty() {
        let display = WaitingFilesDisplay(files: [], notRemoved: "Planning call")
        #expect(display.showsSection)
        #expect(display.heading == "Waiting to import (0)")
    }

    @Test func appLockHidesSectionBadgeAndOtherWaitingText() {
        let display = WaitingFilesDisplay(
            files: [file(firstID), file(secondID)],
            isUnreadable: true,
            notRemoved: "Planning call",
            isLocked: true
        )
        #expect(!display.showsSection)
        #expect(display.badgeCount == 0)
        #expect(display.badgeCount == 0)
        #expect(display.otherWaitingText == nil)
    }

    // MARK: Exclusion & counts

    @Test func excludesActiveSharedFileByIDFromBadgeAndOtherCount() {
        let files = [file(firstID), file(secondID), file(thirdID)]
        let noneExcluded = WaitingFilesDisplay(files: files, excluding: nil)
        #expect(noneExcluded.badgeCount == 3)
        #expect(noneExcluded.badgeCount == 3)
        #expect(noneExcluded.otherWaitingText == "3 other files waiting")

        let oneExcluded = WaitingFilesDisplay(files: files, excluding: secondID)
        #expect(oneExcluded.badgeCount == 2)
        #expect(oneExcluded.badgeCount == 2)
        #expect(oneExcluded.otherWaitingText == "2 other files waiting")
        #expect(oneExcluded.otherFiles.map(\.id) == [firstID, thirdID])

        let oneLeft = WaitingFilesDisplay(files: [file(firstID), file(secondID)], excluding: firstID)
        #expect(oneLeft.badgeCount == 1)
        #expect(oneLeft.otherWaitingText == "1 other file waiting")

        let noneLeft = WaitingFilesDisplay(files: [file(firstID)], excluding: firstID)
        #expect(noneLeft.badgeCount == 0)
        #expect(noneLeft.otherWaitingText == nil)
    }

    @Test func duplicateFilenamesStillExcludeOnlyByID() {
        let files = [
            file(firstID, name: "Voice memo.m4a"),
            file(secondID, name: "Voice memo.m4a"),
        ]
        let display = WaitingFilesDisplay(files: files, excluding: firstID)
        #expect(display.otherFiles.map(\.id) == [secondID])
        #expect(display.badgeCount == 1)
    }

    // MARK: Button availability

    @Test func recordingDisablesImportButKeepsRemoveEnabled() {
        let target = file(firstID)
        let display = WaitingFilesDisplay(files: [target], canImport: false)
        #expect(!display.canImport(target))
        #expect(display.canRemove(target))
    }

    @Test func removingRowDisablesBothActionsOnlyOnThatRow() {
        let first = file(firstID)
        let second = file(secondID)
        let display = WaitingFilesDisplay(files: [first, second], removing: [firstID], canImport: true)
        #expect(!display.canImport(first))
        #expect(!display.canRemove(first))
        #expect(display.canImport(second))
        #expect(display.canRemove(second))
    }

    // MARK: Focus after removal

    @Test func choosesNextRowAfterRemovalOrFallsBackToPreviousOrHeading() {
        let a = file(firstID)
        let b = file(secondID)
        let c = file(thirdID)
        let d = file(ImportID(rawValue: "40000000-0000-0000-0000-000000000004"))

        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: firstID, from: [a, b, c], remaining: [b, c]) == secondID)
        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: secondID, from: [a, b, c], remaining: [a, c]) == thirdID)
        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: thirdID, from: [a, b, c], remaining: [a, b]) == secondID)
        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: firstID, from: [a], remaining: []) == nil)
        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: firstID, from: [a, b], remaining: [d, b]) == secondID)
        #expect(WaitingFilesDisplay.nextFocusRow(afterRemoving: firstID, from: [a, b], remaining: [d]) == d.id)
    }

    // MARK: Wording

    @Test func waitingWordingFormatsTodayAndOlderDatesWithoutRawErrors() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_GB")
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 16, minute: 0))!
        let earlierToday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 14, minute: 32))!
        let older = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 9, minute: 15))!

        let todayText = ImportWording.receivedDate(earlierToday, now: now, calendar: calendar, locale: locale)
        #expect(todayText.hasPrefix("Today, "))
        #expect(todayText.contains("14:32"))

        let olderText = ImportWording.receivedDate(older, now: now, calendar: calendar, locale: locale)
        #expect(!olderText.hasPrefix("Today"))
        #expect(olderText.contains("2026"))
        #expect(olderText.contains("9:15"))

        let facts = ImportWording.waitingFacts(byteCount: 41_200_000, receivedAt: earlierToday, now: now, calendar: calendar, locale: locale)
        #expect(facts.contains(ImportWording.size(41_200_000)))
        #expect(facts.contains(" · "))
        #expect(facts.contains(todayText))
    }

    @Test func copyUsesPlainBritishWordingAndNeverNamesPlatform() {
        let strings = [
            ImportWording.waitingHeading(count: nil),
            ImportWording.waitingHeading(count: 3),
            ImportWording.waitingUnreadableTitle,
            ImportWording.waitingUnreadableDetail(hasLastKnown: true),
            ImportWording.waitingUnreadableDetail(hasLastKnown: false),
            ImportWording.lastKnownFiles,
            ImportWording.notRemovedTitle("Planning call"),
            ImportWording.notRemovedDetail,
            ImportWording.removeConfirmTitle("گفت‌وگوی باغ ۲.m4a"),
            ImportWording.removeConfirmMessage,
            ImportWording.otherWaiting(count: 1) ?? "",
            ImportWording.otherWaiting(count: 4) ?? "",
        ]
        for text in strings {
            #expect(!text.contains("iOS"), "\(text)")
            #expect(!text.contains("iPadOS"), "\(text)")
            #expect(!text.contains("!"), "\(text)")
            #expect(!text.contains("please"), "\(text)")
            #expect(!text.contains("just"), "\(text)")
        }
        #expect(ImportWording.otherWaiting(count: 0) == nil)
        #expect(ImportWording.otherWaiting(count: 1) == "1 other file waiting")
        #expect(ImportWording.otherWaiting(count: 4) == "4 other files waiting")
        #expect(ImportWording.removeConfirmTitle("گفت‌وگوی باغ ۲.m4a") == "Remove “\u{2068}گفت‌وگوی باغ ۲.m4a\u{2069}”?")
        #expect(ImportWording.notRemovedTitle("Planning call") == "Couldn’t remove “Planning call”")
    }

    // MARK: WaitingFilesModel with ScriptedShelf

    @MainActor @Test func modelLoadsNewestFirstAndTracksUnreadableAndRemovalFailure() async {
        let older = file(firstID, name: "Older.m4a", receivedAt: Date(timeIntervalSince1970: 1_000))
        let newer = file(secondID, name: "گفت‌وگوی باغ ۲.m4a", receivedAt: Date(timeIntervalSince1970: 2_000))
        let shelf = ScriptedShelf([older, newer], isReadable: true, canRemove: true)
        let model = WaitingFilesModel(shelf: shelf)

        await model.load()
        #expect(!model.isUnreadable)
        #expect(model.files.map(\.id) == [secondID, firstID])

        await shelf.set(isReadable: false)
        await model.load()
        #expect(model.isUnreadable)
        // Last-known rows stay available.
        #expect(model.files.map(\.id) == [secondID, firstID])

        await shelf.set(isReadable: true, canRemove: false)
        await model.load()
        #expect(!model.isUnreadable)

        await model.remove(secondID)
        #expect(model.notRemoved == "گفت‌وگوی باغ ۲")
        #expect(model.files.map(\.id) == [secondID, firstID])
        #expect(model.removing.isEmpty)

        model.dismissNotRemoved()
        #expect(model.notRemoved == nil)

        await shelf.set(canRemove: true)
        await model.remove(secondID)
        #expect(model.notRemoved == nil)
        #expect(model.files.map(\.id) == [firstID])
        #expect(await shelf.removed == [secondID])
    }
}
