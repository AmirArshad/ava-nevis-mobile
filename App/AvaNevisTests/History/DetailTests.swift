import AVCore
import AVEncoding
import Foundation
import Testing
@testable import AvaNevis

private let run = EngineRun(engine: .parakeetV3, engineLabel: "Parakeet v3", model: "m", requestedCompute: "all", deviceModel: "iPhone18,2",
                            osVersion: "26.0", appVersion: "", completedAt: .now)

private func line(_ start: Double, _ end: Double, _ text: String = "x", speaker: String? = nil) -> TranscriptSegment {
    TranscriptSegment(start: start, end: end, text: text, speaker: speaker)
}

@Suite struct ReadingTimelineTests {
    @Test func gapsAndMarksSitWhereTheyHappened() {
        let timeline = ReadingTimeline(
            segments: [line(0, 9), line(9, 18), line(18, 26)],
            gaps: [CaptureGap(position: 18, duration: 42, reason: .interruption), CaptureGap(position: 12, duration: 5, reason: .userPause)],
            markers: [18, 30, 0]
        )
        #expect(timeline.entries.map(\.id) == ["marker-0", "line-0", "line-1", "gap-0", "gap-1", "marker-1", "line-2", "marker-2"])
        #expect(ReadingTimeline(segments: [], gaps: [CaptureGap(position: 1, duration: 1, reason: .unknown)], markers: [2]).entries.count == 2)
    }

    @Test func theCursorFollowsThePosition() {
        let lines = [line(1, 3), line(3, 5), line(8, 9)]
        #expect(LineCursor(at: 0.5, in: lines) == nil)
        #expect(LineCursor(at: 1, in: lines)?.index == 0)
        let second = LineCursor(at: 3, in: lines)
        #expect(LineCursor.state(ofLine: 0, at: second) == .played)
        #expect(LineCursor.state(ofLine: 1, at: second) == .active)
        #expect(LineCursor.state(ofLine: 2, at: second) == .upcoming)
        // Silence after the second line: nothing is being said.
        #expect(LineCursor.state(ofLine: 1, at: LineCursor(at: 6, in: lines)) == .played)
        #expect(LineCursor(at: 3, in: []) == nil)
    }

    @Test func aSearchHitFindsItsLineAndSpeakersKeepTheirOrder() {
        let timeline = ReadingTimeline(segments: [line(0, 1, speaker: "B"), line(4.2, 5, speaker: "A"), line(6, 7, speaker: "B")], gaps: [], markers: [])
        #expect(timeline.lineIndex(startingNear: 4.2) == 1)
        #expect(timeline.speakers == ["B", "A"])
    }
}

@MainActor @Suite struct PresentationTests {
    @Test func gapsNameTheirReasonPlaceAndLength() {
        let pause = CaptureGap(position: 18, duration: 120, reason: .userPause)
        #expect(pause.text.hasPrefix("Paused at 00:18"))
        #expect(pause.text.hasSuffix(DurationText.spoken(120)))
        #expect(CaptureGap(position: 0, duration: 1, reason: .interruption).text.hasPrefix("Interrupted"))
        #expect(CaptureGap(position: 65, duration: 1, reason: .interruption).spokenText.contains(DurationText.spoken(65)))
    }

    @Test func everyEarlyEndHasAReasonInWords() {
        #expect(CaptureEndReason.stopped.earlyEndText == nil)
        let texts = [CaptureEndReason.interruptionNotResumed, .inputLost, .storageFull, .recoveredAfterInterruption].map(\.earlyEndText)
        #expect(texts.allSatisfy { $0?.hasPrefix("Ended early") == true })
        #expect(Set(texts).count == 4)
    }

    @Test func unknownComputeIsNeverGuessed() {
        func technical(_ run: EngineRun) -> [String: String] {
            Dictionary(uniqueKeysWithValues: DetailFacts.technical(run).map { ($0.label, $0.value) })
        }
        #expect(technical(run)["Processor"] == "Any available requested. The system did not report which one ran.")
        #expect(technical(run)["Device"] == "iPhone18,2")
        #expect(technical(run)["Revision"] == nil && technical(run)["App version"] == nil, "not stored, so not shown")
        var known = run
        known.actualCompute = "cpuOnly"
        #expect(technical(known)["Processor"] == "Main processor")
    }

    /// Where it was made is said only when it is known.
    @Test func theDetailsSayWhereEachPartWasMade() {
        func place(_ facts: [DetailFact]) -> String? { facts.first { $0.label == "Made on" }?.value }
        #expect(place(DetailFacts.transcript(run, language: nil, thisModel: "iPhone18,2")) == "This \(HistoryText.device)")
        #expect(place(DetailFacts.transcript(run, language: nil, thisModel: "iPhone17,1")) == "Another iPhone")
        var desktop = run
        desktop.deviceModel = ""
        #expect(place(DetailFacts.transcript(desktop, language: nil, thisModel: "iPhone18,2")) == nil)

        var summary = RecordingSummary(id: SummaryID("a"), text: nil, model: "Apple on-device model", device: nil, madeAt: nil)
        #expect(place(DetailFacts.summary(summary, thisModel: "iPhone18,2")) == "Your computer")
        summary.device = SummaryDevice(model: "iPad16,3", name: "iPad", osVersion: "27", appVersion: "1")
        #expect(place(DetailFacts.summary(summary, thisModel: "iPhone18,2")) == "Another iPad")
        #expect(DetailFacts.summary(summary, thisModel: "").map(\.label) == ["Summarised with", "Made on"], "no date and no format")

        let found = RecordingSpeakers.Result(model: SpeakerEngineName.nemotron, speakerCount: 1, completedAt: nil)
        #expect(DetailFacts.speakers(found).map(\.value) == ["One speaker found", "Nemotron 3"])
    }

    @Test func theStoredModelNameKeepsItsVariant() {
        var corrected = run
        corrected.model = "parakeet-tdt-0.6b-v3-coreml (int8-v2)"
        #expect(DetailFacts.technical(corrected).first { $0.label == "Model" }?.value == "parakeet-tdt-0.6b-v3-coreml (int8-v2)")
    }

    @Test func theReaderSaysWhyThereIsNoText() {
        let text = Transcript(segments: [line(0, 1)], language: nil, duration: 1, engineRun: run)
        func state(_ status: TranscriptionStatus, job: TranscriptionJobState? = nil, audioOnly: Bool = false, _ transcript: Transcript? = nil) -> TranscriptState {
            TranscriptState(row: HistoryRow(recording: sample("a", status: status, audioOnly: audioOnly), job: job), transcript: transcript, problem: nil)
        }
        #expect(state(.pending) == .notStarted)
        #expect(state(.pending, job: .waiting(.queued)) == .queued)
        #expect(state(.pending, job: .waiting(.appNotActive)) == .paused)
        #expect(state(.pending, job: .waiting(.needsModelSetup)) == .needsSetup)
        #expect(state(.pending, job: .waiting(.deviceBusy)) == .deviceBusy)
        #expect(state(.pending, job: .preparing) == .preparing)
        #expect(state(.pending, job: .running(fraction: 0.2), text) == .running(0.2))
        #expect(state(.failed(code: "X", message: "Why")) == .failed("Why", code: "X"))
        #expect(state(.failed(code: TranscriptionStatus.audioOnlyCode, message: nil), audioOnly: true) == .audioOnly)
        #expect(state(.completed, text) == .complete)
        #expect(state(.completed, Transcript(segments: [], language: nil, duration: 1, engineRun: run)) == .noSpeech)
        if case .unreadable = state(.completed) {} else { Issue.record("a missing transcript must be reported") }
        #expect(TranscriptState.failed("Why", code: "X").note(hasTranscript: true)?.contains("Why") == true)
        #expect(TranscriptState.complete.note(hasTranscript: true) == nil)
    }

    /// Never that it goes on: the system can pause it at any time.
    @Test func aRunningTranscriptionSaysWhatLeavingDoes() {
        let state = TranscriptState.running(0.2)
        #expect(state.note(hasTranscript: false, mayGoOnAway: true)?.hasSuffix("May continue when you leave AvaNevis.") == true)
        #expect(state.note(hasTranscript: false)?.hasSuffix("Pauses when you leave AvaNevis.") == true)
    }

    @Test func theDetailsAreForFailuresThatNeedThem() {
        let broken = TranscriptState.failed("Why", code: "MODEL_LOAD_FAILED")
        #expect(broken.technical("com.apple.CoreML 6") == "MODEL_LOAD_FAILED\ncom.apple.CoreML 6")
        #expect(broken.technical(nil) == "MODEL_LOAD_FAILED", "after a restart only the code is known")
        #expect(broken.note(hasTranscript: false) == "Why")
        for state in [TranscriptState.failed("Why", code: "CANCELLED"), .failed("Why", code: "ENGINE_LANGUAGE_UNSUPPORTED"),
                      .failed("Why", code: "ENGINE_DEVICE_UNSUPPORTED"), .needsAnswer, .audioOnly, .notStarted, .unreadable("Why")] {
            #expect(state.technical("X 1") == nil)
        }
    }

    @Test func thePageKnowsTheErrorOnlyWhileItIsTrue() async {
        let id = RecordingID("a")
        let jobs = TranscriptionDouble()
        await jobs.set(failureDetail: "com.apple.CoreML 6")
        let model = RecordingDetailModel(id: id, library: LibraryDouble([sample("a")]), transcription: jobs)
        await model.apply(.failed(code: "X", message: "Why"))
        #expect(model.failureDetail == "com.apple.CoreML 6")
        await model.apply(.running(fraction: 0.1))
        #expect(model.failureDetail == nil)
    }

    @Test func theDetailFollowsItsRecording() async {
        let id = RecordingID("a")
        let library = LibraryDouble([sample("a")])
        let jobs = TranscriptionDouble()
        let model = RecordingDetailModel(id: id, library: library, transcription: jobs)
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.phase == .ready })

        await jobs.set(.running(fraction: 0.5), for: id)
        #expect(await eventually { model.row?.job == .running(fraction: 0.5) })
        await library.set(items: [sample("a", status: .completed)])
        await library.set(Transcript(segments: [line(0, 1)], language: nil, duration: 1, engineRun: run), for: id)
        await library.send(.updated(id))
        #expect(await eventually { model.timeline.lines.count == 1 })

        await library.set(items: [])
        await library.send(.deleted(id))
        #expect(await eventually { model.phase == .gone })
    }

    @Test(.timeLimit(.minutes(1))) func aSlowOlderLoadDoesNotUndoARename() async throws {
        let id = RecordingID("a")
        let library = LibraryDouble([sample("a", title: "Old")])
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        var held = await library.holdNextTranscript().makeAsyncIterator()
        let older = Task { await model.load() }
        let answer = try #require(await held.next())

        try await library.rename(id, to: "New")
        await model.load()
        answer.resume()
        await older.value
        #expect(model.recording?.title == "New")
        #expect(model.phase == .ready)
    }

    @Test(.timeLimit(.minutes(1))) func aSlowOlderLoadDoesNotBringBackADeletedRecording() async throws {
        let id = RecordingID("a")
        let library = LibraryDouble([sample("a")])
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        var held = await library.holdNextTranscript().makeAsyncIterator()
        let older = Task { await model.load() }
        let answer = try #require(await held.next())

        try await library.delete(id)
        await model.load()
        answer.resume()
        await older.value
        #expect(model.phase == .gone)
    }
}

@MainActor @Suite struct RecordingDetailUpdateTests {
    private let id = RecordingID("a")
    private let library = LibraryDouble([sample("a", title: "Old", status: .completed)])

    private func text(_ words: String) -> Transcript {
        Transcript(segments: [line(0, 1, words)], language: nil, duration: 1, engineRun: run)
    }

    private func following(_ body: (RecordingDetailModel) async throws -> Void) async throws {
        await library.set(text("before"), for: id)
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.phase == .ready })
        try await body(model)
    }

    @Test func aRenameDoesNotReadTheTranscriptAgain() async throws {
        try await following { model in
            try await library.rename(id, to: "New")
            #expect(await eventually { model.recording?.title == "New" })
            // The next change is read in full, so by then the rename has been dealt with.
            await library.set(text("after"), for: id)
            await library.send(.updated(id))
            #expect(await eventually { model.timeline.lines.first?.text == "after" })
            #expect(await library.transcriptReads == 2)
        }
    }

    /// A speaker named in another window, say: the recording is the same as before.
    @Test func anUpdateThatDoesNotShowInTheRecordingReadsEverything() async throws {
        try await following { model in
            await library.set(text("after"), for: id)
            await library.send(.updated(id))
            #expect(await eventually { model.transcript?.segments.first?.text == "after" })
        }
    }

    @Test(.timeLimit(.minutes(1))) func aLoadOvertakenByARenameStillArrives() async throws {
        await library.set(text("before"), for: id)
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        await model.load()
        await library.set(text("after"), for: id)
        var held = await library.holdNextTranscript().makeAsyncIterator()
        let older = Task { await model.load() }
        let answer = try #require(await held.next())

        try await library.rename(id, to: "New")
        await model.load(isUpdate: true)
        answer.resume()
        await older.value
        #expect(model.recording?.title == "New")
        #expect(model.transcript?.segments.first?.text == "after")
        #expect(model.timeline.lines.first?.text == "after")
    }
}

@MainActor @Suite struct ShareTests {
    @Test func fileNamesAreSafe() {
        #expect(ShareModel.fileName("Plan: A/B?") == "Plan A B")
        #expect(ShareModel.fileName("..") == "Recording")
        #expect(ShareModel.fileName("جلسه") == "جلسه")
        #expect(ShareModel.fileName(String(repeating: "ج", count: 300)).utf8.count <= 200)
    }

    @Test func onlyOldLeftoversOfSharingAreRemoved() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "ShareTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        // Nothing was ever shared: no folder, no trouble.
        ShareModel.removeLeftovers(in: root)
        #expect(!files.fileExists(atPath: root.path))

        defer { try? files.removeItem(at: root) }
        for (name, age) in [("old", 90_000.0), ("another-window", 3_600)] {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: folder.appending(path: "Talk.m4a"))
            try files.setAttributes([.creationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: folder.path)
        }
        ShareModel.removeLeftovers(in: root)
        #expect(try files.contentsOfDirectory(atPath: root.path) == ["another-window"])
        #expect(files.fileExists(atPath: root.appending(path: "another-window/Talk.m4a").path))
    }

    @Test func audioIsConvertedToATemporaryCopyThatIsRemoved() async throws {
        let fixture = try await HistoryFixture.make(empty: false)
        let root = FileManager.default.temporaryDirectory.appending(path: "ShareTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ShareModel(library: fixture.services.library, decoder: fixture.services.audioDecoder, temporaryRoot: root)
        let id = try #require(fixture.audioOnly)
        let recording = try #require(try await fixture.services.library.recording(id))
        for format in ShareFormat.audio {
            await model.make(recording, as: format)
            guard case .ready(let url) = model.phase else { Issue.record("\(format): \(model.phase)"); continue }
            #expect(url.deletingPathExtension().lastPathComponent == "Voice memo")
            #expect(abs(try AudioFileInfo(probing: url).duration - recording.duration) < 0.1)
            model.cancel()
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        let cancelled = Task { await model.make(recording, as: .convertedAudio(.wav)) }
        cancelled.cancel()
        await cancelled.value
        #expect(model.phase == .choosing)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        // The library's own words when there is nothing to export.
        await model.make(recording, as: .transcript(.srt))
        guard case .failed(let message) = model.phase else { Issue.record("must fail"); return }
        #expect(!message.isEmpty)

        let garden = try #require(fixture.gardenRecording)
        for format in ShareFormat.transcripts {
            await model.make(garden, as: format)
            guard case .ready(let url) = model.phase else { Issue.record("\(format): \(model.phase)"); continue }
            #expect(try String(contentsOf: url, encoding: .utf8).contains("quince"))
        }
    }
}
