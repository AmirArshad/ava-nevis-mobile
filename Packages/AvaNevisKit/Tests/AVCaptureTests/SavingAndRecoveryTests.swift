import AVCore
import Foundation
import Testing
@testable import AVCapture

@Suite(.timeLimit(.minutes(5))) struct SavingAndRecoveryTests {
    // MARK: Crashes

    @Test func crashWhileRecordingIsRecovered() async throws {
        let bench = Bench()
        let request = TranscriptionRequest(engine: .appleSpeech)
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder(configure: { $0.pieceDuration = 1 })
            id = try await recorder.start(RecordingOptions(audioOnly: true, transcription: request))
            await bench.record(recorder, seconds: 3)
            await recorder.addMarker()
        }
        let committed = try bench.manifest(id).duration
        #expect(committed > 1.9)

        let next = bench.recorder()
        let found = await next.recoverableCaptures()
        #expect(found.map(\.id) == [id])
        #expect(found.first?.audioOnly == true)
        #expect(found.first?.startedAt == ManualClock.start)
        #expect(near(found.first?.recoverableDuration, committed))
        #expect(await next.status() == .idle)

        let recovered = try await next.recover(id)
        #expect(recovered.endReason == .recoveredAfterInterruption)
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: committed))
        #expect(entry.capture.audioOnly)
        #expect(entry.capture.transcription == request)
        #expect(entry.capture.markers.allSatisfy { $0 <= committed })
        #expect(!bench.exists(id))
        #expect(await next.recoverableCaptures().isEmpty)
        // Asked again, for example from another window, the answer is the same recording.
        #expect(try await next.recover(id).recordingID == bench.library.saved.first?.id)
        #expect(bench.library.calls == 1)
    }

    /// Chosen before the start, or changed during the recording: a crash right after keeps it.
    @Test(arguments: [nil, "interview"], [true, false])
    func aTagSurvivesACrash(changedTo later: String?, isChanged: Bool) async throws {
        let bench = Bench()
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder()
            id = try await recorder.start(RecordingOptions(tag: "lecture"))
            await bench.record(recorder, seconds: 2)
            if isChanged { #expect(await recorder.setTag(later, for: id) == .changed) }
            #expect(await recorder.status().tag == (isChanged ? later : "lecture"))
        }
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.capture.tag == (isChanged ? later : "lecture"))
    }

    /// The language is kept the same way as the tag.
    @Test(arguments: [true, false]) func aLanguageChangedWhileRecordingSurvivesACrash(isPaused: Bool) async throws {
        let bench = Bench()
        let persian = TranscriptionRequest(engine: .tinyASR, language: "fa")
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder()
            id = try await recorder.start(RecordingOptions(transcription: TranscriptionRequest(engine: .parakeetV3)))
            await bench.record(recorder, seconds: 2)
            if isPaused { try await recorder.pause() }
            #expect(await recorder.setTranscription(persian, for: CaptureSessionID()) == .notOpen)
            #expect(await recorder.setTranscription(persian, for: id) == .changed)
            #expect(await recorder.status().transcription == persian)
        }
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.capture.transcription == persian)
    }

    /// The text of the manifest is damaged, the tag in it can still be read.
    @Test func aTagIsReadFromADamagedManifest() async throws {
        let bench = Bench()
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder()
            id = try await recorder.start(RecordingOptions(tag: "music"))
            await bench.record(recorder, seconds: 2)
        }
        let url = bench.folder(id).appendingPathComponent("manifest.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["pieces"] = "?"
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.capture.tag == "music")
    }

    /// So can the language, and one that is damaged itself takes nothing else with it.
    @Test(arguments: [false, true]) func aLanguageIsReadFromADamagedManifest(isDamagedToo: Bool) async throws {
        let bench = Bench()
        let persian = TranscriptionRequest(engine: .tinyASR, language: "fa")
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder()
            id = try await recorder.start(RecordingOptions(transcription: TranscriptionRequest(engine: .parakeetV3), tag: "music"))
            await bench.record(recorder, seconds: 2)
            #expect(await recorder.setTranscription(persian, for: id) == .changed)
        }
        let url = bench.folder(id).appendingPathComponent("manifest.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["pieces"] = "?"
        if isDamagedToo { object["transcription"] = ["language": 7] }
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.capture.transcription == (isDamagedToo ? nil : persian))
        #expect(bench.library.saved.first?.capture.tag == "music")
    }

    @Test func aTagIsSavedAndThenNoLongerTaken() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        #expect(await recorder.setTag("call", for: CaptureSessionID()) == .notOpen)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        #expect(await recorder.setTag("music", for: CaptureSessionID()) == .notOpen, "another recording's")
        #expect(await recorder.setTag("call", for: id) == .changed)
        _ = try await recorder.stop()
        #expect(bench.library.saved.first?.capture.tag == "call")
        #expect(await recorder.setTag("music", for: id) == .notOpen)
    }

    /// A full or failing disk at the tag alone: the recording goes on and keeps its tag,
    /// also when it is recovered after a crash.
    @Test(arguments: [ENOSPC, EIO], [true, false])
    func aTagThatCannotBeWrittenChangesNothing(error: Int32, isPaused: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions(tag: "lecture"))
        await bench.record(recorder, seconds: 1.5)
        if isPaused { try await recorder.pause() }
        bench.disk.failManifests([error])
        guard case .notWritten = await recorder.setTag("call", for: id) else { Issue.record("not told"); return }
        let status = await recorder.status()
        #expect(status.phase == (isPaused ? .paused : .recording))
        #expect(status.tag == "lecture")
        #expect(status.warnings.isEmpty)
        #expect(try bench.manifest(id).tag == "lecture")

        // The next audio does not repeat that write, so a disk that is still full ends nothing for it.
        if !isPaused {
            bench.disk.failManifests([error])
            await bench.record(recorder, seconds: 2)
            #expect(await recorder.status().phase == .recording)
            #expect(await recorder.status().warnings.isEmpty)
            bench.disk.failManifests([])
        }
        #expect(await recorder.setTag("call", for: id) == .changed)
        _ = try await recorder.stop()
        #expect(bench.library.saved.first?.capture.tag == "call")
    }

    /// The manifest cannot be read back either.
    @Test func aTagThatCannotBeWrittenOrReadBackDoesNotEndTheRecording() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions(tag: "lecture"))
        await bench.record(recorder, seconds: 1.5)
        let manifest = bench.folder(id).appendingPathComponent("manifest.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: manifest)
        bench.disk.failManifests([ENOSPC])
        guard case .notWritten = await recorder.setTag("call", for: id) else { Issue.record("not told"); return }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest)
        bench.disk.failManifests([ENOSPC])
        await bench.record(recorder, seconds: 2)
        #expect(await recorder.status().phase == .recording)
        #expect(await recorder.status().warnings.isEmpty)
    }

    @Test func discardingAKeptCaptureIsTold() async throws {
        let bench = Bench()
        var id: CaptureSessionID!
        do {
            let recorder = bench.recorder()
            id = try await recorder.start(RecordingOptions())
            await bench.record(recorder, seconds: 2)
        }
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        try await recorder.discardRecoverable(id)
        #expect(await events.next() == .discarded(id))
    }

    @Test(arguments: [CaptureStep.microphoneClosed, .lastAudioCommitted, .encoded, .markedEncoded])
    func crashWhileSavingLosesNothing(at step: CaptureStep) async throws {
        let bench = Bench()
        let crash = CrashPoint(step)
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1 }, hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3)
        let committed = try bench.manifest(id).duration
        Task { _ = try? await recorder.stop() }
        await crash.wait()

        let next = bench.recorder()
        #expect(await next.recoverableCaptures().map(\.id) == [id])
        let callsBefore = bench.library.calls
        let recovered = try await next.recover(id)
        #expect(bench.library.calls == callsBefore + 1)
        #expect(bench.library.saved.count == 1)
        // Before the last commit the last second is still in memory only.
        let expected = step == .microphoneClosed ? committed : 3
        #expect(isPattern(bench.library.saved.first?.samples, seconds: expected))
        #expect(bench.library.saved.first?.id == recovered.recordingID)
        // A Stop that had finished the file was no interrupted recording.
        #expect(recovered.endReason == (step == .markedEncoded ? .stopped : .recoveredAfterInterruption))
        #expect(!bench.exists(id))
    }

    /// The save had succeeded, only the marker is missing: nothing to recover.
    @Test func aCaptureThatTheLibraryHasIsRemovedAndNotOffered() async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        #expect(try bench.manifest(id).state == .encoded)

        // While the library cannot answer, the capture is kept and not called unsaved.
        bench.library.refuseToAnswer(true)
        let next = bench.recorder()
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(await next.damagedCaptures() == [DamagedCapture(id: id, reason: .libraryUnavailable)])
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await next.discardRecoverable(id) })
        else { Issue.record("discarded?"); return }
        #expect(bench.exists(id))

        bench.library.refuseToAnswer(false)
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(await next.damagedCaptures().isEmpty)
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 1)
        #expect(bench.library.saved.first?.capture.endReason == .stopped)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 3))
    }

    @Test func crashBetweenSavedAndDeleteOnlyCleansUp() async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedSaved)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        #expect(try bench.manifest(id).state == .saved)
        #expect(try bench.manifest(id).recordingID == bench.library.saved.first?.id)

        let next = bench.recorder()
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 1)
    }

    @Test(arguments: [CaptureStep.encoded, .markedEncoded, .libraryCommitted])
    func crashDuringRecoveryCanBeRecoveredAgain(at step: CaptureStep) async throws {
        let bench = Bench()
        let first = bench.recorder()
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        let committed = await first.status().capturedDuration

        let crash = CrashPoint(step)
        let second = bench.recorder(hook: crash.hook)
        Task { _ = try? await second.recover(id) }
        await crash.wait()

        let third = bench.recorder()
        if step == .libraryCommitted {
            // The recovery had succeeded.
            #expect(await third.recoverableCaptures().isEmpty)
        } else {
            #expect(try await third.recover(id).endReason == .recoveredAfterInterruption)
        }
        #expect(bench.library.saved.first?.capture.endReason == .recoveredAfterInterruption)
        #expect(bench.library.saved.count == 1)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: committed))
        #expect(!bench.exists(id))
    }

    /// Also when its size is still right, and when an earlier version noted only the size.
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func aDamagedEncodedFileIsReplacedFromTheRawAudio(sameSize: Bool, hasDigest: Bool) async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedEncoded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        let file = bench.folder(id).appendingPathComponent("recording.raw")
        try (sameSize ? Data(count: try Data(contentsOf: file).count) : Data([1, 2, 3])).write(to: file)

        if !hasDigest {
            var manifest = try bench.manifest(id)
            manifest.encoded?.sha256 = nil
            try manifest.data().write(to: bench.folder(id).appendingPathComponent(CaptureFolder.manifestName))
        }

        // The recording had been stopped; only its file is made again.
        #expect(try await bench.recorder().recover(id).endReason == .stopped)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test func whatCannotBeListedIsNotSaidToBeAbsent() async throws {
        let bench = Bench()
        let first = bench.recorder()
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        #expect(await first.keptCaptures().isComplete)
        let captures = bench.folder(id).deletingLastPathComponent().path
        chmod(captures, 0)
        let kept = await first.keptCaptures()
        chmod(captures, 0o755)
        #expect(!kept.isComplete)
    }

    /// Damage can leave a manifest that reads well and whose counts no number can hold. Adding them
    /// up ended the app at every launch.
    @Test func countsThatCannotBeAddedUpAreDamage() async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedEncoded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        var manifest = try bench.manifest(id)
        manifest.pieces = [.init(index: 1, frames: .max, state: .closed), .init(index: 2, frames: 1, state: .closed)]
        try manifest.data().write(to: bench.folder(id).appendingPathComponent(CaptureFolder.manifestName))

        let next = bench.recorder()
        await next.housekeeping()
        #expect(await next.keptCaptures().captures.map(\.canRecover) == [true])
        _ = try await next.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    /// The library may have this recording, or may have had it until the user deleted
    /// it, and cannot say. It is not offered then, and a late Recover changes nothing.
    /// A damaged manifest must not get a folder, or a file elsewhere, taken for the
    /// recording: the raw pieces are still there.
    @Test(arguments: ["", ".", "..", "a link", "a folder"])
    func onlyAPlainFileInTheFolderIsTakenForTheEncodedOne(_ named: String) async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedEncoded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        Task { _ = try? await recorder.stop() }
        await crash.wait()

        var manifest = try bench.manifest(id)
        var encoded = try #require(manifest.encoded)
        let folder = bench.folder(id)
        switch named {
        case "a link":
            // To a file elsewhere of the same size.
            let elsewhere = bench.root.appendingPathComponent("elsewhere")
            try Data(count: Int(encoded.bytes)).write(to: elsewhere)
            let file = folder.appendingPathComponent(encoded.fileName)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        default:
            encoded.fileName = named == "a folder" ? "inner" : named
            if named == "a folder" {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: false)
            }
            var info = stat()
            #expect(stat(folder.appendingPathComponent(encoded.fileName).path, &info) == 0)
            encoded.bytes = Int64(info.st_size)
            // An empty folder can have no size, and the manifest asks for one.
            try #require(encoded.bytes > 0 || named == "a folder")
        }
        manifest.encoded = encoded
        try manifest.data().write(to: folder.appendingPathComponent(CaptureFolder.manifestName))

        let next = bench.recorder()
        #expect(await next.recoverableCaptures().map(\.id) == [id])
        _ = try await next.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test(arguments: [true, false]) func nothingIsRecoveredWhileTheLibraryCannotAnswer(fileIsWhole: Bool) async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedEncoded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        if !fileIsWhole { try Data([1]).write(to: bench.folder(id).appendingPathComponent("recording.raw")) }

        bench.library.refuseToAnswer(true)
        let next = bench.recorder()
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await next.recover(id) })
        else { Issue.record("recovered?"); return }
        #expect(bench.library.calls == 0 && bench.encoders.encodersMade == 1)
        #expect(bench.exists(id))

        bench.library.refuseToAnswer(false)
        _ = try await next.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    /// Saved, but the folder could not be removed and has lost its manifest since. Then
    /// the library's audio is lost: the raw pieces are the only copy.
    @Test func theLastCopyIsOfferedAlsoWithoutItsManifest() async throws {
        let bench = Bench()
        let recorder = bench.recorder(hook: { step in if step == .libraryCommitted { bench.disk.failManifests([EIO]) } })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        bench.library.lose(id)
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
        _ = try await recorder.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    @Test func aFailedSaveKeepsTheCaptureAndRecoversLater() async throws {
        let bench = Bench()
        bench.library.failNext(2)
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.stop() }) else { Issue.record("saved?"); return }
        #expect(await recorder.status() == .idle)
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.recover(id) }) else { Issue.record("saved?"); return }
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
        _ = try await recorder.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
        #expect(!bench.exists(id))
    }

    @Test func aManifestThatCannotBeWrittenWhileSavingKeepsTheCapture() async throws {
        let bench = Bench()
        let recorder = bench.recorder(hook: { step in
            // The next manifest is `encoded`. Recovery works again.
            if step == .encoded, bench.library.saved.isEmpty, bench.disk.armOnce() { bench.disk.failManifests([EIO]) }
        })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.stop() }) else { Issue.record("saved?"); return }
        #expect(bench.exists(id))
        _ = try await recorder.recover(id)
        #expect(bench.library.saved.count == 1)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    /// The library has the recording: a marker that cannot be written after that is
    /// not a failed save.
    @Test(arguments: [true, false]) func aSavedMarkerThatCannotBeWrittenIsStillASuccess(sameProcess: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(hook: { step in if step == .libraryCommitted { bench.disk.failManifests([EIO]) } })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let stopped = try await recorder.stop()
        #expect(stopped.recordingID == bench.library.saved.first?.id)
        #expect(stopped.endReason == .stopped && near(stopped.duration, 1))
        #expect(try bench.manifest(id).state == .encoded)

        // Not offered in this process, whatever the library says or does not say.
        bench.library.refuseToAnswer(true)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await recorder.damagedCaptures().isEmpty)
        #expect(bench.exists(id))
        bench.library.refuseToAnswer(false)
        let next = sameProcess ? recorder : bench.recorder()
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 1)
    }

    /// Stop could not remove the folder, and the user deletes the recording.
    @Test(arguments: [true, false]) func aRecordingDeletedBeforeTheCleanUpDoesNotComeBack(sameProcess: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(hook: { step in if step == .libraryCommitted { bench.disk.failManifests([EIO]) } })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        bench.library.delete(id)
        let next = sameProcess ? recorder : bench.recorder()
        #expect(await failure { () async throws(RecorderError) in try await next.recover(id) } == .noAudio)
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(!bench.exists(id))
        #expect(bench.library.saved.isEmpty && bench.library.calls == 1)
    }

    @Test func aFolderThatCannotBeDeletedIsStillSavedAndGoesLater() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.forbidRemoving(true)
        _ = try await recorder.stop()
        #expect(bench.exists(id))
        #expect(await recorder.recoverableCaptures().isEmpty)
        bench.disk.forbidRemoving(false)
        await bench.recorder().housekeeping()
        #expect(!bench.exists(id))
    }

    // MARK: Damage

    /// A capture cut off after three pieces of a second and a last, open one.
    private func crashed(_ bench: Bench) async throws -> CaptureSessionID {
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3.5)
        #expect(try bench.manifest(id).pieces.count == 4)
        return id
    }

    @Test(arguments: [0, 1]) func aTruncatedLastPieceKeepsItsWholeFrames(oddByte: Int) async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        #expect(truncate(bench.pieceURL(id, 4).path, off_t(4_800 * 2 + oddByte)) == 0)
        let next = bench.recorder()
        #expect(near(await next.recoverableCaptures().first?.recoverableDuration, 3.1))
        _ = try await next.recover(id)
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 3.1))
        #expect(entry.capture.gaps.count == 1 && near(entry.capture.gaps.first?.duration, 0.4))
    }

    @Test func wholeFramesBeyondTheManifestAreUsed() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        let handle = try FileHandle(forWritingTo: bench.pieceURL(id, 4))
        try handle.seekToEnd()
        let extra = SyntheticAudioSource.samples(168_000..<172_800)
        try handle.write(contentsOf: extra.withUnsafeBytes { Data($0) } + Data([7]))
        try handle.close()
        _ = try await bench.recorder().recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 3.6))
    }

    @Test func aMissingPieceCostsOnlyItself() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        var manifest = try bench.manifest(id)
        manifest.markers = [0.5, 1.5, 3.2]
        manifest.gaps = [CaptureGap(position: 2.5, duration: 9, reason: .userPause)]
        try manifest.data().write(to: bench.folder(id).appendingPathComponent("manifest.json"))
        try FileManager.default.removeItem(at: bench.pieceURL(id, 2))

        _ = try await bench.recorder().recover(id)
        let entry = try #require(bench.library.saved.first)
        #expect(entry.samples == SyntheticAudioSource.samples(0..<48_000) + SyntheticAudioSource.samples(96_000..<168_000))
        let gaps = entry.capture.gaps
        #expect(gaps.map(\.reason) == [.unknown, .userPause])
        #expect(near(gaps.first?.position, 1) && near(gaps.first?.duration, 1) && near(gaps.last?.position, 1.5))
        #expect(entry.capture.markers.count == 3)
        #expect(zip(entry.capture.markers, [0.5, 1, 2.2]).allSatisfy { near($0, $1) })
    }

    @Test func aDefectivePieceCostsOnlyItsRest() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        bench.disk.failRead(call: 2) // the second piece
        _ = try await bench.recorder().recover(id)
        let entry = try #require(bench.library.saved.first)
        #expect(entry.samples == SyntheticAudioSource.samples(0..<48_000) + SyntheticAudioSource.samples(96_000..<168_000))
        #expect(entry.capture.gaps.map(\.reason) == [.unknown])
    }

    @Test(arguments: ["missing", "garbage", "invalid value"])
    func withoutAManifestTheAudioIsStillFound(_ damage: String) async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        let url = bench.folder(id).appendingPathComponent("manifest.json")
        switch damage {
        case "missing": try FileManager.default.removeItem(at: url)
        case "garbage": try Data("{\"schemaVersion\": 1, \"sta".utf8).write(to: url)
        default:
            let text = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\"audioOnly\" : false", with: "\"audioOnly\" : true")
                .replacingOccurrences(of: "\"state\" : \"recording\"", with: "\"state\" : \"nonsense\"")
            try Data(text.utf8).write(to: url)
        }
        let next = bench.recorder()
        let found = try #require(await next.recoverableCaptures().first)
        #expect(found.id == id)
        if damage == "invalid value" {
            // What can still be read is kept.
            #expect(found.audioOnly)
            #expect(found.startedAt == ManualClock.start)
        }
        _ = try await next.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 3.5))
        #expect(!bench.exists(id))
    }

    @Test func inDoubtACaptureIsKeptAndReported() async throws {
        let bench = Bench()
        let captures = bench.directories.captures
        func make(_ name: String, _ files: [String: String]) throws {
            let folder = captures.appendingPathComponent("\(name).capture")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (file, text) in files { try Data(text.utf8).write(to: folder.appendingPathComponent(file)) }
        }
        try make("damaged", ["manifest.json": "?"])
        try make("newer", ["manifest.json": "{\"schemaVersion\": 2}", "piece-000001.pcm": "abcd"])
        try make("strange", ["something.opus": "abcd"])
        let recorder = bench.recorder()
        #expect(await recorder.recoverableCaptures().isEmpty)
        let damaged = Set(await recorder.damagedCaptures())
        #expect(damaged == [
            DamagedCapture(id: .init(rawValue: "damaged"), reason: .noAudioFound),
            DamagedCapture(id: .init(rawValue: "newer"), reason: .newerVersion),
            DamagedCapture(id: .init(rawValue: "strange"), reason: .noAudioFound),
        ])
        try await recorder.discardRecoverable(.init(rawValue: "damaged"))
        #expect(await recorder.damagedCaptures().count == 2)
    }

    /// Only an encoded file is left, and the library cannot say whether it has the
    /// recording. "No audio" would be untrue, and discarding would be a guess.
    @Test(arguments: [nil, "?"]) func aDamagedCaptureIsKeptWhileTheLibraryCannotAnswer(manifest: String?) async throws {
        let bench = Bench()
        let id = CaptureSessionID(rawValue: "x")
        try FileManager.default.createDirectory(at: bench.folder(id), withIntermediateDirectories: true)
        try Data("abcd".utf8).write(to: bench.folder(id).appendingPathComponent("recording.opus"))
        if let manifest { try Data(manifest.utf8).write(to: bench.folder(id).appendingPathComponent("manifest.json")) }
        bench.library.refuseToAnswer(true)
        let recorder = bench.recorder()
        #expect(await recorder.damagedCaptures() == [DamagedCapture(id: id, reason: .libraryUnavailable)])
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.discardRecoverable(id) })
        else { Issue.record("discarded?"); return }
        // "No audio" would be untrue here too: the library may have the recording.
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.recover(id) })
        else { Issue.record("said that there is no audio"); return }
        #expect(bench.files(id).contains("recording.opus"))

        bench.library.refuseToAnswer(false)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(id) } == .noAudio)
        #expect(await recorder.damagedCaptures() == [DamagedCapture(id: id, reason: .noAudioFound)])
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id))
    }

    @Test func aManifestThatCannotBeReadNowIsNotTakenForDamaged() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        let path = bench.folder(id).appendingPathComponent("manifest.json").path
        chmod(path, 0)
        let recorder = bench.recorder()
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await recorder.damagedCaptures() == [DamagedCapture(id: id, reason: .unreadable)])
        chmod(path, 0o644)
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
    }

    @Test func emptyCapturesAndLeftoverFilesAreCleanedUp() async throws {
        let bench = Bench()
        let empty = try await bench.recorder().start(RecordingOptions())
        let withAudio = try await crashed(bench)
        let leftover = bench.folder(withAudio).appendingPathComponent(".manifest.json.tmp-1")
        try Data("x".utf8).write(to: leftover)
        let bare = bench.directories.captures.appendingPathComponent("bare.capture")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try Data([1]).write(to: bare.appendingPathComponent("piece-000001.pcm"))

        let recorder = bench.recorder()
        #expect(await recorder.recoverableCaptures().map(\.id) == [withAudio])
        #expect(!bench.exists(empty))
        #expect(!FileManager.default.fileExists(atPath: bare.path))
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(await recorder.damagedCaptures().isEmpty)
    }

    @Test func theRunningCaptureIsNotOfferedForRecovery() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(id) } == .superseded)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == .superseded)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    // MARK: Discard

    @Test func discardLeavesNothing() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        try await recorder.discard()
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 0)
        #expect(await recorder.status() == .idle)
        #expect(!bench.source.isDelivering)
        #expect(await bench.recorder().recoverableCaptures().isEmpty)
    }

    @Test func crashRightAfterTheDiscardMarkerNeverBringsItBack() async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedDiscarded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        Task { _ = try? await recorder.discard() }
        await crash.wait()
        #expect(try bench.manifest(id).state == .discarded)
        #expect(FileManager.default.fileExists(atPath: bench.pieceURL(id, 1).path))

        let next = bench.recorder()
        #expect(await failure { () async throws(RecorderError) in try await next.recover(id) } == .noAudio)
        #expect(await next.recoverableCaptures().isEmpty)
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 0)
    }

    @Test func crashRightBeforeTheDiscardMarkerStaysRecoverable() async throws {
        let bench = Bench()
        let crash = CrashPoint(.willMarkDiscarded)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        Task { _ = try? await recorder.discard() }
        await crash.wait()
        #expect(await bench.recorder().recoverableCaptures().map(\.id) == [id])
    }

    /// The manifest goes last, so a deletion cut short never looks like audio
    /// without a manifest.
    @Test func aDeletionCutShortKeepsTheMarker() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        var files = CaptureFileOperations.live
        files.remove = { url in
            if url.lastPathComponent == "piece-000003.pcm" { throw TestFailure() }
            try CaptureFileOperations.live.remove(url)
        }
        let folder = CaptureFolder(url: bench.folder(id), files: files)
        var manifest = try bench.manifest(id)
        manifest.state = .discarded
        try folder.write(manifest)
        #expect(throws: TestFailure.self) { try folder.delete() }
        #expect(bench.files(id).contains("manifest.json"))
        #expect(await bench.recorder().recoverableCaptures().isEmpty)
        #expect(!bench.exists(id))
    }

    @Test func discardWorksWithoutRoomForTheMarker() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        bench.disk.failManifests([ENOSPC])
        try await recorder.discard()
        #expect(!bench.exists(id))
    }

    @Test func discardingARecoverableCapture() async throws {
        let bench = Bench()
        let id = try await crashed(bench)
        let recorder = bench.recorder()
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id))
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(bench.library.calls == 0)
        // Asked again, it is still gone.
        try await recorder.discardRecoverable(id)
    }

    /// The library cannot remove its unfinished copy now.
    @Test(arguments: [true, false]) func aDiscardThatTheLibraryCannotFinishIsFinishedLater(live: Bool) async throws {
        let bench = Bench()
        let first = bench.recorder()
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        bench.library.refuseToForget(true)
        let recorder = live ? first : bench.recorder()
        if live { try await recorder.discard() } else { try await recorder.discardRecoverable(id) }
        #expect(try bench.manifest(id).state == .discarded)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await recorder.damagedCaptures().isEmpty)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(id) } == .noAudio)
        #expect(bench.exists(id))
        bench.library.refuseToForget(false)
        await recorder.housekeeping()
        #expect(!bench.exists(id))
        #expect(bench.library.forgottenCaptures == [id])
        #expect(bench.library.calls == 0)
    }

    // MARK: Stop against Discard

    @Test func stopThenDiscardSaves() async throws {
        let bench = Bench()
        let crash = CrashPoint(.lastAudioCommitted)
        let recorder = bench.recorder(hook: crash.hook)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        #expect(await failure { () async throws(RecorderError) in try await recorder.discard() } == .superseded)
    }

    @Test func discardThenStopDiscards() async throws {
        let bench = Bench()
        let crash = CrashPoint(.markedDiscarded)
        let recorder = bench.recorder(hook: crash.hook)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        Task { _ = try? await recorder.discard() }
        await crash.wait()
        #expect(await failure { () async throws(RecorderError) in try await recorder.stop() } == .superseded)
        #expect(bench.library.calls == 0)
    }

    @Test func exactlyOneOfStopAndDiscardWins() async throws {
        for round in 0..<30 {
            let bench = Bench()
            let recorder = bench.recorder()
            _ = try await recorder.start(RecordingOptions())
            await bench.record(recorder, seconds: 0.3)
            async let first = Self.run(recorder, stop: round.isMultiple(of: 2))
            async let second = Self.run(recorder, stop: !round.isMultiple(of: 2))
            let (a, b) = await (first, second)
            let (stop, discard) = round.isMultiple(of: 2) ? (a, b) : (b, a)
            #expect((stop == nil) != (discard == nil))
            let loser = stop ?? discard
            #expect(loser == .superseded || loser == .invalidState(.idle))
            #expect(bench.library.saved.count == (stop == nil ? 1 : 0))
            #expect(await recorder.recoverableCaptures().isEmpty)
        }
    }

    private static func run(_ recorder: CaptureRecorder, stop: Bool) async -> RecorderError? {
        await failure { () async throws(RecorderError) in
            if stop { _ = try await recorder.stop() } else { try await recorder.discard() }
        }
    }

    @Test func twoStopsGetTheSameRecording() async throws {
        let bench = Bench()
        let gate = AsyncStream<Void>.makeStream()
        let recorder = bench.recorder(hook: { step in if step == .encoded { for await _ in gate.stream {} } })
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let first = Task { try await recorder.stop() }
        try await until("the first stop") { await recorder.status().phase == .stopping }
        // Runs up to the recorder's queue before the next line, so the answer to
        // `status` comes after the second Stop has begun to wait.
        let second = Task.immediate { try await recorder.stop() }
        _ = await recorder.status()
        gate.continuation.finish()
        #expect(try await first.value == second.value)
        #expect(bench.library.calls == 1)
    }
}
