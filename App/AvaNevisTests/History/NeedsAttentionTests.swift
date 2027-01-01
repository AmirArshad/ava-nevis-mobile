import AVCore
import Foundation
import Testing
@testable import AvaNevis

private let start = Date(timeIntervalSince1970: 1_700_000_000)

private func kept(
    _ id: String = "a", _ condition: KeptCapture.Condition = .cutOff, duration: TimeInterval? = 720, bytes: Int64? = 69_000_000,
    recover: Bool = true, export: Bool = true, deletion: KeptCapture.Deletion = .allowed
) -> KeptCapture {
    KeptCapture(id: CaptureSessionID(rawValue: id), condition: condition, startedAt: start, audioDuration: duration, byteCount: bytes,
                canRecover: recover, canExportRawAudio: export, deletion: deletion, location: "captures/\(id).capture")
}

private func unread(_ id: String, bytes: Int64? = 12_400_000) -> UnreadableDeletedEntry {
    UnreadableDeletedEntry(id: DeletedRecordingID(id), byteCount: bytes)
}

@MainActor
private struct AttentionBench {
    let library: LibraryDouble
    let bench: RecordBench
    let model: NeedsAttentionModel
    var recorder: ScriptedRecorder { bench.recorder }

    init(_ captures: [KeptCapture] = [], findings: [LibraryAttentionItem] = [], recordings: [Recording] = []) async {
        library = LibraryDouble(recordings)
        bench = RecordBench(library: library)
        let spoken = bench.spoken
        model = NeedsAttentionModel(services: bench.services, device: "iPhone") { spoken.texts.append($0) }
        await recorder.leave(captures)
        await library.set(found: LibraryAttention(items: findings))
        await model.load()
    }

    var notice: String? { model.notices.first.map { AttentionWording.text(for: $0) } }
    func subject(_ notice: AttentionNotice) -> String { AttentionWording.subject(of: notice, in: model.library) }
    var failure: RecordWording.Message? {
        if case .failed(let message) = model.captures.first?.state { message } else { nil }
    }
}

@MainActor @Suite struct IncompleteListTests {
    /// "No longer needs attention" is not said about what could not be looked at.
    @Test func aRowStaysWhileNotEverythingCouldBeLookedAt() async {
        let bench = await AttentionBench([kept()])
        await bench.recorder.leave([KeptCapture]())
        await bench.recorder.set(canList: false)
        await bench.model.load()
        #expect(bench.model.captures.map(\.id.rawValue) == ["a"] && bench.model.notices.isEmpty)
        await bench.recorder.set(canList: true)
        await bench.model.load()
        #expect(bench.model.captures.isEmpty && bench.model.notices.count == 1)
    }
}

@MainActor @Suite struct AttentionWordingTests {
    /// The library lists it, so "Not in the library" beside Delete would cost the whole copy.
    @Test(arguments: [KeptCapture.Condition.cutOff, .saveFailed]) func aListedRecordingIsOfferedAsARepair(_ condition: KeptCapture.Condition) {
        var capture = kept("a", condition)
        #expect(entry(capture).reason.contains("Not in the library"))
        capture.repairs = RecordingID("r")
        #expect(entry(capture).title == "Saved recording with damaged audio")
        #expect(entry(capture).reason == "It is in the library. Recover repairs its audio from this copy.")
        #expect(entry(capture).actions == [.recover, .saveRawAudio, .deleteCapture])
    }

    private func entry(_ capture: KeptCapture) -> AttentionEntry { AttentionWording.entry(for: capture) }
    private func entry(_ item: LibraryAttentionItem) -> AttentionEntry {
        AttentionWording.entry(for: LibraryFinding(item: item), in: LibraryAttention())
    }

    @Test func eachConditionOffersWhatIsPossible() {
        #expect(entry(kept()).actions == [.recover, .saveRawAudio, .deleteCapture])
        #expect(entry(kept("a", .saveFailed, export: false)).actions == [.recover, .deleteCapture])
        #expect(entry(kept("a", .unreadable, recover: false, export: false)).actions == [.checkAgain, .deleteCapture])
        #expect(entry(kept("a", .noAudioFound, recover: false, export: false)).actions == [.deleteCapture])
        #expect(entry(kept("a", .newerVersion, recover: false, export: false)).actions == [.deleteCapture])
        #expect(entry(kept("a", .libraryUnavailable, recover: false, export: true, deletion: .libraryUnavailable)).actions
            == [.saveRawAudio, .checkAgain])
        #expect(entry(kept("a", .libraryUnavailable, recover: false, export: false, deletion: .libraryUnavailable)).actions == [.checkAgain])
    }

    @Test(arguments: [KeptCapture.Condition.cutOff, .saveFailed, .unreadable, .noAudioFound, .newerVersion, .libraryUnavailable])
    func withoutTheLibraryThereIsNoDeleteAndAReason(_ condition: KeptCapture.Condition) {
        let entry = entry(kept("a", condition, recover: false, export: false, deletion: .libraryUnavailable))
        #expect(!entry.actions.contains(.deleteCapture))
        #expect(entry.reason.localizedCaseInsensitiveContains("can’t be deleted until the library is readable") || entry.reason.contains("can’t be deleted yet"))
    }

    @Test func factsAreNeverInvented() {
        let known = AttentionWording.facts(of: kept())
        #expect(known.contains("12 minutes") && known.contains("69 MB") && known.contains("2023"))
        var empty = kept(duration: nil, bytes: nil)
        empty.startedAt = nil
        #expect(AttentionWording.facts(of: kept("a", .noAudioFound, duration: 0)).contains("no audio found"))
        #expect(AttentionWording.facts(of: empty) == "Date not known\u{00A0}· length not known\u{00A0}· size not known")
    }

    @Test func theLibrarysFindingsOfferWhatIsPossible() {
        #expect(entry(.libraryUnreadable(reason: "why")).actions == [.checkAgain])
        #expect(entry(.libraryUnreadable(reason: "why")).details == ["why"])
        let recording = sample("r", title: "Choir")
        #expect(entry(.audioMissing(recording)).actions == [.open(recording.id), .deleteRecording(recording)])
        #expect(entry(.audioMissing(recording)).reason.contains("no transcript"))
        #expect(entry(.audioMissing(sample("r", status: .completed))).reason.contains("transcript is still in the library"))
        #expect(entry(.unfinishedWork(["one", "two"])).details == ["one", "two"])
        #expect(entry(.unreadableDeletedRecordings([unread("x")])).actions == [.removeUnreadable(unread("x"))])
        for item in [LibraryAttentionItem.filesKeptInDoubt(count: 3, byteCount: 5_000_000), .unfinishedWork(["x"]),
                     .listDamaged(problem: "p", backupName: "copy.json", recordingsKept: 1)] {
            #expect(entry(item).actions.isEmpty)
            // Says that nothing can be done, or that the app does it by itself.
            let isRetried = if case .unfinishedWork = item { true } else { false }
            #expect(entry(item).reason.contains(isRetried ? "Retries on next launch." : "in the app"))
        }
    }

    @Test func aDamagedListWithoutACopyIsTheOnlyError() {
        let blocked = entry(.listDamaged(problem: "p", backupName: nil, recordingsKept: 2))
        #expect(blocked.tone == .error)
        #expect(blocked.title == "The list of recordings is damaged")
        // Perhaps nobody has tried to make the copy yet.
        #expect(blocked.details.contains("The damaged file has no copy yet."))
        #expect(blocked.reason.contains("stay here to recover"))
        #expect(blocked.facts == "2 recordings were kept")
        let copied = entry(.listDamaged(problem: "p", backupName: "copy.json", recordingsKept: 1))
        #expect(copied.tone == .warning)
        #expect(copied.facts == "1 recording was kept")
        #expect(copied.details.contains("Copy: copy.json"))
    }

    /// Two short sentences at most. The rest is behind "Details".
    @Test func whatTheCardSaysIsShort() {
        let items: [LibraryAttentionItem] = [
            .libraryUnreadable(reason: "why"), .listDamaged(problem: "p", backupName: nil, recordingsKept: 2),
            .listDamaged(problem: "p", backupName: "copy.json", recordingsKept: 1), .audioMissing(sample("r")),
            .filesKeptInDoubt(count: 3, byteCount: 1), .earlierDamagedLists(count: 2, byteCount: 1), .unfinishedWork(["x"]),
        ]
        let captures = [KeptCapture.Condition.cutOff, .saveFailed, .unreadable, .noAudioFound, .newerVersion, .libraryUnavailable].map { kept("a", $0) }
        for entry in items.map({ entry($0) }) + captures.map({ entry($0) }) + [AttentionWording.entry(for: unread("x"))] {
            #expect(entry.reason.count <= 90, "\(entry.reason)")
            #expect(!entry.reason.localizedCaseInsensitiveContains("private storage"))
        }
    }

    @Test func oneAndSeveralAreWordedApart() {
        #expect(entry(.filesKeptInDoubt(count: 1, byteCount: 1_000)).facts.hasPrefix("1 file\u{00A0}·"))
        #expect(entry(.filesKeptInDoubt(count: 3, byteCount: 1_000)).facts.hasPrefix("3 files\u{00A0}·"))
        #expect(entry(.unfinishedWork(["x"])).facts == "1 unfinished task")
        #expect(AttentionWording.unreadableParts(1) == "1 part is missing or cut short.")
        #expect(AttentionWording.unreadableParts(2) == "2 parts are missing or cut short.")
        #expect(AttentionWording.imported(1) == "1 unlisted audio file was added to the library.")
        #expect(AttentionWording.imported(4) == "4 unlisted audio files were added to the library.")
    }

    @Test func whereTheFilesAreIsAFolderBelowTheStorage() throws {
        let place = try #require(entry(kept("a", .unreadable, recover: false, export: false)).details.first)
        #expect(place.contains("captures/a.capture") && place.contains("Private storage"))
        #expect(!place.contains("/Users") && !place.contains("/var"))
    }

    @Test func aPermanentDeleteIsNeverCalledAnythingSofter() {
        let known = AttentionWording.deleteMessage(for: kept(), device: "iPhone")
        #expect(known == "Its audio (12 minutes) will be deleted from this iPhone. Not moved to Recently Deleted. Cannot be recovered.")
        for capture in [kept(duration: nil), kept("a", .noAudioFound, duration: 0, recover: false)] {
            let text = AttentionWording.deleteMessage(for: capture, device: "iPhone")
            #expect(text.contains("Deletes everything in this recording from this iPhone") || text.contains("will be deleted from this iPhone"))
            #expect(text.hasSuffix("Not moved to Recently Deleted. Cannot be recovered."))
        }
        #expect(AttentionWording.deleteMessage(for: kept(duration: nil), device: "iPhone").contains("Audio length is unknown."))
        #expect(AttentionWording.removeMessage(for: unread("x"), device: "iPhone")
            == "Can’t read this entry to see which recording it holds. Deletes all contents (12.4 MB) from this iPhone. This cannot be undone.")
        #expect(AttentionWording.removeMessage(for: unread("x", bytes: nil), device: "iPhone").contains("Size unknown. This cannot be undone."))
    }

    @Test func eachExportErrorHasItsSentence() {
        let errors: [RawAudioExportError] = [.notFound, .inUse, .noReadableAudio, .storageFull(needed: 1_200_000_000), .tooLong, .failed("Disk.")]
        let texts = errors.map { AttentionWording.message(for: $0) }
        #expect(Set(texts).count == errors.count)
        #expect(texts[3].contains("1.2 GB"))
        #expect(texts[5].contains("Disk."))
    }
}

@MainActor @Suite struct NeedsAttentionModelTests {
    @Test func everythingIsCountedExceptWhatNeedsNothing() async {
        let bench = await AttentionBench([kept("a"), kept("b", .noAudioFound)], findings: [
            .filesKeptInDoubt(count: 9, byteCount: 1), .unreadableDeletedRecordings([unread("x"), unread("y")]),
        ])
        #expect(bench.model.count == 5, "each unreadable entry is its own")
        await bench.library.set(found: LibraryAttention(importedAtStart: [RecordingID("1"), RecordingID("2")]))
        await bench.recorder.leave([KeptCapture]())
        await bench.model.load()
        #expect(bench.model.count == 0)
        #expect(bench.model.importedCount == 2)
        #expect(!bench.model.isEmpty)
        #expect(!bench.model.notices.isEmpty)
        bench.model.dismissImported()
        bench.model.notices.forEach(bench.model.dismiss)
        await bench.model.load()
        #expect(bench.model.isEmpty, "dismissed stays dismissed")
    }

    @Test func recoveringSavesQueuesAndSaysSo() async {
        let bench = await AttentionBench([kept()], recordings: [sample("r", request: .init(engine: .parakeetV3))])
        await bench.recorder.answer(recover: .success(.init(recordingID: .init("r"), duration: 720, endReason: .recoveredAfterInterruption)))
        await bench.recorder.holdWork()
        let work = Task { await bench.model.recover(kept().id) }
        #expect(await eventually { await bench.recorder.isHolding })
        #expect(bench.model.captures.first?.state == .recovering)
        // The recorder does not list what it is working on.
        await bench.recorder.leave([KeptCapture]())
        await bench.model.load()
        #expect(bench.model.captures.first?.state == .recovering)
        #expect(bench.model.notices.isEmpty)
        await bench.recorder.release()
        await work.value
        #expect(bench.model.captures.isEmpty)
        #expect(bench.notice == "Recovered to the library (ended early).")
        #expect(bench.model.notices.map(\.recordingID) == [RecordingID("r")])
        #expect(await bench.bench.queue.enqueued == [RecordingID("r")])
    }

    @Test func deletingIsReportedWithWhatItWas() async throws {
        let bench = await AttentionBench([kept()])
        await bench.model.delete(kept())
        #expect(await bench.recorder.calls == ["discardRecoverable"])
        #expect(bench.model.captures.isEmpty)
        let notice = try #require(bench.model.notices.first)
        #expect(bench.notice == "Deleted permanently.")
        #expect(bench.subject(notice).contains("12 minutes") && bench.subject(notice).contains("2023"))
        #expect(!bench.bench.spoken.texts.joined().contains("12 minutes"), "the app may be locked")
    }

    @Test func deleteIsNotSentWhenItIsNotAllowed() async {
        let locked = kept("a", .libraryUnavailable, recover: false, deletion: .libraryUnavailable)
        let bench = await AttentionBench([locked])
        await bench.model.delete(locked)
        #expect(await bench.recorder.calls.isEmpty)
        #expect(bench.failure?.title == "Nothing was deleted")
        #expect(bench.model.captures.count == 1)
    }

    @Test func deleteLooksAgainFirst() async {
        let bench = await AttentionBench([kept()])
        // The library stopped answering while the question was open.
        await bench.recorder.leave([kept("a", .libraryUnavailable, recover: false, deletion: .libraryUnavailable)])
        await bench.model.delete(kept())
        #expect(bench.failure?.detail.contains("until the library is readable") == true)
        // It holds more than the question said.
        await bench.recorder.leave([kept(duration: 900)])
        await bench.model.delete(kept())
        #expect(bench.failure?.detail.contains("This recording changed") == true)
        #expect(await bench.recorder.calls.isEmpty)
        // Saved meanwhile.
        await bench.recorder.settle(kept().id, .saved(.init("r")))
        await bench.model.delete(kept())
        #expect(await bench.recorder.calls.isEmpty)
        #expect(bench.notice == "Not deleted. Already saved in the library.")
    }

    @Test func aSupersededDeleteDeletesNothingAndSaysWhy() async {
        let bench = await AttentionBench([kept()])
        await bench.recorder.fail(commands: .superseded)
        await bench.model.delete(kept())
        #expect(bench.failure?.title == "Nothing was deleted")
        #expect(bench.failure?.detail.contains("in use") == true, "it is still listed, so it is not called saved")
        // This time it is saved while the recorder is asked.
        await bench.recorder.holdWork()
        let work = Task { await bench.model.delete(kept()) }
        #expect(await eventually { await bench.recorder.isHolding })
        await bench.recorder.settle(kept().id, .saved(.init("r")))
        await bench.recorder.release()
        await work.value
        #expect(bench.notice == "Not deleted. Already saved in the library.")
        #expect(bench.model.notices.first?.recordingID == RecordingID("r"))
    }

    @Test func aFailedDeleteKeepsTheItem() async {
        let bench = await AttentionBench([kept()])
        await bench.recorder.fail(commands: .saveFailed("Not at \(bench.bench.services.directories.root.path)/captures/a.capture."))
        await bench.model.delete(kept())
        #expect(bench.model.captures.count == 1)
        #expect(bench.model.notices.isEmpty)
        #expect(bench.failure?.title == "Nothing was deleted")
        #expect(bench.failure?.detail == "The recording is still on this iPhone. Not at captures/a.capture.", "never an absolute path")
        // Told until something changes.
        await bench.model.load()
        #expect(bench.failure != nil)
        await bench.recorder.fail(commands: nil)
        await bench.model.delete(kept())
        #expect(bench.notice == "Deleted permanently.")
    }

    @Test(arguments: [
        (SettledCapture.Outcome.saved(RecordingID("r")), "Already saved in the library."),
        (.recordingDeleted, "Removed. Its recording was deleted earlier."),
        (.discarded, "Deleted permanently."), (.empty, "It held no audio and was removed."),
    ])
    func aCaptureThatLeavesSaysWhy(outcome: SettledCapture.Outcome, text: String) async {
        let bench = await AttentionBench([kept("a"), kept("b")])
        await bench.recorder.settle(CaptureSessionID(rawValue: "b"), outcome)
        await bench.model.load()
        #expect(bench.model.captures.map(\.id.rawValue) == ["a"])
        #expect(bench.notice == text)
        await bench.model.load()
        #expect(bench.model.notices.count == 1, "said once")
    }

    @Test func anUnexplainedDisappearanceIsNotSilent() async {
        let bench = await AttentionBench([kept("a"), kept("b")])
        await bench.recorder.settle(CaptureSessionID(rawValue: "a"), nil)
        await bench.model.load()
        #expect(bench.notice == "No longer needs attention (reason unknown).")
        // The library knows what the recorder did not say.
        await bench.library.set(.saved(RecordingID("r")), for: CaptureSessionID(rawValue: "b"))
        await bench.recorder.settle(CaptureSessionID(rawValue: "b"), nil)
        await bench.model.load()
        #expect(bench.notice?.hasPrefix("Already saved") == true)
        // It is back: then it has not left.
        await bench.recorder.leave([kept("a")])
        await bench.model.load()
        #expect(bench.model.notices.count == 1)
    }

    @Test func aLibraryThatCannotBeReadSettlesNothing() async {
        let missing = LibraryAttentionItem.audioMissing(sample("r"))
        let bench = await AttentionBench(findings: [missing], recordings: [sample("r")])
        await bench.library.set(found: LibraryAttention(items: [.libraryUnreadable(reason: "x")]))
        await bench.model.load()
        #expect(bench.model.notices.isEmpty)
        await bench.library.set(found: LibraryAttention())
        await bench.model.load()
        #expect(Set(bench.model.notices.map { AttentionWording.text(for: $0) }) == ["The library can be read again.", "The audio file is back."])
    }

    @Test func aDeletedRecordingWithoutAudioIsInRecentlyDeleted() async {
        let bench = await AttentionBench(findings: [.audioMissing(sample("r"))], recordings: [sample("r")])
        await RecordingActions(library: bench.library, transcription: TranscriptionDouble()).delete(sample("r"))
        await bench.library.set(found: LibraryAttention())
        await bench.model.load()
        #expect(bench.notice == "Moved to Recently Deleted.")
    }

    @Test func anOldAnswerDoesNotBringBackWhatWasDeleted() async {
        let bench = await AttentionBench([kept()])
        async let first: Void = bench.model.load()
        async let second: Void = bench.model.delete(kept())
        _ = await (first, second)
        #expect(bench.model.captures.isEmpty)
        #expect(bench.model.notices.count == 1)
    }

    @Test func itFollowsTheServices() async {
        let bench = await AttentionBench()
        bench.model.follow()
        #expect(await eventually {
            let (events, statuses) = await (bench.recorder.eventStreams, bench.recorder.statusStreams)
            return events == 1 && statuses == 1
        })
        await bench.library.set(found: LibraryAttention(items: [.filesKeptInDoubt(count: 1, byteCount: 1)]))
        #expect(await eventually {
            await bench.library.send(.reloaded)
            return bench.model.count == 1
        })
        // A recording that ends unsaved.
        await bench.recorder.set(RecorderStatus(phase: .recording))
        await bench.recorder.leave([kept("a", .saveFailed)])
        await bench.recorder.set(.idle)
        #expect(await eventually { bench.model.count == 2 })
        await bench.recorder.leave([kept("a", .saveFailed), kept("b")])
        bench.recorder.events.send(.endedEarlyUnsaved(CaptureSessionID(rawValue: "b"), .inputLost))
        #expect(await eventually { bench.model.count == 3 })
    }

    @Test func theListCanFailWhileTheSectionShows() async {
        let bench = await AttentionBench([kept()], findings: [.libraryUnreadable(reason: "x")])
        await bench.library.set(failure: .writeFailed("No access"))
        let list = HistoryModel(library: bench.library, transcription: TranscriptionDouble())
        await list.reload()
        await bench.model.load()
        #expect(list.phase == .failed("No access"))
        #expect(bench.model.count == 2 && !bench.model.isEmpty)
        await bench.model.checkAgain()
        #expect(bench.model.checkedAt != nil && !bench.model.isChecking)
    }

    @Test func oldCopiesAreShownAndNotCounted() async {
        let bench = await AttentionBench(findings: [.earlierDamagedLists(count: 2, byteCount: 41_000)])
        #expect(bench.model.count == 0)
        #expect(!bench.model.isEmpty)
        let entry = AttentionWording.entry(for: bench.model.findings[0], in: bench.model.library)
        #expect(entry.tone == .neutral && entry.actions.isEmpty)
        #expect(entry.facts == "2 files\u{00A0}· 41 kB")
        #expect(entry.details == ["Private storage, not in Files: recordings"])
    }

    /// Nothing was found at first, and the recorder finds audio when it is about to delete.
    @Test func audioFoundWhileDeletingIsOfferedAndNotDeleted() async {
        let empty = kept("a", .noAudioFound, duration: nil, recover: false, export: false)
        let bench = await AttentionBench([empty])
        await bench.recorder.fail(commands: .saveFailed("Audio was found."))
        await bench.recorder.holdWork()
        let work = Task { await bench.model.delete(empty) }
        #expect(await eventually { await bench.recorder.isHolding })
        await bench.recorder.leave([kept()])
        await bench.recorder.release()
        await work.value
        #expect(bench.model.captures.map(\.capture) == [kept()])
        #expect(bench.failure == .init(title: "Nothing was deleted", detail: "Audio found. This recording can now be recovered. Decide again."))
    }

    @Test func nothingElseCanBeStartedDuringAnExport() async {
        let bench = await AttentionBench([kept()])
        await bench.recorder.holdWork()
        let folder = FileManager.default.temporaryDirectory
        let work = Task { try? await bench.model.exportRawAudio(of: kept().id, to: folder) }
        #expect(await eventually { await bench.recorder.isHolding })
        await bench.model.recover(kept().id)
        await bench.model.delete(kept())
        #expect(await bench.recorder.calls == ["export"])
        #expect(bench.model.captures.first?.state == .exporting)
        await bench.recorder.release()
        _ = await work.value
        #expect(bench.model.captures == [KeptCaptureItem(capture: kept())])
    }

    // MARK: - Remove anyway

    @Test func removeAnywayRemovesExactlyThatEntry() async {
        let bench = await AttentionBench()
        await bench.library.set(unreadableEntries: [unread("x"), unread("y")])
        await bench.model.load()
        #expect(bench.model.count == 2)
        #expect(await bench.library.calls.isEmpty)
        await bench.model.removeUnreadable(unread("y"))
        #expect(await bench.library.calls == ["remove anyway y"])
        #expect(bench.model.findings.map(\.unreadable) == [unread("x")])
        #expect(bench.notice == "Removed permanently.")
    }

    @Test func aRefusedRemovalSaysWhatIsTheCase() async {
        let bench = await AttentionBench()
        await bench.library.set(unreadableEntries: [unread("entry-a"), unread("y"), unread("z")])
        await bench.model.load()
        // One can be read by now, the other is gone.
        await bench.library.set(entries: [deletedSample("a")])
        await bench.library.set(unreadableEntries: [unread("z")])
        await bench.model.removeUnreadable(unread("entry-a"))
        #expect(bench.model.notices.contains { AttentionWording.text(for: $0) == "Not removed. Readable again in Recently Deleted." })
        await bench.model.removeUnreadable(unread("y"))
        #expect(bench.notice == "Not removed. Already gone from Recently Deleted.")
        #expect(bench.model.count == 1)
        #expect(await bench.library.entries.count == 1)

        await bench.library.set(removalFailure: .writeFailed("Disk."))
        await bench.model.removeUnreadable(unread("z"))
        #expect(bench.model.work(on: DeletedRecordingID("z")) == .failed(.init(title: "Nothing was removed", detail: "The entry is still in Recently Deleted. Disk.")))
        #expect(bench.model.count == 1)
    }

    @Test func recentlyDeletedListsTheSameEntries() async {
        let bench = await AttentionBench()
        await bench.library.set(unreadableEntries: [unread("x")])
        await bench.library.set(entries: [deletedSample("a")])
        let screen = RecentlyDeletedModel(library: bench.library, transcription: TranscriptionDouble())
        await screen.load()
        await bench.model.load()
        #expect(screen.unreadable == bench.model.findings.compactMap(\.unreadable))
        #expect(screen.unreadable.count == 1 && screen.entries.count == 1, "a readable entry is not offered")
        await bench.model.removeUnreadable(unread("x"))
        await screen.load()
        #expect(screen.unreadable.isEmpty)
        #expect(screen.entries.count == 1)
    }
}

@MainActor @Suite struct RawAudioTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "RawAudioTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func files() -> [String] { (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] }

    @Test func theCopyIsSharedAndTheCaptureStays() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let bench = await AttentionBench([kept()])
        let export = RawAudioExport(file: root, duration: 720, byteCount: 5)
        await bench.recorder.answer(export: .success(export))
        await bench.recorder.holdWork()
        let raw = RawAudioModel(attention: bench.model, capture: kept(), temporaryRoot: root)
        let work = Task { await raw.prepare() }
        #expect(await eventually { await bench.recorder.isHolding })
        #expect(raw.phase == .preparing)
        #expect(bench.model.captures.first?.state == .exporting)
        await bench.recorder.release()
        await work.value
        guard case .ready(let made) = raw.phase else { Issue.record("no file: \(raw.phase)"); return }
        #expect(FileManager.default.fileExists(atPath: made.file.path))
        #expect(made.file.path.hasPrefix(root.path))
        #expect(raw.isSharing)
        #expect(bench.model.captures == [KeptCaptureItem(capture: kept())])
        #expect(bench.model.notices.isEmpty)
        raw.close()
        #expect(files().isEmpty)
    }

    @Test func missingPartsAreReadBeforeSharing() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let bench = await AttentionBench([kept()])
        await bench.recorder.answer(export: .success(RawAudioExport(file: root, duration: 720, byteCount: 5, unreadablePieces: 2)))
        let raw = RawAudioModel(attention: bench.model, capture: kept(), temporaryRoot: root)
        await raw.prepare()
        #expect(!raw.isSharing)
        if case .ready(let made) = raw.phase { #expect(made.unreadablePieces == 2) } else { Issue.record("no file") }
        raw.close()
    }

    @Test func aFileShorterThanTheRowSaysSoBeforeSharing() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let bench = await AttentionBench([kept()])
        let short = RawAudioExport(file: root, duration: 700, byteCount: 5)
        await bench.recorder.answer(export: .success(short))
        let raw = RawAudioModel(attention: bench.model, capture: kept(), temporaryRoot: root)
        await raw.prepare()
        #expect(!raw.isSharing)
        #expect(AttentionWording.shorter(short, than: kept()) == "File is shorter than the 12 minutes shown.")
        #expect(AttentionWording.shorter(RawAudioExport(file: root, duration: 719.6, byteCount: 5), than: kept()) == nil)
        #expect(AttentionWording.shorter(short, than: kept(duration: nil)) == nil)
        raw.close()
    }

    @Test func aFailedCopyLeavesNothingBehind() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let bench = await AttentionBench([kept()])
        await bench.recorder.answer(export: .failure(.storageFull(needed: 1_200_000_000)))
        let raw = RawAudioModel(attention: bench.model, capture: kept(), temporaryRoot: root)
        await raw.prepare()
        #expect(raw.phase == .failed("Not enough storage. Needs 1.2 GB."))
        #expect(files().isEmpty)
        #expect(bench.model.captures == [KeptCaptureItem(capture: kept())])
    }

    @Test func closingWhileItIsWrittenRemovesTheCopy() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let bench = await AttentionBench([kept()])
        await bench.recorder.answer(export: .success(RawAudioExport(file: root, duration: 720, byteCount: 5)))
        await bench.recorder.holdWork()
        let raw = RawAudioModel(attention: bench.model, capture: kept(), temporaryRoot: root)
        let work = Task { await raw.prepare() }
        #expect(await eventually { await bench.recorder.isHolding })
        raw.close()
        await bench.recorder.release()
        await work.value
        #expect(!raw.isSharing)
        #expect(files().isEmpty)
        #expect(bench.model.captures.first?.state == .idle)
    }
}
