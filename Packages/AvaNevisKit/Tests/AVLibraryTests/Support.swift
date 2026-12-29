import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// Ends the work like a killed process: nothing in the library tidies up after it.
struct PowerCut: Error {}
/// A write that the disk refuses.
let diskRefusal = CocoaError(.fileWriteOutOfSpace)

final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var cutAt: LibraryStep?
    private var refused: @Sendable (String) -> Bool = { _ in false }
    private var unflushed: String?

    func cut(at step: LibraryStep?) { lock.withLock { cutAt = step } }
    func refuse(_ match: @escaping @Sendable (String) -> Bool) { lock.withLock { refused = match } }

    /// The write of this file fails after its rename.
    func failFlush(of name: String?) { lock.withLock { unflushed = name } }

    var hooks: LibraryHooks {
        LibraryHooks(
            cut: { step in if self.lock.withLock({ self.cutAt == step }) { throw PowerCut() } },
            willWrite: { name in if self.lock.withLock({ self.refused })(name) { throw diskRefusal } },
            didRename: { name in if self.lock.withLock({ self.unflushed == name }) { throw diskRefusal } }
        )
    }
}

extension FileRecordingLibrary {
    /// The user was asked about the transcript as it is now, and chose.
    func save(_ transcript: Transcript, for id: RecordingID, choosing choice: ReplacedTranscriptChoice) async throws {
        let stamp = try #require(await transcriptHandwork(for: id)).stamp
        try await saveTranscript(transcript, for: id, replacing: ReplacementAnswer(choice: choice, stamp: stamp))
    }

    /// What the screen does for "Delete all".
    func deleteAllRecentlyDeleted() throws { try deletePermanently(recentlyDeleted().map(\.id)) }
}

/// Where the tests make their folders: scripts/test.sh names a folder on a RAM disk
/// in `AVANEVIS_TEST_FOLDER`, as they mostly wait for a real disk.
let scratchFolder = ProcessInfo.processInfo.environment["AVANEVIS_TEST_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default.temporaryDirectory

/// A clock that stands still until a test moves it.
final class TestTime: @unchecked Sendable {
    private let lock = NSLock()
    private var value = TestLibrary.clock
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A library in its own temporary folder, in Berlin time, with a clock of its own.
final class TestLibrary: Sendable {
    let base: URL
    let directories: AppDirectories
    let failures = Switch()
    let time = TestTime()
    static let zone = TimeZone(identifier: "Europe/Berlin")!
    /// 2026-12-25 15:30:00 in Berlin.
    static let clock = Date(timeIntervalSince1970: 1_798_209_000)

    init() throws {
        base = scratchFolder.appendingPathComponent("AVLibraryTests-\(UUID().uuidString)")
        directories = AppDirectories(root: base.appendingPathComponent("AvaNevis"), exports: base.appendingPathComponent("Exports"))
        try FileManager.default.createDirectory(at: directories.recordings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directories.captures, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    /// A fresh actor over the same folder: the app after a launch. Its clock
    /// keeps this object, and with it the folder, alive.
    func open() -> FileRecordingLibrary {
        FileRecordingLibrary(directories: directories, hooks: failures.hooks, timeZone: { Self.zone }, now: { withExtendedLifetime(self) { self.time.now } })
    }

    subscript(_ name: String) -> URL { directories.recordings.appendingPathComponent(name) }

    func write(_ text: String, to name: String) throws { try Data(text.utf8).write(to: self[name]) }
    func text(_ name: String) throws -> String { String(decoding: try Data(contentsOf: self[name]), as: UTF8.self) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: self[name].path) }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directories.recordings.path).sorted() }
    func names(_ match: (String) -> Bool) throws -> [String] { try names().filter(match) }
    func hidden() throws -> [String] { try names { $0.hasPrefix(".") } }

    func rows() throws -> [JSONObject] {
        try JSONValue.parse(Data(contentsOf: self["meetings.json"])).value.arrayValue!.map { $0.objectValue! }
    }

    static let audio = Data("OggS".utf8) + Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    func capture(
        _ session: String = "session-1", at start: Date = clock, audioOnly: Bool = false,
        request: TranscriptionRequest? = TranscriptionRequest(engine: .parakeetV3, language: "de")
    ) throws -> FinishedCapture {
        let folder = directories.captures.appendingPathComponent("\(session).capture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("final.opus")
        try Self.audio.write(to: file)
        return FinishedCapture(
            sessionID: CaptureSessionID(rawValue: session), audioFile: file, startedAt: start, duration: 125.5,
            audioOnly: audioOnly, endReason: .interruptionNotResumed,
            gaps: [CaptureGap(position: 10.25, duration: 60, reason: .interruption)], markers: [3.5, 90],
            input: AudioInputDescriptor(name: "iPhone Microphone", portType: "MicrophoneBuiltIn"), transcription: request
        )
    }
}

let run = EngineRun(
    engine: .parakeetV3, engineLabel: "Parakeet v3", model: "parakeet-tdt-0.6b-v3-coreml", modelRevision: "abc123",
    requestedCompute: "cpuAndNeuralEngine", actualCompute: nil, deviceModel: "iPhone18,2", osVersion: "26.1",
    appVersion: "0.1", completedAt: TestLibrary.clock
)

func transcript(_ lines: [(Double, Double, String)], language: String? = "en", speaker: String? = nil) -> Transcript {
    Transcript(
        segments: lines.map { TranscriptSegment(start: $0.0, end: $0.1, text: $0.2, speaker: speaker) },
        language: language, duration: 65, engineRun: run
    )
}

/// The full record a desktop release writes: the fields of `add_meeting` and of
/// `commit_transcription_attempt` (backend/meeting_manager.py), the request and
/// result shapes of backend/meetings/normalization.py, the `ai` block of
/// backend/meetings/paths.py, and the fields of the Whisper-era record in
/// tests/python/test_whisper_era_records.py. The number forms (`11.0`, `1e-05`)
/// and the made-up keys test that nothing is changed on the way through.
func desktopRecord(id: String = "20260302_101500", title: String = "Roadmap sync", shared: String = "") -> String {
    """
      {
        "id": "\(id)",
        "title": "\(title)",
        "date": "2026-03-02T10:15:00.123456",
        "duration": "0:11",
        "durationSeconds": 11.0,
        "audioPath": "C:\\\\Users\\\\someone\\\\recordings\\\\meeting_\(id).opus",
        "transcriptPath": "/home/someone/recordings/meeting_\(id).md",
        "language": "en",
        "model": "small",
        "transcriptionStatus": "completed",
        "transcriptionError": null,
        "tag": "interview",
        "transcriptionDevice": "cuda",
        "transcriptionComputeType": "float16",
        "transcriptionRequest": {
          "schemaVersion": 1,
          "attemptId": "33333333-3333-4333-8333-333333333333",
          "engine": "whisper",
          "language": "en",
          "artifactRevision": null,
          "modelSize": "small"
        },
        "transcriptionResult": {
          "schemaVersion": 1,
          "attemptId": "33333333-3333-4333-8333-333333333333",
          "engine": "whisper",
          "language": "en",
          "device": "cuda",
          "computeType": "float16",
          "artifactRevision": null,
          "transcriptHash": null,
          "modelSize": "small"
        },
        "transcriptionEngine": "whisper",
        "transcriptionModelId": "small",
        "captionsPath": "/home/someone/recordings/meeting_\(id).captions.json",
        "speakerNames": {
          "SPEAKER_00": "Dana"
        },
        "tags": [
          "roadmap"
        ],
        "ai": {
          "diarization": {
            "status": "completed",
            "speakerCount": 2,
            "speakerNames": {
              "Speaker 1": "Zoë <host>"
            },
            "segmentsPath": "/home/someone/recordings/meeting_\(id).speakers.json"
          },
          "summary": {
            "status": "completed",
            "modelId": "qwen",
            "jsonPath": "/home/someone/recordings/meeting_\(id).summary.json",
            "markdownPath": "/home/someone/recordings/meeting_\(id).summary.md",
            "sourceTranscriptHash": "sha256:00"
          }
        },
        "futureField": {
          "nested": [
            1,
            2.50,
            1e-05,
            12345678901234567890123,
            true,
            null,
            {},
            []
          ],
          "متن": "سلام\\n\\"دنیا\\" 🎙️"
        }\(shared)
      }
    """
}

let desktopTranscript = """
    # Audio Transcript

    **File:** meeting_20260302_101500.opus
    **Date:** 2026-03-02 10:16:00
    **Duration:** 0:00:11
    **Language:** English
    **Transcribed with:** Diarization-guided Parakeet v3

    ---

    ## Transcript

    **[00:00 - 00:05]** **Speaker 1:**
    We agreed to ship the quarterly roadmap on Friday.

    **[00:06 - 00:11]** **Speaker 2:**
    Then the onboarding checklist moves to next sprint.

    """

extension TestLibrary {
    /// A desktop library with one recording and every kind of file it can have.
    func seedDesktop(_ records: [String]? = nil) throws {
        try write("[\n\((records ?? [desktopRecord()]).joined(separator: ",\n"))\n]", to: "meetings.json")
        try seedFiles("20260302_101500")
    }

    func seedFiles(_ id: String) throws {
        let stem = "meeting_\(id)"
        try Self.audio.write(to: self["\(stem).opus"])
        try write(desktopTranscript, to: "\(stem).md")
        for suffix in ["captions.json", "speakers.json", "summary.json", "summary.md", "transcript-old.captions.json"] {
            try write("{}", to: "\(stem).\(suffix)")
        }
    }
}

extension TestLibrary {
    /// What an earlier version left when its delete, which removed files for good, was cut
    /// off: the files set aside and the note. With `saved` the list was written already.
    func leaveOldDelete(_ id: RecordingID, saved: Bool) throws {
        let left = LibraryContents.serialize(try rows().filter { RecordMapping.id($0) != id.rawValue })
        var aside: [String] = []
        for name in try names({ $0.hasPrefix("meeting_\(id).") }) {
            let tombstone = ".\(name).deleting.4711"
            try FileManager.default.moveItem(at: self[name], to: self[tombstone])
            aside.append(tombstone)
        }
        let note = DeletionNote(libraryHash: DeletionNote.hash(left), files: aside)
        try JSONEncoder().encode(note).write(to: self[DeletionNote.name])
        if saved { try left.write(to: self["meetings.json"]) }
    }
}
