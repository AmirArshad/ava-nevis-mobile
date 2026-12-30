import AVCore
@testable import AVLibrary
import Foundation
import Testing
@testable import AVTranscription

/// From a review of "asking before a transcript with hand-made things is replaced".
@Suite(.timeLimit(.minutes(1))) struct ReplacementReviewTests {
    /// Makes one flush of `meetings.json` fail after its rename: the one that saves a transcript.
    private final class Flush: @unchecked Sendable {
        private let lock = NSLock()
        private var isArmed = false
        var isOn = false
        var hooks: LibraryHooks {
            LibraryHooks(
                willWrite: { name in self.lock.withLock { if self.isOn, name.hasSuffix(".md") { self.isArmed = true } } },
                didRename: { name in
                    let fails = self.lock.withLock {
                        defer { if name == "meetings.json" { self.isArmed = false } }
                        return self.isArmed && name == "meetings.json"
                    }
                    if fails { throw CocoaError(.fileWriteUnknown) }
                }
            )
        }
    }

    private func answered(_ stamp: String, _ choice: ReplacedTranscriptChoice) -> TranscriptionRequest {
        TranscriptionRequest(engine: .parakeetV3, language: "en", replacement: ReplacementAnswer(choice: choice, stamp: stamp))
    }

    /// The new transcript is the current one, and the old one is a version or gone. "Could not be
    /// saved", with "The earlier transcript is shown below" in the detail, is then not true.
    @Test(arguments: [ReplacedTranscriptChoice.keepAlongside, .replace])
    func aSaveThatIsOnlyInDoubtIsNotReportedAsNotSaved(_ choice: ReplacedTranscriptChoice) async throws {
        let world = try World(seconds: 10)
        let directories = world.directories
        try FileManager.default.createDirectory(at: directories.captures, withIntermediateDirectories: true)
        let audio = directories.captures.appendingPathComponent("final.opus")
        try Data("audio".utf8).write(to: audio)
        let flush = Flush()
        let library = FileRecordingLibrary(directories: directories, hooks: flush.hooks)
        let id = try await library.commit(FinishedCapture(
            sessionID: CaptureSessionID(rawValue: "s"), audioFile: audio, startedAt: Date(timeIntervalSince1970: 1_000), duration: 10,
            audioOnly: false, endReason: .stopped, gaps: [], markers: [], input: nil, transcription: World.request
        ))
        try await library.saveTranscript(Transcript(
            segments: [TranscriptSegment(start: 0, end: 1, text: "Old.", speaker: "Speaker 1")], language: "en", duration: 10,
            engineRun: EngineRun(engine: .appleSpeech, engineLabel: "Apple Speech", model: "en", deviceModel: "", osVersion: "", appVersion: "",
                                 completedAt: Date(timeIntervalSince1970: 2_000))
        ), for: id)
        let list = directories.recordings.appendingPathComponent("meetings.json")
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: list)) as? [[String: Any]])
        rows[0]["ai"] = ["diarization": ["speakerNames": ["Speaker 1": "Sara"]]]
        try JSONSerialization.data(withJSONObject: rows).write(to: list)

        let gate = HeavyWorkGate()
        let engine = ScriptedEngine(words: world.words, gate: gate)
        let queue = TranscriptionQueue(
            library: library, decoder: world.decoder, gate: gate, directories: directories, environment: World.environment,
            registrations: [.init(id: .parakeetV3) { engine }]
        )
        let desk = await Desk.started(gate, queue)
        defer { withExtendedLifetime(desk) {} }
        flush.isOn = true
        try await queue.enqueue(id, request: answered(try #require(await library.transcriptHandwork(for: id)).stamp, choice))
        try await eventually("the job ends") {
            switch await queue.jobState(for: id) { case .completed?, .failed?: true; default: false }
        }
        // This much holds: the new one is in place, once, and the old one is what was chosen.
        #expect(try await library.transcript(for: id)?.segments.first?.text.contains("w0") == true)
        #expect(try await library.transcriptVersions(for: id).map(\.speakerNames) == (choice == .keepAlongside ? [["Sara"]] : []))
        #expect(try await library.recording(id)?.transcription == .completed)
        #expect(await queue.jobState(for: id) == .completed)
    }

    /// The app ended between the save and the end of the job, and the user asks for another
    /// transcript before the queue has looked at its old jobs. The old job's result must not be
    /// saved a second time in place of a new run.
    @Test(arguments: [false, true]) func askingAgainAfterACrashAtTheSaveRunsAgain(named: Bool) async throws {
        let world = try World()
        try await world.add { $0.transcription = .completed }
        await world.library.setHandwork(TranscriptHandwork(speakerNames: ["Sara"], textEdited: false, stamp: "one"))
        await world.library.setSaveBehaviour(.hangAfterSaving)
        let first = await world.launch()
        try await first.enqueue(World.id, request: answered("one", .keepAlongside))
        try await eventually("the save") { await world.library.saveCalls == 1 }
        await world.library.setSaveBehaviour(.normal)

        if named { await world.library.setHandwork(TranscriptHandwork(speakerNames: ["Kim"], textEdited: false, stamp: "two")) }
        let second = await world.launch()
        try await second.enqueue(World.id, request: named ? answered("two", .keepAlongside) : World.request)
        try await second.wait(for: .completed)
        // Otherwise, with names, the version kept now and the current transcript are one and the same.
        let windows = await world.engine.offsets
        #expect(!windows.isEmpty, "nothing was transcribed")
    }
}
