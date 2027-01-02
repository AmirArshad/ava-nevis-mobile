import AVCore
import Foundation

/// Speakers in the library, kept as the desktop keeps them: the labels stand in the transcript
/// itself and in its timing file, `ai.diarization` of the record holds the names, and
/// `segmentsPath` there names a file that says who speaks when.
///
/// Labels change the text of the transcript, so it gets files of its own like a new transcript,
/// and one metadata write makes them real. An earlier summary is out of date from then on,
/// because it was made from another text.
extension FileRecordingLibrary: SpeakerLibrary {
    // MARK: Reading

    public func speakers(for id: RecordingID) async throws -> RecordingSpeakers? {
        let row = try row(id)
        guard let markdown = transcriptText(row), let handwork = try handwork(row) else { return nil }
        let names = SpeakerNames(record: row)
        let segments = read(row, markdown: markdown).segments
        var labels: [String] = []
        for case let label? in segments.map(\.speaker) where !labels.contains(label) { labels.append(label) }
        let stored = row["ai"]?.objectValue?["diarization"]?.objectValue
        return RecordingSpeakers(
            speakers: labels.map { label in
                RecordingSpeaker(
                    label: label, name: names.name(of: label), sample: Self.sample(of: label, in: segments),
                    canBeNamed: SpeakerNames.key.wholeMatch(in: label) != nil
                )
            },
            lines: segments.map(\.speaker),
            hash: TextRules.transcriptHash(markdown),
            handwork: handwork,
            result: stored.flatMap { stored in
                guard stored["status"]?.stringValue == "completed" else { return nil }
                return RecordingSpeakers.Result(
                    model: stored["model"]?.stringValue ?? "",
                    speakerCount: stored["speakerCount"]?.intValue ?? labels.count,
                    completedAt: stored["completedAt"]?.stringValue.flatMap(naming.parse)
                )
            }
        )
    }

    /// The desktop's choice: the first long stretch, else the longest.
    private static func sample(of label: String, in segments: [TranscriptSegment]) -> ClosedRange<TimeInterval>? {
        let own = segments.filter { $0.speaker == label && $0.end > $0.start }
        let chosen = own.first { $0.end - $0.start >= 5 } ?? own.max { $0.end - $0.start < $1.end - $1.start }
        return chosen.map { $0.start...min($0.end, $0.start + 12) }
    }

    public func speakerSource(for id: RecordingID) async throws -> SpeakerSource? {
        try labelable(id).map { SpeakerSource(audio: $0.audio, hash: TextRules.transcriptHash($0.markdown), phrases: phrases($0.row, $0.markdown)) }
    }

    public func speakerSourceHash(for id: RecordingID) async throws -> String? {
        try labelable(id).map { TextRules.transcriptHash($0.markdown) }
    }

    /// The transcript that a run would work on, after every check there is. It reads no timings.
    private func labelable(_ id: RecordingID) throws -> (row: JSONObject, markdown: String, audio: URL)? {
        let row = try row(id)
        guard let markdown = transcriptText(row) else { return nil }
        try checkIsStaying(row)
        guard canBeLabelled(markdown) else { throw SpeakerSaveError.notLabelable }
        return (row, markdown, try audioURL(for: id))
    }

    /// Only from timings made here: only those have a time for every word.
    private func phrases(_ row: JSONObject, _ markdown: String) -> [Range<TimeInterval>] {
        guard let sidecar = try? Self.captions(captionsData(row), for: markdown), let whole = Self.wholeLines(sidecar) else { return [] }
        return whole.flatMap { SpeakerLabelling.phrases($0) }
    }

    /// The lines as they were before an earlier run split them.
    private static func wholeLines(_ sidecar: CaptionSidecar) -> [SpeakerLabelling.Line]? {
        sidecar.segments.map { segments in
            SpeakerLabelling.joined(segments.enumerated().map {
                SpeakerLabelling.Piece(segment: $1, continues: sidecar.splits[$0] != nil, spaced: sidecar.splits[$0] ?? true)
            }).map { SpeakerLabelling.line($0) }
        }
    }

    /// A transcript that is about to be replaced stays as the user answered about it.
    private func checkIsStaying(_ row: JSONObject) throws(SpeakerSaveError) {
        if RecordMapping.status(row) == .pending, row[RecordMapping.Key.request] != nil { throw .transcriptChanged }
    }

    // MARK: Labels

    /// A transcript with other labels.
    private struct Relabelled {
        var markdown: String
        /// `nil` when there were no timings that belong to the text.
        var captions: Data?
        var labelled: SpeakerLabelling.Labelled
    }

    private func relabelled(_ row: JSONObject, _ markdown: String, turns: [SpeakerTurn]) throws -> Relabelled {
        let data = captionsData(row)
        let sidecar = try? Self.captions(data, for: markdown)
        let lines = TranscriptMarkdown.segments(markdown).map { line in
            var plain = line
            plain.speaker = nil
            return plain
        }
        // Nothing to add and nothing to take off: not a second of a time may change either.
        let hasLabels = TranscriptMarkdown.parse(markdown).contains { $0.speaker != nil }
        func unchanged(_ labelled: SpeakerLabelling.Labelled) -> Relabelled? {
            hasLabels || labelled.speakerCount > 1 ? nil : Relabelled(markdown: markdown, captions: nil, labelled: labelled)
        }
        func letters(_ segments: [TranscriptSegment]) -> [Unicode.Scalar] { segments.flatMap { SpeakerLabelling.letters($0.text) } }

        let labelled: SpeakerLabelling.Labelled
        var captions: Data?
        if var sidecar, let segments = sidecar.segments, letters(segments) == letters(lines), let whole = Self.wholeLines(sidecar) {
            // Made here.
            labelled = SpeakerLabelling.label(whole, with: turns)
            if let unchanged = unchanged(labelled) { return unchanged }
            let pieces = labelled.pieces.map(\.segment)
            sidecar.segments = pieces
            sidecar.splits = Dictionary(uniqueKeysWithValues: labelled.pieces.enumerated().compactMap { $1.continues ? ($0, $1.spaced) : nil })
            (sidecar.cues, sidecar.timingPrecision) = CaptionCueBuilder.cues(
                from: pieces, duration: RecordMapping.currentRun(row)?["duration"]?.doubleValue ?? RecordMapping.duration(row)
            )
            guard let text = text(markdown, pieces) else { throw SpeakerSaveError.notLabelable }
            sidecar.sourceTranscriptHash = TextRules.transcriptHash(text)
            return Relabelled(markdown: text, captions: sidecar.serialized(over: data), labelled: labelled)
        }
        // Made by the desktop. Its timing file keeps everything but the labels.
        let aligned = sidecar.flatMap { SpeakerLabelling.lines(lines, cues: $0.cues) }
        labelled = SpeakerLabelling.label(aligned?.map(\.line) ?? lines.map { SpeakerLabelling.line($0, partsAreWords: false) }, with: turns)
        if let unchanged = unchanged(labelled) { return unchanged }
        guard let text = text(markdown, labelled.pieces.map(\.segment)) else { throw SpeakerSaveError.notLabelable }
        if let sidecar {
            var labels = [String?](repeating: nil, count: sidecar.cues.count)
            if let aligned {
                for (line, parts) in zip(aligned, labelled.parts) {
                    for (offset, index) in line.cues.enumerated() { labels[index] = parts.count == line.cues.count ? parts[offset] : parts.first ?? nil }
                }
            } else if labelled.speakerCount > 1 {
                let voices = SpeakerLabelling.Voices(turns)
                labels = sidecar.cues.map { cue in
                    voices.stretch(CaptionSidecar.seconds(cue.startMs), CaptionSidecar.seconds(cue.endMs)).flatMap { labelled.labels[$0] }
                }
            }
            captions = data.flatMap { CaptionSidecar.relabelled($0, labels, transcriptHash: TextRules.transcriptHash(text)) }
        }
        return Relabelled(markdown: text, captions: captions, labelled: labelled)
    }

    /// The Markdown with these lines, and the proof that every word is where it was.
    private func text(_ markdown: String, _ pieces: [TranscriptSegment]) -> String? {
        let before = TranscriptMarkdown.parse(markdown)
        if before.isEmpty, pieces.isEmpty { return markdown }
        guard let text = TranscriptMarkdown.replacingLines(of: markdown, with: pieces),
              TranscriptMarkdown.parse(text).flatMap({ SpeakerLabelling.letters($0.text) }) == before.flatMap({ SpeakerLabelling.letters($0.text) })
        else { return nil }
        return text
    }

    // MARK: Saving

    public func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws {
        try relabel(id, hash: found.sourceHash, turns: found.turns, made: (found.facts, found.job)) { handwork in
            // The words stay, so only names can be lost.
            guard handwork.speakerNames.isEmpty || answer?.stamp == handwork.stamp else { throw LibraryError.replacementNotAnswered(id) }
            return !handwork.speakerNames.isEmpty && answer?.choice == .keepAlongside
        }
    }

    public func speakersAreSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool { try isMade(row(id), by: job) }

    /// Only the file that the record names counts. The hash of the transcript proves nothing: labels change it.
    private func isMade(_ row: JSONObject, by job: WorkJobID) throws -> Bool {
        guard let name = Self.speakersName(row), folder.info(name) != nil else { return false }
        return SpeakersFile.job(try folder.contents(name)) == job
    }

    public func removeSpeakers(from id: RecordingID, stamp: String) async throws {
        try relabel(id, hash: nil, turns: [], made: nil) { handwork in
            guard handwork.stamp == stamp else { throw SpeakerSaveError.transcriptChanged }
            return false
        }
    }

    /// - Parameter made: how, and by which job. `nil` when nobody looked for speakers and the labels are only taken off.
    /// - Parameter keepsOld: whether the transcript as it was becomes an older version.
    private func relabel(
        _ id: RecordingID, hash: String?, turns: [SpeakerTurn], made: (facts: SpeakerRunFacts, job: WorkJobID)?, keepsOld: (TranscriptHandwork) throws -> Bool
    ) throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        let before = rows[index]
        if let made, (try? isMade(before, by: made.job)) == true { return }
        guard let audioName = RecordMapping.fileName(before, "audioPath") else { throw LibraryError.audioMissing(id) }
        guard let markdown = transcriptText(before), let handwork = try handwork(before) else { throw SpeakerSaveError.transcriptChanged }
        let oldHash = TextRules.transcriptHash(markdown)
        guard hash == nil || hash == oldHash else { throw SpeakerSaveError.transcriptChanged }
        try checkIsStaying(before)
        let keepsOld = try keepsOld(handwork)
        let new = try relabelled(before, markdown, turns: turns)

        let attempt = UUID().uuidString.lowercased()
        var files: [(name: String, data: Data)] = []
        // With one speaker the text is as it was, and so stays the file.
        let newHash = TextRules.transcriptHash(new.markdown)
        if newHash != oldHash {
            let name = RecordMapping.transcriptName(audioName: audioName, attemptID: attempt)
            files.append((name, Data(new.markdown.utf8)))
            rows[index]["transcriptPath"] = .string(folder[name].path)
            if var run = RecordMapping.currentRun(before) {
                run["attemptId"] = .string(attempt)
                rows[index][RecordMapping.Key.run] = .object(run)
            }
            // Timings of another text stay as they are: they tell that the words were changed by hand.
            if let captions = new.captions {
                let name = RecordMapping.captionsName(audioName: audioName, attemptID: attempt)
                files.append((name, captions))
                rows[index]["captionsPath"] = .string(folder[name].path)
                rows[index]["captionsSourceTranscriptHash"] = .string(newHash)
            }
            let asItWas = "sha256:" + TextRules.sha256Hex(Data(markdown.utf8))
            if var result = before["transcriptionResult"]?.objectValue, let made = result["transcriptHash"]?.stringValue,
               made == oldHash || made == asItWas {
                result["transcriptHash"] = .string(newHash)
                rows[index]["transcriptionResult"] = .object(result)
            }
        }

        var ai = before["ai"]?.objectValue ?? JSONObject()
        if let (facts, job) = made {
            let name = SpeakersFile.name(audioName: audioName, attemptID: attempt)
            let completedAt = naming.isoUTC(facts.completedAt)
            files.append((name, SpeakersFile.json(
                new.labelled, turns: turns, facts: facts, job: job, completedAt: completedAt, audioPath: folder[audioName].path, transcriptHash: newHash
            )))
            var stored = ai["diarization"]?.objectValue ?? JSONObject()
            for (key, value) in [
                ("status", .string("completed")), ("model", .string(facts.model)), ("completedAt", .string(completedAt)),
                ("speakerCount", .int(new.labelled.speakerCount)), ("speakerNames", .object(JSONObject())),
                ("segmentsPath", .string(folder[name].path)), ("error", .null),
            ] as [(String, JSONValue)] { stored[key] = value }
            ai["diarization"] = .object(stored)
        } else {
            ai["diarization"] = nil
        }
        rows[index]["ai"] = ai.isEmpty ? nil : .object(ai)
        if keepsOld {
            RecordMapping.addVersion(mapping.version(of: before, id: UUID().uuidString.lowercased(), keptAt: now()), to: &rows[index])
        }

        // Those that are still named are not removed.
        let left = transcriptFiles(before) + [captionsName(before)].compactMap(\.self)
        try change(rows, of: id, what: "The speakers", adding: files.map(\.name), leaving: left) {
            for file in files { try self.folder.write(file.data, to: file.name) }
        }
    }

    // MARK: Names

    public func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) async throws {
        let row = try row(id)
        guard let markdown = transcriptText(row), TextRules.transcriptHash(markdown) == hash else { throw SpeakerSaveError.transcriptChanged }
        guard SpeakerNames.key.wholeMatch(in: label) != nil, read(row, markdown: markdown).segments.contains(where: { $0.speaker == label }) else {
            throw SpeakerSaveError.noSuchSpeaker
        }
        let clean = SpeakerNames.clean(name)
        try update(id) { row in
            var ai = row["ai"]?.objectValue ?? JSONObject()
            var stored = ai["diarization"]?.objectValue ?? JSONObject()
            var names = stored["speakerNames"]?.objectValue ?? JSONObject()
            names[label] = clean.isEmpty || clean == label ? nil : .string(clean)
            guard names != stored["speakerNames"]?.objectValue ?? JSONObject() else { return }
            stored["speakerNames"] = .object(names)
            ai["diarization"] = .object(stored)
            row["ai"] = .object(ai)
        }
    }
}

/// `<recording>.transcript-<attempt>.speakers.json`: the desktop's file, which its summaries
/// read. The key `mobile` is only written here: `device`, `modelRevision`, `requestedCompute`,
/// `requestedSpeakers`, `seconds`, and `job` with the id of the job that found them. What a voice sounds like is in neither.
enum SpeakersFile {
    static func name(audioName: String, attemptID: String) -> String {
        "\(DesktopNaming.stem(audioName)).transcript-\(attemptID).speakers.json"
    }

    static func job(_ data: Data) -> WorkJobID? {
        (try? JSONValue.parse(data))?.value.objectValue?["mobile"]?.objectValue?["job"]?.stringValue.flatMap(UUID.init).map(WorkJobID.init)
    }

    static func json(
        _ labelled: SpeakerLabelling.Labelled, turns: [SpeakerTurn], facts: SpeakerRunFacts, job: WorkJobID, completedAt: String, audioPath: String,
        transcriptHash: String
    ) -> Data {
        func time(_ seconds: TimeInterval) -> JSONValue { .double((TextRules.seconds(seconds) * 1000).rounded() / 1000) }
        let object = JSONObject([
            ("status", .string("completed")),
            ("model", .string(facts.model)),
            ("completedAt", .string(completedAt)),
            ("audioPath", .string(audioPath)),
            ("speakerCount", .int(labelled.speakerCount)),
            ("annotationSource", .string("speaker_diarization")),
            ("device", .string(facts.requestedCompute)),
            // A voice that has no words is nobody in the transcript.
            ("speakerSegments", .array(turns.compactMap { turn in
                labelled.labels[turn.voice].map {
                    .object(JSONObject([("start", time(turn.start)), ("end", time(turn.end)), ("speaker", .string($0))]))
                }
            })),
            ("segments", .array(labelled.pieces.map(\.segment).map { segment in
                .object(JSONObject([
                    ("start", time(segment.start)), ("end", time(segment.end)), ("text", .string(segment.text)),
                    ("speaker", .string(segment.speaker ?? "Unknown")),
                ]))
            })),
            ("sourceTranscriptHash", .string(transcriptHash)),
            ("mobile", .object(JSONObject([
                ("device", .object(JSONObject([
                    ("model", .string(facts.device.model)), ("name", .string(facts.device.name)),
                    ("osVersion", .string(facts.device.osVersion)), ("appVersion", .string(facts.device.appVersion)),
                ]))),
                ("modelRevision", .string(facts.modelRevision)),
                ("requestedCompute", .string(facts.requestedCompute)),
                ("requestedSpeakers", facts.requestedSpeakers.map(JSONValue.int) ?? .null),
                ("seconds", time(facts.seconds)),
                ("job", .string(job.rawValue.uuidString)),
            ]))),
        ])
        return JSONValue.object(object).serialized() + Data("\n".utf8)
    }
}

extension CaptionSidecar {
    /// The bytes of a timing file with other labels on its cues and all else as it was.
    static func relabelled(_ data: Data, _ labels: [String?], transcriptHash: String) -> Data? {
        guard var object = (try? JSONValue.parse(data))?.value.objectValue, let cues = object["cues"]?.arrayValue, cues.count == labels.count else { return nil }
        object["sourceTranscriptHash"] = .string(transcriptHash)
        object["cues"] = .array(zip(cues, labels).map { cue, label in
            guard var item = cue.objectValue else { return cue }
            item["speaker"] = label.map(JSONValue.string)
            return .object(item)
        })
        return JSONValue.object(object).serialized() + Data("\n".utf8)
    }
}
