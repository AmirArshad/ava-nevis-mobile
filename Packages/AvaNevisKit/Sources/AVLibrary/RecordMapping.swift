import AVCore
import Foundation

/// One row of `meetings.json` seen as a `Recording`.
///
/// Fields shared with the desktop:
///
/// | Key | Content |
/// |---|---|
/// | `id`, `title`, `date` | `date` is local time without a zone, `YYYY-MM-DDTHH:MM:SS[.ffffff]` |
/// | `duration`, `durationSeconds` | `"M:SS"` and the number of seconds |
/// | `audioPath`, `transcriptPath`, `captionsPath` | absolute paths; this app reads only the file name in them |
/// | `captionsSourceTranscriptHash` | `sha256:` of the transcript the timings belong to |
/// | `language`, `model` | what made the transcript, else what was asked for (`auto`, `unknown`) |
/// | `transcriptionStatus`, `transcriptionError` | `pending`, `completed`, `failed`; the error text or `AUDIO_ONLY_NOT_TRANSCRIBED` |
/// | `transcriptionEngine`, `transcriptionModelId` | the engine and model that ran |
/// | `transcriptionResult` | `{"schemaVersion": 1, "engine": "unknown", "artifactRevision": null}` for a transcript made here |
/// | `tag` | a canonical tag or `null` |
///
/// `transcriptionResult` says `unknown` because the desktop only accepts its own
/// adapters, model revisions and the devices `cpu`, `cuda` and `mps` there. None
/// is true for a transcript made on a phone. For the same reason
/// `transcriptionDevice` and `transcriptionComputeType` are left out.
///
/// Keys only this app writes today. The desktop keeps keys it does not know. The first four
/// stand for ideas that the desktop could share, so their names are neutral and stay for ever
/// once released. Those with `mobile` in front describe this app's own work:
///
/// | Key | Content |
/// |---|---|
/// | `captureInfo.sessionId` | the capture's ID; makes `commit` idempotent |
/// | `captureInfo.startedAt` | the exact start in UTC |
/// | `captureInfo.audioOnly` | "Record audio only" was chosen at start |
/// | `captureInfo.endReason` | a `CaptureEndReason` |
/// | `captureInfo.gaps` | list of `{position, duration, reason}`, in seconds: time that is **not in the audio**; a duration of 0 means that the length is not known |
/// | `captureInfo.markers` | list of positions in seconds |
/// | `captureInfo.audioBytes` | the size of the audio file at the save; missing in older records |
/// | `captureInfo.audioSha256` | SHA-256 of those bytes, in hexadecimal; missing in older records. The capture goes only while the file still has it |
/// | `captureInfo.inputName`, `.inputPortType` | the microphone |
/// | `importInfo.id` | an `ImportID`, in a recording that was taken from a file; makes its `commit` idempotent. Such a row has no `captureInfo` |
/// | `importInfo.source` | an `ImportSourceKind`: `audio` or `video` |
/// | `importInfo.audioBytes`, `.audioSha256` | as in `captureInfo` |
/// | `transcriptVersions` | older transcripts the user kept, the last one kept at the end. Each is `id`, `keptAt` (UTC) and, word for word and under their own names, what this row said about the transcript while it was the current one: `transcriptKeys` and `ai.diarization` with the speaker names. What the row did not have is left out |
/// | `keptSummaries` | summaries beside the current one, the last one kept at the end: each is, word for word, an `ai.summary` that a summary made here took the place of |
/// | `mobileTranscriptionRequest` | `{engine, language, replacement: {choice, stamp}}`: asked for and not yet run. `replacement` is the user's answer about the transcript it replaces, `choice` a `ReplacedTranscriptChoice`; missing when nobody was asked |
/// | `mobileTranscriptionFailure` | `{code, error}`; valid while `error` equals `transcriptionError` |
/// | `mobileTranscriptionRun` | the engine run: `attemptId`, `engine`, `engineLabel`, `model`, `modelRevision`, `requestedCompute`, `actualCompute`, `deviceModel`, `osVersion`, `appVersion`, `completedAt`, `language`, `duration`; valid while `transcriptPath` names that attempt |
///
/// The caption timing file has one such key, `mobileSegments`: see `CaptionSidecar`. The
/// speakers file has one, `mobile`: see `SpeakersFile`.
struct RecordMapping {
    enum Key {
        static let capture = "captureInfo"
        static let imported = "importInfo"
        static let request = "mobileTranscriptionRequest"
        static let failure = "mobileTranscriptionFailure"
        static let run = "mobileTranscriptionRun"
        static let versions = "transcriptVersions"
        static let keptSummaries = "keptSummaries"
    }

    /// What a row says about its current transcript, besides `ai.diarization`.
    static let transcriptKeys = [
        "transcriptPath", "captionsPath", "captionsSourceTranscriptHash", "language", "detectedLanguage", "languageSource",
        "model", "transcriptionEngine", "transcriptionModelId", "transcriptionResult", "transcriptionDevice",
        "transcriptionComputeType", Key.run,
    ]

    var naming: DesktopNaming

    /// The code for a desktop failure, which has a text but no code.
    static let unknownFailureCode = "TRANSCRIPTION_FAILED"

    // MARK: Reading

    static func id(_ row: JSONObject) -> String { row["id"]?.stringValue ?? "" }

    static func sessionID(_ row: JSONObject) -> String? { row[Key.capture]?.objectValue?["sessionId"]?.stringValue }

    /// What the row was saved from: the capture's session ID, or `CommitIntent.source(of:)`
    /// for an import. `nil` in a row that neither made.
    static func commitSource(_ row: JSONObject) -> String? {
        sessionID(row) ?? row[Key.imported]?.objectValue?["id"]?.stringValue.map { CommitIntent.source(of: ImportID(rawValue: $0)) }
    }

    /// The size the audio had when it was saved, if the record says so.
    static func audioBytes(_ row: JSONObject) -> Int64? {
        (row[Key.capture] ?? row[Key.imported])?.objectValue?["audioBytes"]?.intValue.map(Int64.init)
    }

    /// SHA-256 of the audio when it was saved, if the record says so.
    static func audioSHA256(_ row: JSONObject) -> String? {
        (row[Key.capture] ?? row[Key.imported])?.objectValue?["audioSha256"]?.stringValue
    }

    static func setAudio(bytes: Int64, sha256: String, in row: inout JSONObject) {
        let key = row[Key.capture] == nil ? Key.imported : Key.capture
        guard var origin = row[key]?.objectValue else { return }
        origin["audioBytes"] = .int(Int(bytes))
        origin["audioSha256"] = .string(sha256)
        row[key] = .object(origin)
    }

    /// For a row that was made from its file alone.
    static func setCapture(_ session: String, in row: inout JSONObject) {
        row[Key.capture] = .object(JSONObject([("sessionId", .string(session))]))
    }

    /// Takes over from `fresh`, a row made for other audio of the same recording, what is said
    /// about its length and the places in it.
    static func setTimes(from fresh: JSONObject, in row: inout JSONObject) {
        for key in ["duration", "durationSeconds"] { row[key] = fresh[key] }
        guard let times = fresh[Key.capture]?.objectValue, var origin = row[Key.capture]?.objectValue else { return }
        for key in ["gaps", "markers"] { origin[key] = times[key] }
        row[Key.capture] = .object(origin)
    }

    static func fileName(_ row: JSONObject, _ key: String) -> String? {
        row[key]?.stringValue.flatMap(DesktopNaming.fileName(inPath:))
    }

    static func title(_ row: JSONObject) -> String {
        row["title"]?.stringValue.flatMap { TextRules.trimmed($0).isEmpty ? nil : $0 } ?? "Recording \(id(row))"
    }

    func date(_ row: JSONObject) -> Date {
        row["date"]?.stringValue.flatMap(naming.parse) ?? naming.date(fromID: Self.id(row)) ?? Date(timeIntervalSince1970: 0)
    }

    static func duration(_ row: JSONObject) -> TimeInterval {
        TextRules.seconds(row["durationSeconds"]?.doubleValue ?? row["duration"]?.stringValue.flatMap(TextRules.timestampSeconds) ?? 0)
    }

    static func status(_ row: JSONObject) -> TranscriptionStatus {
        switch TextRules.trimmed(row["transcriptionStatus"]?.stringValue ?? "").lowercased() {
        case "pending": return .pending
        case "failed":
            let error = row["transcriptionError"]?.stringValue
            if error == TranscriptionStatus.audioOnlyCode { return .failed(code: TranscriptionStatus.audioOnlyCode, message: nil) }
            guard let failure = row[Key.failure]?.objectValue, let code = failure["code"]?.stringValue,
                  failure["error"]?.stringValue == error
            else { return .failed(code: unknownFailureCode, message: error) }
            return .failed(code: code, message: error == code ? nil : error)
        // A record without a status is from before there was one. The desktop reads it as completed too.
        default: return .completed
        }
    }

    /// The transcript file of one attempt of this app.
    static func transcriptName(audioName: String, attemptID: String) -> String {
        "\(DesktopNaming.stem(audioName)).transcript-\(attemptID).md"
    }

    static func captionsName(audioName: String, attemptID: String) -> String {
        "\(DesktopNaming.stem(audioName)).transcript-\(attemptID).captions.json"
    }

    /// This app's run, if the transcript the record points at is still its work.
    /// The desktop may have made a newer one and kept our key.
    static func currentRun(_ row: JSONObject) -> JSONObject? {
        guard let run = row[Key.run]?.objectValue, let attempt = run["attemptId"]?.stringValue,
              let audio = fileName(row, "audioPath"),
              fileName(row, "transcriptPath") == transcriptName(audioName: audio, attemptID: attempt)
        else { return nil }
        return run
    }

    func engineRun(_ row: JSONObject, headerLabel: String? = nil, transcriptDate: Date? = nil) -> EngineRun {
        if let run = Self.currentRun(row) {
            func text(_ key: String) -> String? { run[key]?.stringValue }
            return EngineRun(
                engine: EngineID(rawValue: text("engine") ?? "unknown"),
                engineLabel: text("engineLabel") ?? text("engine") ?? "Unknown engine",
                model: text("model") ?? "unknown",
                modelRevision: text("modelRevision"),
                requestedCompute: text("requestedCompute"),
                actualCompute: text("actualCompute"),
                deviceModel: text("deviceModel") ?? "",
                osVersion: text("osVersion") ?? "",
                appVersion: text("appVersion") ?? "",
                completedAt: text("completedAt").flatMap(naming.parse) ?? date(row)
            )
        }
        // Made by the desktop. What it did not store stays empty rather than guessed.
        let result = row["transcriptionResult"]?.objectValue
        let model = row["model"]?.stringValue ?? result?["modelId"]?.stringValue ?? "unknown"
        let engine = row["transcriptionEngine"]?.stringValue ?? result?["engine"]?.stringValue ?? "unknown"
        return EngineRun(
            engine: EngineID(rawValue: engine),
            engineLabel: headerLabel ?? Self.desktopLabel(engine: engine, model: model),
            model: model,
            modelRevision: result?["artifactRevision"]?.stringValue,
            actualCompute: row["transcriptionDevice"]?.stringValue ?? result?["device"]?.stringValue,
            deviceModel: "",
            osVersion: "",
            appVersion: "",
            completedAt: transcriptDate ?? date(row)
        )
    }

    private static func desktopLabel(engine: String, model: String) -> String {
        switch engine {
        case "parakeet": model.hasSuffix("-v2") ? "Parakeet v2" : "Parakeet v3"
        case "whisper": "Whisper \(model)"
        case "qwen3-asr": "Qwen3-ASR" + (model.hasPrefix("qwen3-asr-") ? " " + model.dropFirst(10).uppercased() : "")
        default: model == "unknown" ? "Unknown engine" : model
        }
    }

    /// - Parameter hasTranscript: a finished transcript is there, whatever the status says.
    func recording(_ row: JSONObject, hasTranscript: Bool, audioByteCount: Int64?) -> Recording {
        let capture = row[Key.capture]?.objectValue
        let status = Self.status(row)
        var request: TranscriptionRequest?
        if status != .completed, let stored = row[Key.request]?.objectValue, let engine = stored["engine"]?.stringValue {
            request = TranscriptionRequest(
                engine: EngineID(rawValue: engine), language: stored["language"]?.stringValue,
                replacement: Self.answer(stored["replacement"]?.objectValue)
            )
        }
        var audioOnly = false
        if case .failed(TranscriptionStatus.audioOnlyCode, _) = status { audioOnly = true }
        return Recording(
            id: RecordingID(Self.id(row)),
            title: Self.title(row),
            date: date(row),
            duration: Self.duration(row),
            audioOnly: audioOnly,
            endReason: capture?["endReason"]?.stringValue.flatMap(CaptureEndReason.init(rawValue:)),
            gaps: capture?["gaps"]?.arrayValue?.compactMap { item in
                guard let gap = item.objectValue, let position = gap["position"]?.doubleValue, let length = gap["duration"]?.doubleValue else { return nil }
                return CaptureGap(
                    position: TextRules.seconds(position), duration: TextRules.seconds(length),
                    reason: gap["reason"]?.stringValue.flatMap(CaptureGapReason.init(rawValue:)) ?? .unknown
                )
            } ?? [],
            markers: capture?["markers"]?.arrayValue?.compactMap(\.doubleValue).map(TextRules.seconds) ?? [],
            inputName: capture?["inputName"]?.stringValue,
            importedFrom: row[Key.imported]?.objectValue?["source"]?.stringValue.flatMap(ImportSourceKind.init(rawValue:)),
            transcription: status,
            engineRun: hasTranscript ? engineRun(row) : nil,
            transcriptionRequest: request,
            tag: row["tag"]?.stringValue.flatMap(RecordingTag.normalized),
            audioByteCount: audioByteCount
        )
    }

    private static func answer(_ stored: JSONObject?) -> ReplacementAnswer? {
        guard let choice = stored?["choice"]?.stringValue.flatMap(ReplacedTranscriptChoice.init(rawValue:)),
              let stamp = stored?["stamp"]?.stringValue
        else { return nil }
        return ReplacementAnswer(choice: choice, stamp: stamp)
    }

    // MARK: Older transcripts

    /// The kept versions, the last one kept at the end.
    static func versions(_ row: JSONObject) -> [JSONObject] {
        (row[Key.versions]?.arrayValue ?? []).compactMap(\.objectValue).filter { !id($0).isEmpty }
    }

    /// The current transcript of `row` as a version. Its files are the ones it has already.
    func version(of row: JSONObject, id: String, keptAt: Date) -> JSONObject {
        var version = JSONObject([("id", .string(id)), ("keptAt", .string(naming.isoUTC(keptAt)))])
        for key in Self.transcriptKeys { version[key] = row[key] }
        if let diarization = row["ai"]?.objectValue?["diarization"] {
            version["ai"] = .object(JSONObject([("diarization", diarization)]))
        }
        return version
    }

    static func addVersion(_ version: JSONObject, to row: inout JSONObject) {
        row[Key.versions] = .array((row[Key.versions]?.arrayValue ?? []) + [.object(version)])
    }

    static func removeVersion(_ version: String, from row: inout JSONObject) {
        let left = (row[Key.versions]?.arrayValue ?? []).filter { $0.objectValue.map(id) != version }
        row[Key.versions] = left.isEmpty ? nil : .array(left)
    }

    /// The row as it would be with this version as its transcript, so that all that reads a
    /// row reads a version too. It is never written.
    static func row(_ row: JSONObject, with version: JSONObject) -> JSONObject {
        var result = row
        for key in transcriptKeys + ["ai"] { result[key] = version[key] }
        result[Key.versions] = nil
        return result
    }

    func keptAt(_ version: JSONObject) -> Date? { version["keptAt"]?.stringValue.flatMap(naming.parse) }

    // MARK: Writing

    /// The fields every new record starts with, in the desktop's order.
    func newRow(
        id: String, title: String, date: Date, duration: TimeInterval, audioPath: String, transcriptPath: String,
        language: String, model: String, status: String, error: String?
    ) -> JSONObject {
        JSONObject([
            ("id", .string(id)),
            ("title", .string(title)),
            ("date", .string(naming.isoLocal(date))),
            ("duration", .string(DesktopNaming.durationLabel(duration))),
            ("durationSeconds", .double(duration)),
            ("audioPath", .string(audioPath)),
            ("transcriptPath", .string(transcriptPath)),
            ("language", .string(language)),
            ("model", .string(model)),
            ("transcriptionStatus", .string(status)),
            ("transcriptionError", .optional(error)),
        ])
    }

    /// What a recording made here and an imported one have in common.
    private func savedRow(
        id: String, title: String, date: Date, duration: TimeInterval, audioOnly: Bool, transcription: TranscriptionRequest?,
        audioPath: String, notePath: String
    ) -> JSONObject {
        var row = newRow(
            id: id, title: title, date: date, duration: TextRules.seconds(duration),
            audioPath: audioPath, transcriptPath: notePath,
            language: TranscriptMarkdown.primaryLanguage(audioOnly ? nil : transcription?.language) ?? "auto",
            model: "unknown",
            status: audioOnly ? "failed" : "pending",
            error: audioOnly ? TranscriptionStatus.audioOnlyCode : nil
        )
        // Also for audio only: the language stays with the recording for later.
        if let transcription { row[Key.request] = Self.object(transcription) }
        return row
    }

    func row(for imported: FinishedImport, id: String, audioPath: String, notePath: String) -> JSONObject {
        var row = savedRow(
            id: id, title: Self.importedTitle(imported.title) ?? naming.defaultTitle(for: imported.importedAt),
            date: imported.importedAt, duration: imported.duration, audioOnly: imported.audioOnly,
            transcription: imported.transcription, audioPath: audioPath, notePath: notePath
        )
        row[Key.imported] = .object(JSONObject([
            ("id", .string(imported.id.rawValue)), ("source", .string(imported.kind.rawValue)),
        ]))
        return row
    }

    /// A title in one line without control characters, or `nil` when nothing visible is left.
    static func cleanTitle(_ title: String) -> String? {
        let clean = TextRules.collapsed(String(String.UnicodeScalarView(
            title.unicodeScalars.filter { $0.properties.generalCategory != .control || TextRules.isSpace($0) }
        )))
        return clean.unicodeScalars.contains { $0.properties.generalCategory != .format } ? clean : nil
    }

    /// Nobody can be asked for a shorter one, so it is cut, between two characters.
    private static func importedTitle(_ title: String) -> String? {
        cleanTitle(title).flatMap { cleanTitle(String($0.prefix(FileRecordingLibrary.maximumTitleLength))) }
    }

    func row(for capture: FinishedCapture, id: String, audioPath: String, notePath: String) -> JSONObject {
        var row = savedRow(
            id: id, title: naming.defaultTitle(for: capture.startedAt), date: capture.startedAt, duration: capture.duration,
            audioOnly: capture.audioOnly, transcription: capture.transcription, audioPath: audioPath, notePath: notePath
        )
        // One this version does not know is left out: it must not keep the recording from being saved.
        if let tag = capture.tag.flatMap(RecordingTag.normalized) { row["tag"] = .string(tag) }
        row[Key.capture] = .object(JSONObject([
            ("sessionId", .string(capture.sessionID.rawValue)),
            ("startedAt", .string(naming.isoUTC(capture.startedAt))),
            ("audioOnly", .bool(capture.audioOnly)),
            ("endReason", .string(capture.endReason.rawValue)),
            ("gaps", .array(capture.gaps.map {
                .object(JSONObject([
                    ("position", .double($0.position)), ("duration", .double($0.duration)), ("reason", .string($0.reason.rawValue)),
                ]))
            })),
            ("markers", .array(capture.markers.map(JSONValue.double))),
            ("inputName", .optional(capture.input?.name)),
            ("inputPortType", .optional(capture.input.flatMap { $0.portType.isEmpty ? nil : $0.portType })),
        ]))
        return row
    }

    private static func object(_ request: TranscriptionRequest) -> JSONValue {
        var object = JSONObject([("engine", .string(request.engine.rawValue)), ("language", .optional(request.language))])
        if let answer = request.replacement {
            object["replacement"] = .object(JSONObject([("choice", .string(answer.choice.rawValue)), ("stamp", .string(answer.stamp))]))
        }
        return .object(object)
    }

    static func markPending(_ row: inout JSONObject, request: TranscriptionRequest) {
        row["transcriptionStatus"] = .string("pending")
        row["transcriptionError"] = .null
        row[Key.request] = object(request)
        row[Key.failure] = nil
    }

    static func keep(_ row: inout JSONObject, request: TranscriptionRequest) {
        row[Key.request] = object(request)
    }

    static func markFailed(_ row: inout JSONObject, code: String, message: String?) {
        // The desktop keeps error texts to one line of 300 characters.
        let text = TextRules.prefix(TextRules.collapsed(message ?? ""), scalars: 300)
        let error = text.isEmpty || code == TranscriptionStatus.audioOnlyCode ? code : text
        row["transcriptionStatus"] = .string("failed")
        row["transcriptionError"] = .string(error)
        row[Key.failure] = .object(JSONObject([("code", .string(code)), ("error", .string(error))]))
    }

    static let unknownResult = JSONValue.object(JSONObject([
        ("schemaVersion", .int(1)), ("engine", .string("unknown")), ("artifactRevision", .null),
    ]))

    /// The desktop's engine name where it has one for this engine.
    static func desktopEngine(_ engine: EngineID) -> String { engine == .parakeetV3 ? "parakeet" : engine.rawValue }

    func markCompleted(
        _ row: inout JSONObject, transcript: Transcript, attemptID: String,
        transcriptPath: String, captionsPath: String, transcriptHash: String
    ) {
        let run = transcript.engineRun
        row["transcriptPath"] = .string(transcriptPath)
        row["transcriptionResult"] = Self.unknownResult
        row["transcriptionStatus"] = .string("completed")
        row["transcriptionError"] = .null
        row["language"] = .string(TranscriptMarkdown.primaryLanguage(transcript.language) ?? "auto")
        row["transcriptionEngine"] = .string(Self.desktopEngine(run.engine))
        row["model"] = .string(run.model)
        row["transcriptionModelId"] = .string(run.model)
        row["captionsPath"] = .string(captionsPath)
        row["captionsSourceTranscriptHash"] = .string(transcriptHash)
        // These describe the run that is being replaced.
        for key in ["transcriptionDevice", "transcriptionComputeType", "detectedLanguage", "languageSource",
                    "transcriptionAttemptGuard", Key.request, Key.failure] {
            row[key] = nil
        }
        // Speaker count, names and segment file describe one transcript only. The desktop
        // clears them with every new one too, whether that has speaker labels or not.
        if var ai = row["ai"]?.objectValue {
            ai["diarization"] = nil
            row["ai"] = .object(ai)
        }
        row[Key.run] = .object(JSONObject([
            ("attemptId", .string(attemptID)),
            ("engine", .string(run.engine.rawValue)),
            ("engineLabel", .string(run.engineLabel)),
            ("model", .string(run.model)),
            ("modelRevision", .optional(run.modelRevision)),
            ("requestedCompute", .optional(run.requestedCompute)),
            ("actualCompute", .optional(run.actualCompute)),
            ("deviceModel", .string(run.deviceModel)),
            ("osVersion", .string(run.osVersion)),
            ("appVersion", .string(run.appVersion)),
            ("completedAt", .string(naming.isoUTC(run.completedAt))),
            ("language", .optional(transcript.language)),
            ("duration", .double(transcript.duration)),
        ]))
    }
}
