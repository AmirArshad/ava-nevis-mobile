import AVCore
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import AvaNevis

@Suite struct ImportDisplayTests {
    private func display(
        _ stage: ImportState.Stage, _ plan: AfterStopPlan? = .transcribe, audioOnly: Bool = false,
        change: (inout ImportState) -> Void = { _ in }
    ) -> ImportDisplay {
        var state = ImportState(stage: stage, candidate: ScriptedImporter.sample())
        change(&state)
        return ImportDisplay(state, plan: plan, audioOnly: audioOnly, device: "iPhone")
    }

    @Test func theButtonPromisesOnlyWhatWillHappen() {
        func title(_ plan: AfterStopPlan?, audioOnly: Bool = false) -> String? {
            display(.confirming, plan, audioOnly: audioOnly).start?.title
        }
        #expect(title(.transcribe) == "Import and transcribe")
        #expect(title(.needsDownload) == "Import")
        #expect(title(.noLanguage) == "Import")
        #expect(title(.unsupportedLanguage("zu")) == "Import")
        #expect(title(.unsupportedDevice(reason: "Too old.")) == "Import")
        #expect(title(.transcribe, audioOnly: true) == "Import audio only")
        #expect(title(.noLanguage, audioOnly: true) == "Import audio only")
    }

    @Test func whatStandsBelowTheLanguageSaysWhatBecomesOfTheFile() {
        // What can be set up has its own button, and needs no sentence beside it.
        #expect(display(.confirming, .needsDownload).languageNote == nil)
        #expect(display(.confirming, .noLanguage).languageNote == nil)
        #expect(display(.confirming, .needsDownload).start?.isEnabled == true)
        #expect(display(.confirming, .unsupportedDevice(reason: "Too old.")).languageNote?.text == "Too old. There will be no transcript.")
        #expect(display(.confirming, .unsupportedLanguage("zu")).languageNote?.text
            == "This iPhone can’t transcribe \(LanguageNames.name("zu")).")
        #expect(display(.confirming).languageNote == nil)
        #expect(display(.confirming, .unsupportedLanguage("zu"), audioOnly: true).languageNote == nil)
    }

    @Test func aRecordingComesBeforeTheAdviceAboutSetup() {
        #expect(display(.idle, .noLanguage).idleNote == nil)
        #expect(display(.idle, .noLanguage).canChoose)
        #expect(display(.idle).idleNote == nil)
        let recording = display(.idle, .noLanguage) { $0.recorderIsBusy = true }
        #expect(recording.idleNote?.text == "Finish recording before importing")
        #expect(recording.showsSources && !recording.canChoose)
    }

    @Test func noRoomSaysHowMuchIsMissing() {
        let display = display(.confirming) { $0.candidate = ScriptedImporter.sample(needed: 2_000_000_000, free: 1_000_000_000) }
        #expect(display.start?.isEnabled == false)
        #expect(display.spaceNote?.text.contains(ImportWording.size(2_000_000_000)) == true)
        #expect(display.spaceNote?.text.contains(ImportWording.size(1_000_000_000)) == true)
        // What the system does not say never stops an import.
        #expect(self.display(.confirming) { $0.candidate = ScriptedImporter.sample(needed: nil, free: nil) }.start?.isEnabled == true)
    }

    @Test func everyPhaseHasItsLineAndCancel() {
        func check(_ stage: ImportState.Stage, _ text: String?, _ indicator: ImportDisplay.Status.Indicator?, _ cancel: ImportDisplay.Cancel?) {
            let shown = display(stage) { $0.fraction = 0.4 }
            #expect(shown.status?.text == text)
            #expect(shown.status?.indicator == indicator)
            #expect(shown.cancel == cancel)
        }
        check(.idle, nil, nil, nil)
        check(.fetching(.iCloud, fraction: nil), "Getting the file from iCloud", .spinner, .shown)
        check(.fetching(.photos, fraction: 0.2), "Getting the video from Photos", .bar(0.2), .shown)
        check(.fetching(.elsewhere, fraction: nil), "Getting the file", .spinner, .shown)
        check(.checking, "Checking the file", .spinner, .shown)
        check(.confirming, nil, nil, .shown)
        check(.importing(.converting(seconds: 4, total: 10)), "Importing", .bar(0.4), .shown)
        check(.importing(.waitingForRecording), "Waiting for the recording to finish", .waiting(0.4), .shown)
        check(.importing(.saving), "Saving", .spinner, .roomOnly)
        #expect(display(.importing(.converting(seconds: 1, total: nil))).status?.indicator == .spinner)
        #expect(display(.importing(.waitingForRecording)) { $0.isCancelling = true }.cancel == .disabled)
    }

    @Test func aFractionNeverLeavesItsBounds() {
        #expect(ImportDisplay.fraction(5, of: 10) == 0.5)
        #expect(ImportDisplay.fraction(15, of: 10) == 1)
        #expect(ImportDisplay.fraction(5, of: nil) == nil)
        #expect(ImportDisplay.fraction(5, of: 0) == nil)
        #expect(ImportDisplay.fraction(.nan, of: 10) == nil)
    }

    // MARK: Words

    @Test func everyErrorHasItsOwnSentence() {
        let errors: [ImportError] = [
            .noSound, .protected, .unsupported, .damaged, .refersElsewhere, .sampleRate, .tooLong, .notEnoughSpace(needed: 5_000_000),
            .notEnoughSpace(needed: nil), .stalled, .changed, .notReadable, .busy, .cancelled, .saveFailed(reason: "Why."),
        ]
        let sentences = errors.map { ImportWording.sentence(for: $0, device: "iPhone") }
        #expect(Set(sentences).count == errors.count)
        for sentence in sentences { #expect(sentence.hasSuffix("."), "\(sentence)") }
        #expect(sentences[6] == "This file is longer than the 7-day limit.")
        #expect(sentences[7].contains(ImportWording.size(5_000_000)))
        #expect(sentences.last == "The audio could not be saved. Why.")
    }

    @Test func theRealReasonOfAFailedFetchIsFound() {
        func failure(_ domain: String, _ code: Int, inside: Bool = false) -> ImportFailure {
            let error = NSError(domain: domain, code: code)
            return ImportFailure(fetching: inside ? NSError(domain: "Some", code: 1, userInfo: [NSUnderlyingErrorKey: error]) : error, from: .photos)
        }
        #expect(failure(NSPOSIXErrorDomain, Int(ENOSPC), inside: true) == .refused(.notEnoughSpace(needed: nil)))
        #expect(failure(NSCocoaErrorDomain, NSFileWriteOutOfSpaceError) == .refused(.notEnoughSpace(needed: nil)))
        #expect(failure(NSCocoaErrorDomain, NSFileReadNoSuchFileError) == .refused(.changed))
        #expect(failure(NSCocoaErrorDomain, NSUserCancelledError) == .refused(.cancelled))
        #expect(failure(NSURLErrorDomain, NSURLErrorTimedOut, inside: true) == .notFetched(.photos, reason: "The connection failed."))
        #expect(ImportFailure(fetching: CancellationError(), from: .iCloud) == .refused(.cancelled))
        #expect(ImportFailure(fetching: ImportError.busy, from: .iCloud) == .refused(.busy))
        // Never a code or the name of a type.
        guard case .notFetched(_, let reason) = failure("PrivateDomain", 77) else { Issue.record("no reason"); return }
        #expect(!reason.contains("77") && !reason.contains("Private"))
    }

    @Test func onlySeveralTracksAreMentioned() {
        #expect(ImportWording.tracks(ScriptedImporter.sample()) == nil)
        #expect(ImportWording.tracks(ScriptedImporter.sample(tracks: 3)) == "This video has 3 audio tracks. The first one is imported.")
        #expect(ImportWording.tracks(ScriptedImporter.sample(kind: .audio, tracks: 2)) == "This file has 2 audio tracks. The first one is imported.")
    }

    // MARK: Results

    @Test func aSavedImportIsTheRowOfRecord() {
        func content(_ outcome: TranscriptionOutcome?, isSilent: Bool = false, canOpenHistory: Bool = true) -> RecordNoticeContent {
            var recording = ScriptedImporter.sampleRecording
            recording.isSilent = isSilent
            let text = outcome.flatMap { TextState(outcome: $0, wait: nil, download: nil, before: nil) }
            return RecordNoticeContent(
                .saved(.init(recording: recording, transcription: outcome)), text: text, device: "iPhone", canOpenHistory: canOpenHistory
            )
        }
        let plain = content(.queued(engine: "P", state: .waiting(.queued)))
        #expect(plain.place == .row)
        #expect(plain.tone == .neutral)
        #expect(plain.symbol == nil)
        #expect(plain.title == "Import saved")
        #expect(plain.line == "Waiting for other work")
        #expect(plain.spoken == "Import saved. Waiting for other work.")
        #expect(plain.detail == nil)
        #expect(plain.actions == [.openInHistory, .dismiss])

        let unknown = content(nil, canOpenHistory: false)
        #expect(unknown.line == nil)
        #expect(unknown.symbol == nil)
        #expect(unknown.spoken == "Import saved.")
        #expect(unknown.actions == [.dismiss])

        let silent = content(.audioOnly, isSilent: true)
        #expect(silent.place == .row)
        #expect(silent.tone == .warning)
        #expect(silent.symbol == "exclamationmark.triangle")
        #expect(silent.line == "This file has no audible sound.")
        #expect(silent.detail == "This file has no audible sound.")
        #expect(silent.spoken == "Import saved. This file has no audible sound. Audio only.")
        #expect(silent.actions == [.openInHistory, .dismiss])
    }

    @Test func whatWasNotImportedIsACardWithoutRecovery() {
        let refused = RecordNoticeContent(.refused("Why."), device: "iPhone", canOpenHistory: true)
        #expect(refused.place == .card)
        #expect(refused.tone == .error)
        #expect(refused.title == "Not imported")
        #expect(refused.line == "Why.")
        #expect(refused.detail == "Why.")
        #expect(refused.spoken == "Not imported Why.")
        #expect(refused.actions == [.dismiss])
        let one = RecordNoticeContent(.unfinished(["X"]), device: "iPhone", canOpenHistory: true)
        #expect(one.title == "The import of “X” did not finish.")
        #expect(one.symbol == "exclamationmark.triangle")
        #expect(one.line == "Choose the file again to import it.")
        #expect(RecordNoticeContent(.unfinished(["X", "Y"]), device: "iPhone", canOpenHistory: true).title
            == "The imports of “X” and “Y” did not finish.")
    }

    // MARK: The system

    @Test func everyKindOfFileCanBePicked() throws {
        for ending in ["mp3", "m4a", "wav", "aiff", "caf", "mov", "mp4"] + ImportTypes.endings {
            let type = try #require(UTType(filenameExtension: ending))
            #expect(ImportTypes.all.contains { type.conforms(to: $0) }, "\(ending)")
        }
    }

    @Test func aVideoWithoutANameOfItsOwnIsRefused() throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["/", root.path + "/..", root.path + "/."] {
            #expect(throws: ImportError.notReadable) { try HandedOverVideo.take(URL(fileURLWithPath: path), isOriginal: true, into: inbox) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
        #expect(["", ".", "..", "/", "../a.mov"].allSatisfy { !HandedOverVideo.isOwnName($0) })
        #expect(["a.mov", ".mov", "..a", "ä 1.MP4"].allSatisfy(HandedOverVideo.isOwnName))
    }

    @Test func aHandedOverVideoIsMovedAndAnOriginalIsNot() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "HandOver-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let video = root.appending(path: "Bildschirmaufnahme ä 1.MP4")
        try Data("video".utf8).write(to: video)

        let clone = try HandedOverVideo.take(video, isOriginal: true, into: inbox)
        #expect(FileManager.default.fileExists(atPath: video.path))
        let moved = try HandedOverVideo.take(video, isOriginal: false, into: inbox)
        #expect(!FileManager.default.fileExists(atPath: video.path))
        for file in [clone, moved] {
            #expect(file.lastPathComponent == video.lastPathComponent)
            #expect(file.path.hasPrefix(inbox.path))
            #expect(try Data(contentsOf: file) == Data("video".utf8))
        }
        #expect(throws: ImportError.notReadable) { try HandedOverVideo.take(video, isOriginal: false, into: inbox) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count == 2, "a folder of the one that failed stayed")
    }

    /// The likely reason why videos from Photos failed on an iPhone but not in the simulator.
    @Test func aHandedOverVideoNeedsOnlyItsContentToBeReadable() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "HandOver-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let content = Data((0 ..< 2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let video = root.appending(path: "Closed.MP4"), link = root.appending(path: "Link.MP4")
        try content.write(to: video)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: video)
        #expect(setxattr(video.path, "test", "1", 1, 0, 0) == 0)
        let rules = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:readextattr\n"))
        defer { acl_free(UnsafeMutableRawPointer(rules)) }
        #expect(acl_set_file(video.path, ACL_TYPE_EXTENDED, rules) == 0)
        #expect(copyfile(video.path, root.appending(path: "Clone").path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0)

        for file in [video, link] {
            let copy = try HandedOverVideo.take(file, isOriginal: true, into: root)
            #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType == .typeRegular)
            #expect(try Data(contentsOf: copy) == content)
        }
        #expect(FileManager.default.fileExists(atPath: video.path))

        // Given up in the middle: nothing is left behind.
        let inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        var asked = 0
        #expect(throws: ImportError.cancelled) {
            try HandedOverVideo.take(video, isOriginal: true, into: inbox) { asked += 1; return asked < 3 }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    /// Rename and clone are both refused, so the content of the copy that Photos made is read.
    @Test func aCopyThatCanBeNeitherMovedNorClonedIsRead() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "HandOver-\(UUID().uuidString)", directoryHint: .isDirectory)
        let shut = root.appending(path: "Shut", directoryHint: .isDirectory), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        let video = shut.appending(path: "Closed.MP4")
        defer {
            chmod(shut.path, 0o700)
            acl_set_file(video.path, ACL_TYPE_EXTENDED, acl_init(0))
            try? FileManager.default.removeItem(at: root)
        }
        for folder in [shut, inbox] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let content = Data((0 ..< 2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try content.write(to: video)
        #expect(setxattr(video.path, "test", "1", 1, 0, 0) == 0)
        let rules = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:readextattr\n"))
        defer { acl_free(UnsafeMutableRawPointer(rules)) }
        #expect(acl_set_file(video.path, ACL_TYPE_EXTENDED, rules) == 0)
        // Nothing can be moved out of it.
        #expect(chmod(shut.path, 0o500) == 0)
        #expect(rename(video.path, inbox.appending(path: "Moved").path) != 0)
        #expect(copyfile(video.path, inbox.appending(path: "Clone").path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0)
        unlink(inbox.appending(path: "Clone").path)

        let copy = try HandedOverVideo.take(video, isOriginal: false, into: inbox)
        #expect(try Data(contentsOf: copy) == content)
        #expect(try Data(contentsOf: video) == content, "the original is still there")
    }

    /// Only a file can be read to its end: a device or a pipe could go on for good.
    @Test(arguments: ["device", "pipe"])
    func whatIsNoFileIsNotRead(_ kind: String) throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appending(path: "Not a file.mov")
        var writer: Int32 = -1
        defer { if writer >= 0 { close(writer) } }
        if kind == "device" {
            try FileManager.default.createSymbolicLink(atPath: video.path, withDestinationPath: "/dev/null")
        } else {
            #expect(mkfifo(video.path, 0o600) == 0)
            writer = open(video.path, O_RDWR | O_NONBLOCK)
            try #require(writer >= 0)
        }
        #expect(throws: ImportError.notReadable) {
            try HandedOverVideo.take(video, isOriginal: true, into: inbox) {
                // A pipe that is read after all ends here, and the test does not hang.
                if writer >= 0 { close(writer); writer = -1 }
                return true
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPipeNobodyWritesToIsNotWaitedFor() throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appending(path: "Pipe.mov")
        #expect(mkfifo(video.path, 0o600) == 0)
        #expect(throws: ImportError.notReadable) { try HandedOverVideo.take(video, isOriginal: true, into: inbox) }
    }

    private func handOverFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "HandOver-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "Inbox"), withIntermediateDirectories: true)
        return root
    }

    private func video(_ name: String, in root: URL) throws -> URL {
        let video = root.appending(path: name)
        try Data(name.utf8).write(to: video)
        return video
    }

    @Test func aVideoForATransferThatWasGivenUpGoesAtOnce() async throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = try HandedOverVideo.take(video("Late.MP4", in: root), isOriginal: true, into: inbox)

        let asked = ImportSystem.Value<CancellableAnswer<HandedOverVideo>?>(nil)
        let waiting = Task { try await CancellableAnswer<HandedOverVideo>.wait { asked.value = $0 } }
        #expect(await eventually { asked.value != nil })
        waiting.cancel()
        _ = await waiting.result
        HandedOverVideo.hand(.success(HandedOverVideo(file: .success(copy))), to: try #require(asked.value))
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    @Test func aVideoThatIsAwaitedStaysInTheInbox() async throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = try HandedOverVideo.take(video("Film.MP4", in: root), isOriginal: true, into: inbox)
        let answer = try await CancellableAnswer<HandedOverVideo>.wait {
            HandedOverVideo.hand(.success(HandedOverVideo(file: .success(copy))), to: $0)
        }
        #expect(try answer.file.get() == copy)
        #expect(FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func theAwaitedVideoIsAloneInItsInbox() throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        // The same name twice, as two recordings of a screen can have it.
        let earlier = try HandedOverVideo.take(video("Film.MP4", in: root), isOriginal: true, into: inbox)
        let file = try HandedOverVideo.take(video("Film.MP4", in: root), isOriginal: true, into: inbox)
        let outside = try video("Outside.MP4", in: root)

        #expect(try HandedOverVideo(file: .success(file)).claim(in: inbox) == file)
        #expect(try Data(contentsOf: file) == Data("Film.MP4".utf8))
        #expect(!FileManager.default.fileExists(atPath: earlier.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count == 1)
        #expect(FileManager.default.fileExists(atPath: outside.path))

        // A file that lies somewhere else removes nothing.
        #expect(try HandedOverVideo(file: .success(outside)).claim(in: inbox) == outside)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test func aVideoThatIsNotWantedOnceItIsInPlaceDoesNotStay() throws {
        let root = try handOverFolder(), inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        for isOriginal in [true, false] {
            let file = try video("Film.MP4", in: root)
            #expect(throws: ImportError.cancelled) {
                try HandedOverVideo.take(file, isOriginal: isOriginal, into: inbox) { false }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
        }
    }

    @Test func aLockedVideoCanBeRemovedFromTheInbox() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "HandOver-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let video = root.appending(path: "Locked.MP4")
        try Data("video".utf8).write(to: video)
        defer {
            chflags(video.path, 0)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(chflags(video.path, UInt32(UF_IMMUTABLE)) == 0)
        for isOriginal in [true, false] {
            let copy = try HandedOverVideo.take(video, isOriginal: isOriginal, into: root)
            #expect(try Data(contentsOf: copy) == Data("video".utf8))
            try FileManager.default.removeItem(at: copy.deletingLastPathComponent())
        }
    }

    @Test func aCancelledQuestionIsAnsweredAtOnce() async {
        let stopped = ImportSystem.Value(false)
        let asked = ImportSystem.Value(false)
        let task = Task {
            try await CancellableAnswer<Int>.wait { answer in
                answer.onCancel { stopped.value = true }
                asked.value = true
            }
        }
        #expect(await eventually { asked.value })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(stopped.value)
        // And one that was cancelled before it was asked.
        let late = Task {
            try? await Task.sleep(for: .seconds(600))
            return try await CancellableAnswer<Int>.wait { _ in Issue.record("asked after the cancel") }
        }
        late.cancel()
        await #expect(throws: CancellationError.self) { try await late.value }
    }

    @Test func aFileOnTheDeviceIsReadAtOnce() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "Read-\(UUID().uuidString).m4a")
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await ImportEnvironment.live.source(file) == nil)
        try await ImportEnvironment.live.fetch(file)
    }

    // MARK: History

    @Test func anImportedRecordingSaysSoAndHasNoOriginal() {
        #expect(ImportWording.importedFrom(.audio) != ImportWording.importedFrom(.video))
        #expect(ShareFormat.originalAudio.name(isImported: false) == "Original")
        #expect(ShareFormat.originalAudio.name(isImported: true) == "As saved")
        #expect(ShareFormat.convertedAudio(.m4a).name(isImported: true) == "M4A")
        let recording = Recording(id: RecordingID("a"), title: "T", date: .now, duration: 1, importedFrom: .video)
        #expect(recording.endReason?.earlyEndText == nil)
        #expect(ReadingTimeline(segments: [], gaps: recording.gaps, markers: recording.markers).entries.isEmpty)
    }
}
