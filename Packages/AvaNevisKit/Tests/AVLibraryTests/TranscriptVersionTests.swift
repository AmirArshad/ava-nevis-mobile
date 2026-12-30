import AVCore
@testable import AVLibrary
import Foundation
import Testing

extension TestLibrary {
    /// Names speakers in the record, as the desktop does.
    func name(_ names: [(String, String)], row index: Int = 0) throws {
        var rows = try rows()
        var ai = rows[index]["ai"]?.objectValue ?? JSONObject()
        var diarization = ai["diarization"]?.objectValue ?? JSONObject()
        diarization["speakerNames"] = .object(JSONObject(names.map { ($0.0, .string($0.1)) }))
        ai["diarization"] = .object(diarization)
        rows[index]["ai"] = .object(ai)
        try LibraryContents.serialize(rows).write(to: self["meetings.json"])
    }

    func file(_ key: String, _ row: Int = 0) throws -> String { try #require(RecordMapping.fileName(rows()[row], key)) }

    func versions(_ row: Int = 0) throws -> [JSONObject] { RecordMapping.versions(try rows()[row]) }

    func notes() throws -> [String] { try names { $0.hasPrefix(TranscriptFilesNote.prefix) } }

    /// Every file of a transcript in the recordings folder.
    func transcriptFiles() throws -> [String] {
        try names { !$0.hasPrefix(".") && ($0.hasSuffix(".md") || $0.hasSuffix(".captions.json")) }
    }
}

/// "Asking before a transcript with hand-made things is replaced", and what is kept.
@Suite struct TranscriptVersionTests {
    static let id = RecordingID("20261225_153000")
    private let id = Self.id
    private static let desktopID = RecordingID("20260302_101500")

    private static let old = Transcript(
        segments: [
            TranscriptSegment(start: 0, end: 2.5, text: "Hello.", speaker: "Speaker 2"),
            TranscriptSegment(start: 3, end: 5, text: "Hi.", speaker: "Speaker 1"),
            TranscriptSegment(start: 5, end: 6, text: "Well.", speaker: "Speaker 2"),
        ],
        language: "de", duration: 65, engineRun: run
    )
    private static func new(_ text: String = "New words.", minutes: Double = 60) -> Transcript {
        var made = transcript([(0, 5, text)], speaker: "Speaker 1")
        made.engineRun.engine = .appleSpeech
        made.engineRun.engineLabel = "Apple Speech"
        made.engineRun.model = "en-US"
        made.engineRun.completedAt = TestLibrary.clock + minutes * 60
        return made
    }

    /// A recording with a transcript whose speakers are named.
    private func named(_ names: [(String, String)] = [("Speaker 1", "Robin"), ("Speaker 2", "Sara")]) async throws -> TestLibrary {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        try await library.saveTranscript(Self.old, for: id)
        if !names.isEmpty { try files.name(names) }
        return files
    }

    private func edit(_ files: TestLibrary) throws {
        let name = try files.file("transcriptPath")
        try files.write(files.text(name).replacingOccurrences(of: "Hello.", with: "Hello there."), to: name)
    }

    // MARK: What is hand-made

    @Test func namesInTheOrderTheirSpeakersSpeak() async throws {
        let files = try await named([("Speaker 9", "Nobody"), ("Speaker 1", "Robin"), ("Speaker 2", "Sara"), ("Speaker 3", "Speaker 3")])
        let handwork = try #require(await files.open().transcriptHandwork(for: id))
        #expect(handwork.speakerNames == ["Sara", "Robin", "Nobody"])
        #expect(!handwork.textEdited && !handwork.isEmpty)
    }

    @Test func nothingHandMadeAndNoTranscript() async throws {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        // Only the note is there.
        #expect(try await library.transcriptHandwork(for: id) == nil)
        try await library.saveTranscript(Self.old, for: id)
        #expect(try await library.transcriptHandwork(for: id)?.isEmpty == true)
        try FileManager.default.removeItem(at: files[files.file("transcriptPath")])
        #expect(try await library.transcriptHandwork(for: id) == nil)
        await #expect(throws: LibraryError.notFound(RecordingID("x"))) { try await library.transcriptHandwork(for: RecordingID("x")) }
    }

    @Test func editedText() async throws {
        let files = try await named([])
        try edit(files)
        let handwork = try #require(await files.open().transcriptHandwork(for: id))
        #expect(handwork.textEdited && handwork.speakerNames.isEmpty && !handwork.isEmpty)
        // Other line ends are no other words.
        let name = try files.file("transcriptPath")
        try files.write(files.text(name).replacingOccurrences(of: "Hello there.", with: "Hello.").replacingOccurrences(of: "\n", with: "\r\n"), to: name)
        #expect(try await files.open().transcriptHandwork(for: id)?.isEmpty == true)
    }

    @Test func aDesktopTranscriptWithNames() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        // It has no hash, so nothing is said about its text.
        let handwork = try #require(await files.open().transcriptHandwork(for: Self.desktopID))
        #expect(handwork.speakerNames == ["Zoë <host>"] && !handwork.textEdited)
    }

    @Test func everyChangeGivesAnotherStamp() async throws {
        let files = try await named([])
        func stamp() async throws -> String { try #require(await files.open().transcriptHandwork(for: id)).stamp }
        var stamps = [try await stamp()]
        #expect(try await stamp() == stamps[0])
        try files.name([("Speaker 1", "Robin")])
        stamps.append(try await stamp())
        try files.name([("Speaker 1", "Robyn")])
        stamps.append(try await stamp())
        try files.name([("Speaker 2", "Robyn")])
        stamps.append(try await stamp())
        try edit(files)
        stamps.append(try await stamp())
        #expect(Set(stamps).count == stamps.count)
        // A title is no part of it.
        try await files.open().rename(id, to: "Other")
        #expect(try await stamp() == stamps.last)
    }

    @Test func aTranscriptThatCannotBeReadIsNotReplaced() async throws {
        let files = try await named()
        let name = try files.file("transcriptPath")
        chmod(files[name].path, 0)
        let before = try files.names()
        await #expect(throws: LibraryError.self) { try await files.open().transcriptHandwork(for: id) }
        await #expect(throws: LibraryError.self) { try await files.open().saveTranscript(Self.new(), for: id) }
        chmod(files[name].path, 0o600)
        #expect(try files.names() == before)
        #expect(try await files.open().transcript(for: id)?.segments.first?.speaker == "Sara")
    }

    // MARK: Saving

    enum Answer: CaseIterable { case none, stale, staleKeep }

    @Test(arguments: Answer.allCases) func withoutAnAnswerForItNothingIsWritten(_ answer: Answer) async throws {
        let files = try await named()
        let library = files.open()
        let stamp = try #require(await library.transcriptHandwork(for: id)).stamp
        try files.name([("Speaker 1", "Robyn"), ("Speaker 2", "Sara")])
        let (list, names) = (try files.text("meetings.json"), try files.names())
        let given: ReplacementAnswer? = switch answer {
        case .none: nil
        case .stale: ReplacementAnswer(choice: .replace, stamp: stamp)
        case .staleKeep: ReplacementAnswer(choice: .keepAlongside, stamp: stamp)
        }
        // Also when nothing could be written: the refusal comes first.
        files.failures.refuse { _ in true }
        await #expect(throws: LibraryError.replacementNotAnswered(id)) { try await library.saveTranscript(Self.new(), for: id, replacing: given) }
        if answer == .none {
            await #expect(throws: LibraryError.replacementNotAnswered(id)) { try await library.saveTranscript(Self.new(), for: id) }
        }
        #expect(try files.text("meetings.json") == list)
        #expect(try files.names() == names)
    }

    @Test func replacing() async throws {
        let files = try await named()
        let library = files.open()
        let old = [try files.file("transcriptPath"), try files.file("captionsPath")]
        try await library.save(Self.new(), for: id, choosing: .replace)
        #expect(try await library.transcript(for: id)?.segments.map(\.speaker) == ["Speaker 1"])
        #expect(try await library.transcriptVersions(for: id).isEmpty)
        #expect(try files.rows()[0]["mobileTranscriptVersions"] == nil)
        #expect(!old.contains(where: files.exists))
        #expect(try files.transcriptFiles().count == 2)
        #expect(try files.notes().isEmpty)
    }

    @Test func keepingTheOldOne() async throws {
        let files = try await named()
        let library = files.open()
        let before = try files.rows()[0]
        files.time.now = TestLibrary.clock + 7200
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)

        // One current transcript, without the old names.
        #expect(try await library.transcript(for: id)?.segments.map(\.speaker) == ["Speaker 1"])
        #expect(try await library.transcriptHandwork(for: id)?.isEmpty == true)
        let row = try files.rows()[0]
        #expect(row["ai"]?.objectValue?["diarization"] == nil)
        #expect(try await library.recording(id)?.engineRun?.engineLabel == "Apple Speech")

        let version = try #require(await library.transcriptVersions(for: id).first)
        #expect(try await library.transcriptVersions(for: id).count == 1)
        #expect(version.engineRun == run && version.keptAt == files.time.now)
        #expect(version.speakerNames == ["Sara", "Robin"] && !version.textEdited && version.isReadable)
        let old = try await library.transcript(for: id, version: version.id)
        #expect(old.segments.map(\.speaker) == ["Sara", "Robin", "Sara"])
        #expect(old.segments.map(\.start) == [0, 3, 5] && old.segments[0].end == 2.5)
        #expect(old.engineRun == run && old.language == "de" && old.duration == 65)

        // The entry is what the row said, word for word, and nothing it did not say.
        let entry = try #require(files.versions().first)
        for key in RecordMapping.transcriptKeys { #expect(entry[key] == before[key], "\(key)") }
        #expect(entry["ai"]?.objectValue?.keys == ["diarization"])
        #expect(entry["ai"]?.objectValue?["diarization"] == before["ai"]?.objectValue?["diarization"])
        #expect(Set(entry.keys).isSubset(of: Set(RecordMapping.transcriptKeys + ["id", "keptAt", "ai"])))
        // The ordinary pair of the desktop's names, where it was.
        for key in ["transcriptPath", "captionsPath"] { #expect(files.exists(try #require(RecordMapping.fileName(entry, key)))) }
        #expect(try files.transcriptFiles().count == 4)
    }

    /// Asked for or not, "keep" keeps. A note is no transcript.
    @Test func keepingWithoutHandMadeThings() async throws {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        let answer = ReplacementAnswer(choice: .keepAlongside, stamp: "any")
        try await library.saveTranscript(Self.old, for: id, replacing: answer)
        #expect(try await library.transcriptVersions(for: id).isEmpty)
        #expect(!files.exists("meeting_\(id).md"))
        try await library.saveTranscript(Self.new(), for: id, replacing: answer)
        #expect(try await library.transcriptVersions(for: id).map(\.engineRun) == [run])
    }

    @Test func severalVersions() async throws {
        let files = try await named()
        let library = files.open()
        for number in 1...3 {
            files.time.now = TestLibrary.clock + Double(number)
            try await library.save(Self.new("Take \(number)."), for: id, choosing: .keepAlongside)
            try files.name([("Speaker 1", "Name \(number)")])
        }
        let versions = try await library.transcriptVersions(for: id)
        #expect(versions.map(\.speakerNames) == [["Name 2"], ["Name 1"], ["Sara", "Robin"]])
        #expect(Set(versions.map(\.id)).count == 3)
        #expect(versions.map(\.keptAt) == versions.map(\.keptAt).sorted(by: >))
        for (version, text) in zip(versions, ["Take 2.", "Take 1.", "Hello."]) {
            #expect(try await library.transcript(for: id, version: version.id).segments.first?.text == text)
        }
        // Neither a later replacement nor a start removes a file of theirs.
        try await library.save(Self.new("Last."), for: id, choosing: .replace)
        #expect(try await library.transcript(for: id)?.segments.map(\.text) == ["Last."])
        let next = files.open()
        #expect(try await next.start().problems.isEmpty)
        #expect(try await next.transcriptVersions(for: id) == versions)
        #expect(try files.transcriptFiles().count == 8)
    }

    @Test func aDesktopTranscriptKeepsItsFilesAndTheRowItsKeys() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let id = Self.desktopID
        try files.write("""
            {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(desktopTranscript))",
             "engine": "faster-whisper", "timingPrecision": "segment",
             "cues": [{"startMs": 120, "endMs": 5500, "speaker": "Speaker 1", "text": "We agreed."}]}
            """, to: "meeting_\(id).captions.json")
        let (before, names) = (try files.rows()[0], try files.names())
        let library = files.open()
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        for name in names { #expect(files.exists(name), "\(name)") }
        let row = try files.rows()[0]
        for key in ["futureField", "transcriptionRequest", "speakerNames", "tags"] { #expect(row[key] == before[key]) }
        #expect(row["ai"]?.objectValue?["summary"] == before["ai"]?.objectValue?["summary"])
        let version = try #require(await library.transcriptVersions(for: id).first)
        #expect(version.engineRun.engineLabel == "Diarization-guided Parakeet v3" && version.engineRun.actualCompute == "cuda")
        #expect(try await library.transcript(for: id, version: version.id).segments
            == [TranscriptSegment(start: 0.12, end: 5.5, text: "We agreed.", speaker: "Zoë <host>")])
        // Written again word for word, whatever else changes.
        let entry = try files.versions()[0]
        try await library.rename(id, to: "Other")
        #expect(try files.versions() == [entry])

        // Gone with its own files, and only those.
        try await library.deleteTranscriptVersion(version.id, for: id)
        for suffix in ["md", "captions.json", "speakers.json"] { #expect(!files.exists("meeting_\(id).\(suffix)"), "\(suffix)") }
        for suffix in ["opus", "summary.json", "summary.md"] { #expect(files.exists("meeting_\(id).\(suffix)"), "\(suffix)") }
    }

    /// An early record names no timing file. The unnumbered one belongs to its transcript all the same.
    @Test func theUnsaidTimingFileStaysWithItsVersion() async throws {
        let files = try await named()
        var row = try files.rows()[0]
        try FileManager.default.moveItem(at: files[files.file("captionsPath")], to: files["meeting_\(id).captions.json"])
        row["captionsPath"] = nil
        try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        let library = files.open()
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        try await library.saveTranscript(Self.new("Third."), for: id)
        let version = try #require(await library.transcriptVersions(for: id).first)
        #expect(try await library.transcript(for: id, version: version.id).segments[0].end == 2.5)
        #expect(try files.versions()[0]["captionsPath"] == nil)
        try await library.deleteTranscriptVersion(version.id, for: id)
        #expect(!files.exists("meeting_\(id).captions.json"))
        #expect(try files.transcriptFiles().count == 2)
    }

    /// Audio that carries the name of an older transcript would share that file.
    @Test func audioWithTheNameOfAnOlderTranscriptIsNotAdded() async throws {
        let files = try await named()
        var row = try files.rows()[0]
        try FileManager.default.moveItem(at: files[files.file("transcriptPath")], to: files["talk.md"])
        row["transcriptPath"] = .string("/x/talk.md")
        try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        try await files.open().save(Self.new(), for: id, choosing: .keepAlongside)
        try TestLibrary.audio.write(to: files["talk.opus"])
        #expect(try await files.open().recordings().count == 1)
    }

    // MARK: Search

    @Test func searchFindsOnlyTheCurrentOne() async throws {
        let files = try await named()
        let library = files.open()
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        #expect(try await library.search("Hello").hits.isEmpty)
        #expect(try await library.search("words").hits.count == 1)
    }

    // MARK: Export

    @Test func exportInEveryFormat() async throws {
        let files = try await named()
        let library = files.open()
        try await library.rename(id, to: "Talk")
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        let version = try #require(await library.transcriptVersions(for: id).first).id
        for format in TranscriptExportFormat.allCases {
            let current = try await library.exportTranscript(id, as: format)
            let url = try await library.exportTranscript(id, version: version, as: format)
            #expect(current.lastPathComponent == "Talk.\(format.fileExtension)")
            #expect(url.lastPathComponent == "Talk (Parakeet v3 2026-12-25).\(format.fileExtension)")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.contains("Hello.") && text.contains("Sara") && text.contains("Robin") && !text.contains("Speaker 1"))
            #expect(try String(contentsOf: current, encoding: .utf8).contains("New words."))
            #expect(try await library.exportTranscript(id, version: version, as: format).lastPathComponent
                == "Talk (Parakeet v3 2026-12-25) 2.\(format.fileExtension)")
            #expect(try String(contentsOf: url, encoding: .utf8) == text)
            if format == .plainText {
                let shown = try await library.transcript(for: id, version: version).segments
                let copied = try await library.plainTranscript(id, version: version)
                #expect(!shown.isEmpty && shown.allSatisfy { copied.contains($0.text) && copied.contains($0.speaker ?? "") })
            }
        }
        let long = TranscriptExport.fileBaseName(title: String(repeating: "会", count: 200), detail: "Parakeet: v3 2026-12-25")
        #expect(long.hasSuffix(" (Parakeet v3 2026-12-25)") && long.utf8.count <= 200)
        #expect(TranscriptExport.fileBaseName(title: "///", detail: "a/b") == "transcript (a b)")
    }

    // MARK: Deleting one

    @Test func deletingOne() async throws {
        let files = try await named()
        let library = files.open()
        try await library.save(Self.new("Second."), for: id, choosing: .keepAlongside)
        try await library.save(Self.new("Third."), for: id, choosing: .keepAlongside)
        let versions = try await library.transcriptVersions(for: id)
        // Its file is gone. It is listed, and can go.
        try FileManager.default.removeItem(at: files[try #require(RecordMapping.fileName(files.versions()[0], "transcriptPath"))])
        #expect(try await library.transcriptVersions(for: id).map(\.isReadable) == [true, false])
        #expect(try await library.transcriptVersions(for: id)[1].speakerNames == ["Robin", "Sara"])
        await #expect(throws: LibraryError.versionNotFound(id, versions[1].id)) { try await library.transcript(for: id, version: versions[1].id) }
        await #expect(throws: LibraryError.versionNotFound(id, versions[1].id)) {
            try await library.exportTranscript(id, version: versions[1].id, as: .markdown)
        }
        try await library.deleteTranscriptVersion(versions[1].id, for: id)
        #expect(try await library.transcriptVersions(for: id) == [versions[0]])
        #expect(try files.transcriptFiles().count == 4)
        await #expect(throws: LibraryError.versionNotFound(id, versions[1].id)) { try await library.deleteTranscriptVersion(versions[1].id, for: id) }

        // A disk that refuses changes nothing.
        let (list, names) = (try files.rows(), try files.names())
        for refused in ["meetings.json", TranscriptFilesNote.fileName(recordingID: id.rawValue)] {
            files.failures.refuse { $0 == refused }
            await #expect(throws: LibraryError.self) { try await library.deleteTranscriptVersion(versions[0].id, for: id) }
            #expect(try files.rows() == list && files.names() == names)
        }
        files.failures.refuse { _ in false }
        try await library.deleteTranscriptVersion(versions[0].id, for: id)
        #expect(try files.rows()[0]["mobileTranscriptVersions"] == nil)
        #expect(try files.transcriptFiles().count == 2)
        #expect(try await library.transcript(for: id)?.segments.map(\.text) == ["Third."])
    }

    /// Two rows of a repaired library can name one file.
    @Test func aFileAnotherRecordingUsesStays() async throws {
        let files = try await named()
        let library = files.open()
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        var rows = try files.rows()
        let shared = try #require(RecordMapping.fileName(files.versions()[0], "transcriptPath"))
        rows.append(JSONObject([("id", .string("other")), ("audioPath", .string("/x/other.opus")), ("transcriptPath", .string("/y/\(shared)"))]))
        try LibraryContents.serialize(rows).write(to: files["meetings.json"])
        try await library.deleteTranscriptVersion(try #require(await library.transcriptVersions(for: id).first).id, for: id)
        #expect(files.exists(shared))
        #expect(try files.transcriptFiles().count == 3)
    }

    // MARK: Recently Deleted

    @Test(arguments: [false, true]) func versionsGoAndComeWithTheirRecording(underANewID: Bool) async throws {
        let files = try await named()
        let library = files.open()
        try await library.save(Self.new("Second."), for: id, choosing: .keepAlongside)
        try files.name([("Speaker 1", "Kim")])
        try await library.save(Self.new("Third."), for: id, choosing: .keepAlongside)
        let versions = try await library.transcriptVersions(for: id)
        let inFolder = try files.transcriptFiles()
        try await library.delete(id)
        #expect(try files.transcriptFiles().isEmpty)
        let token = try #require(await library.recentlyDeleted().first?.id)
        #expect(try await library.recentlyDeletedUnreadableCount() == 0)
        if underANewID {
            var taken = try files.capture("other")
            taken.startedAt = TestLibrary.clock
            var row = RecordMapping(naming: DesktopNaming(timeZone: { TestLibrary.zone })).row(for: taken, id: id.rawValue, audioPath: "/x/meeting_\(id).opus", notePath: "/x/none.md")
            row["title"] = .string("Newer")
            try TestLibrary.audio.dropLast().write(to: files["meeting_\(id).opus"])
            try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        }
        let next = files.open()
        let restored = try await next.restore(token)
        #expect((restored == id) != underANewID)
        #expect(try await files.open().transcriptVersions(for: restored) == versions)
        for (version, text) in zip(versions, ["Second.", "Hello."]) {
            #expect(try await next.transcript(for: restored, version: version.id).segments.first?.text == text)
            // With its timings, not only the whole seconds of the Markdown.
            _ = try await next.exportTranscript(restored, version: version.id, as: .srt)
        }
        #expect(try files.transcriptFiles().count == inFolder.count)
        if !underANewID { #expect(try files.transcriptFiles() == inFolder) }
        try await next.deleteTranscriptVersion(versions[1].id, for: restored)
        #expect(try files.transcriptFiles().count == inFolder.count - 2)
        #expect(try await next.attention().items.filter { if case .filesKeptInDoubt = $0 { true } else { false } }.isEmpty)
    }

    @Test func theOwnedFilesIncludeThoseOfVersions() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.save(Self.new(), for: Self.desktopID, choosing: .keepAlongside)
        // A name that says nothing of the recording: only the entry does.
        var row = try files.rows()[0]
        var version = try files.versions()[0]
        try files.write("old words", to: "elsewhere.md")
        version["transcriptPath"] = .string("/x/elsewhere.md")
        row["mobileTranscriptVersions"] = .array([.object(version)])
        #expect(try await library.ownedFiles(of: row, others: []).contains("elsewhere.md"))
        #expect(try await !library.ownedFiles(of: row, others: [row]).contains("elsewhere.md"))
    }

    // MARK: The request

    @Test func theAnswerIsStoredWithTheRequest() async throws {
        let files = try await named()
        for choice in [ReplacedTranscriptChoice.keepAlongside, .replace] {
            let request = TranscriptionRequest(engine: .appleSpeech, language: "de", replacement: ReplacementAnswer(choice: choice, stamp: "sha256:1"))
            try await files.open().markTranscriptionPending(id, request: request)
            #expect(try await files.open().recording(id)?.transcriptionRequest == request)
        }
        let plain = TranscriptionRequest(engine: .appleSpeech, language: nil)
        try await files.open().markTranscriptionPending(id, request: plain)
        #expect(try files.rows()[0]["mobileTranscriptionRequest"]?.objectValue?.keys == ["engine", "language"])
        #expect(try await files.open().recording(id)?.transcriptionRequest == plain)
        // While it waits, the names stay with the old transcript.
        #expect(try await files.open().transcriptHandwork(for: id)?.speakerNames == ["Sara", "Robin"])
    }

    // MARK: Crashes

    static let saveSteps: [LibraryStep] = [.transcriptFilesNoted, .transcriptWritten, .metadataSaved, .transcriptFilesDropped]

    @Test(arguments: saveSteps, [ReplacedTranscriptChoice.keepAlongside, .replace])
    func aCrashDuringASaveLeavesOneOrTheOther(_ step: LibraryStep, _ choice: ReplacedTranscriptChoice) async throws {
        let files = try await named()
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await files.open().save(Self.new(), for: id, choosing: choice) }
        files.failures.cut(at: nil)

        let isSaved = [.metadataSaved, .transcriptFilesDropped].contains(step)
        let next = files.open()
        _ = try await next.start()
        let current = try #require(await next.transcript(for: id))
        let versions = try await next.transcriptVersions(for: id)
        #expect(current.segments.map(\.speaker) == (isSaved ? ["Speaker 1"] : ["Sara", "Robin", "Sara"]))
        #expect(versions.count == (isSaved && choice == .keepAlongside ? 1 : 0))
        for version in versions {
            #expect(try await next.transcript(for: id, version: version.id).segments.map(\.speaker) == ["Sara", "Robin", "Sara"])
        }
        // No file is left that no record names.
        #expect(try files.transcriptFiles().count == 2 * (1 + versions.count))
        #expect(try files.notes().isEmpty)
    }

    @Test(arguments: [LibraryStep.transcriptFilesNoted, .metadataSaved, .transcriptFilesDropped], [false, true])
    func aCrashDuringADeleteLeavesTheVersionOrNothingOfIt(_ step: LibraryStep, desktop: Bool) async throws {
        let files: TestLibrary
        let id = desktop ? Self.desktopID : self.id
        if desktop {
            files = try TestLibrary()
            try files.seedDesktop()
        } else {
            files = try await named()
        }
        try await files.open().save(Self.new(), for: id, choosing: .keepAlongside)
        let version = try #require(await files.open().transcriptVersions(for: id).first)
        let before = try files.names()
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await files.open().deleteTranscriptVersion(version.id, for: id) }
        files.failures.cut(at: nil)
        let next = files.open()
        _ = try await next.start()
        if step == .transcriptFilesNoted {
            #expect(try await next.transcriptVersions(for: id) == [version])
            _ = try await next.transcript(for: id, version: version.id)
            #expect(try files.names() == before)
        } else {
            #expect(try await next.transcriptVersions(for: id).isEmpty)
            #expect(try files.names { $0.hasSuffix(".md") && $0.contains("transcript-") }.count == 1)
            for suffix in ["md", "captions.json", "speakers.json"] { #expect(!files.exists("meeting_\(id).\(suffix)")) }
        }
        #expect(try files.notes().isEmpty)
        #expect(try await next.transcript(for: id)?.segments.map(\.text) == ["New words."])
    }

    /// The save reported a failure, and yet its list is the one on disk.
    @Test func aSaveInDoubtNeverLosesTheOldOne() async throws {
        let files = try await named()
        files.failures.failFlush(of: "meetings.json")
        await #expect(throws: LibraryError.self) { try await files.open().save(Self.new(), for: id, choosing: .keepAlongside) }
        files.failures.failFlush(of: nil)
        let next = files.open()
        #expect(try await next.transcript(for: id)?.segments.map(\.text) == ["New words."])
        #expect(try await next.transcriptVersions(for: id).map(\.speakerNames) == [["Sara", "Robin"]])
        #expect(try files.transcriptFiles().count == 4)
        #expect(try files.notes().isEmpty)
    }

    /// A list that lost its rows cannot say what is unused.
    @Test(arguments: ["", "[]", "[{\"id\": 1}]"]) func aLostListRemovesNoTranscript(_ list: String) async throws {
        let files = try await named()
        files.failures.cut(at: .transcriptWritten)
        await #expect(throws: PowerCut.self) { try await files.open().save(Self.new(), for: id, choosing: .replace) }
        files.failures.cut(at: nil)
        let transcripts = try files.transcriptFiles()
        try files.write(list, to: "meetings.json")
        for _ in 0..<2 { _ = try await files.open().start() }
        #expect(try Set(files.transcriptFiles()).isSuperset(of: transcripts))
        #expect(try files.notes().isEmpty)
    }
}
