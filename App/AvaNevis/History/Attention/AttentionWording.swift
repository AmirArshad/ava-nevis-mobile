import AVCore
import Foundation

/// What the user can do with an item under "Needs attention".
enum AttentionAction: Hashable {
    case recover
    case saveRawAudio
    /// For good.
    case deleteCapture
    case open(RecordingID)
    /// The ordinary Delete of History: to Recently Deleted.
    case deleteRecording(Recording)
    /// "Remove anyway", for good.
    case removeUnreadable(UnreadableDeletedEntry)
    case checkAgain
}

/// One item in words, with the actions that are real for it right now.
struct AttentionEntry: Equatable {
    var title: String
    var facts: String
    var reason: String
    var tone = StatusLine.Tone.warning
    /// Behind "Details": the services' own words, and where the files are.
    var details: [String] = []
    var actions: [AttentionAction] = []
}

/// Every sentence of "Needs attention". Kept together for the copy pass.
///
/// The rules behind them: say what is lost, unsaved or permanent as it is, say "not
/// known" where that is the truth, and offer nothing that is not possible.
enum AttentionWording {
    // MARK: - Captures

    static func entry(for capture: KeptCapture) -> AttentionEntry {
        var entry: AttentionEntry
        switch capture.condition {
        case .cutOff:
            entry = AttentionEntry(
                title: String(localized: "Recording cut off before saving"), facts: "",
                reason: capture.canRecover
                    ? String(localized: "Not in the library yet. Recover saves it as a recording that ended early.")
                    : String(localized: "Not in the library. Cannot be recovered right now.")
            )
        case .saveFailed:
            entry = AttentionEntry(
                title: String(localized: "Recording stopped but not saved"), facts: "",
                reason: capture.canRecover
                    ? String(localized: "Not in the library. Recover tries saving again.")
                    : String(localized: "Not in the library. Cannot be recovered right now.")
            )
        case .unreadable:
            entry = AttentionEntry(
                title: String(localized: "Recording that cannot be read right now"), facts: "",
                reason: String(localized: "Its audio may not be recoverable."),
                details: [place(capture.location)]
            )
        case .noAudioFound:
            entry = AttentionEntry(
                title: String(localized: "Damaged recording without audio"), facts: "",
                reason: String(localized: "Nothing can be recovered from it.")
            )
        case .newerVersion:
            entry = AttentionEntry(
                title: String(localized: "Recording from a newer AvaNevis"), facts: "",
                reason: String(localized: "Update AvaNevis to read and recover it.")
            )
        case .libraryUnavailable:
            entry = AttentionEntry(
                title: String(localized: "Recording may already be saved"), facts: "",
                reason: String(localized: "It can’t be deleted until the library is readable."),
                details: capture.canExportRawAudio ? [] : [place(capture.location)]
            )
        }
        if capture.repairs != nil, capture.condition == .cutOff || capture.condition == .saveFailed {
            entry.title = String(localized: "Saved recording with damaged audio")
            entry.reason = capture.canRecover
                ? String(localized: "It is in the library. Recover repairs its audio from this copy.")
                : String(localized: "It is in the library. Its audio cannot be repaired right now.")
        }
        entry.facts = facts(of: capture)
        if capture.deletion == .libraryUnavailable, capture.condition != .libraryUnavailable {
            entry.reason += " " + String(localized: "It may already be saved, so it can’t be deleted yet.")
        }

        if capture.canRecover { entry.actions.append(.recover) }
        if capture.canExportRawAudio { entry.actions.append(.saveRawAudio) }
        if capture.condition == .unreadable || capture.condition == .libraryUnavailable || capture.deletion == .libraryUnavailable {
            entry.actions.append(.checkAgain)
        }
        if capture.deletion == .allowed { entry.actions.append(.deleteCapture) }
        return entry
    }

    /// When it is from and how much it holds. What is not known is said.
    static func facts(of capture: KeptCapture) -> String {
        var facts = [
            capture.startedAt.map(date) ?? String(localized: "Date not known"),
            capture.condition == .noAudioFound
                ? String(localized: "no audio found")
                : capture.audioDuration.map(RecordWording.length) ?? String(localized: "length not known"),
            capture.byteCount.map(size) ?? String(localized: "size not known"),
        ]
        if capture.audioOnly == true { facts.append(String(localized: "audio only")) }
        return line(facts)
    }

    // MARK: - The library's findings

    static func entry(for finding: LibraryFinding, in library: LibraryAttention) -> AttentionEntry {
        entry(for: finding.item, in: library)
    }

    /// The one place that must know every kind of finding.
    private static func entry(for item: LibraryAttentionItem, in library: LibraryAttention) -> AttentionEntry {
        switch item {
        case .libraryUnreadable(let reason):
            AttentionEntry(
                title: String(localized: "The library cannot be read right now"),
                facts: String(localized: "Nothing is removed"),
                reason: String(localized: "Recordings are hidden until it can be read."),
                details: [reason], actions: [.checkAgain]
            )
        case .listDamaged(let problem, let backup?, let kept):
            AttentionEntry(
                title: String(localized: "The list of recordings was damaged"),
                facts: recordingsKept(kept),
                reason: String(localized: "A copy of the damaged file was kept. Nothing more can be done in the app."),
                details: [problem, String(localized: "Copy: \(backup)"), place(library.recordingsLocation)]
            )
        case .listDamaged(let problem, nil, let kept):
            AttentionEntry(
                title: String(localized: "The list of recordings is damaged"),
                facts: recordingsKept(kept),
                reason: String(localized: "New recordings might not save. Unsaved ones stay here to recover."),
                tone: .error,
                details: [problem, String(localized: "The damaged file has no copy yet."), place(library.recordingsLocation)],
                actions: [.checkAgain]
            )
        case .audioMissing(let recording):
            AttentionEntry(
                title: String(localized: "“\(recording.title)” has no complete audio file"),
                facts: line([date(recording.date), RecordWording.length(recording.duration)]),
                reason: recording.transcription == .completed || recording.engineRun != nil
                    ? String(localized: "Its transcript is still in the library.")
                    : String(localized: "It has no transcript."),
                actions: [.open(recording.id), .deleteRecording(recording)]
            )
        case .filesKeptInDoubt(let count, let bytes):
            AttentionEntry(
                title: String(localized: "Files that match no recording"),
                facts: line([files(count), size(bytes)]),
                reason: String(localized: "They couldn’t be added to the library. Nothing can be done in the app."),
                details: [place(library.recordingsLocation)]
            )
        case .earlierDamagedLists(let count, let bytes):
            AttentionEntry(
                title: String(localized: "Earlier damaged recording lists"),
                facts: line([files(count), size(bytes)]),
                reason: String(localized: "No longer needed. Nothing to do."),
                tone: .neutral, details: [place(library.recordingsLocation)]
            )
        case .unreadableDeletedRecordings(let entries):
            // The model hands them over one by one.
            entry(for: entries.first ?? UnreadableDeletedEntry(id: DeletedRecordingID("")))
        case .unfinishedWork(let texts):
            AttentionEntry(
                title: String(localized: "Work that could not be finished"),
                facts: tasks(texts.count),
                reason: String(localized: "Retries on next launch."),
                details: texts
            )
        }
    }

    /// The same in History and on the Recently Deleted screen.
    static func entry(for unreadable: UnreadableDeletedEntry) -> AttentionEntry {
        var facts = [unreadable.byteCount.map(size) ?? String(localized: "Size not known")]
        // Not the date of a recording, so it says what it is the date of.
        if let changed = unreadable.lastChanged { facts.append(String(localized: "last changed \(changed.formatted(date: .abbreviated, time: .omitted))")) }
        return AttentionEntry(
            title: String(localized: "Unreadable deleted recording"),
            facts: line(facts),
            reason: String(localized: "Uses storage until you remove it."),
            actions: [.removeUnreadable(unreadable)]
        )
    }

    private static func recordingsKept(_ count: Int) -> String { String(localized: "\(count) recordings were kept") }
    private static func files(_ count: Int) -> String { String(localized: "\(count) files") }
    private static func tasks(_ count: Int) -> String { String(localized: "\(count) unfinished tasks") }

    static func imported(_ count: Int) -> String {
        String(localized: "\(count) unlisted audio files were added to the library.")
    }

    // MARK: - Notices

    /// Why it is gone. Never names what it is about, see `subject(of:)`.
    static func text(for notice: AttentionNotice) -> String {
        switch notice.outcome {
        case .recovered(let recording):
            recording.endReason == .stopped
                ? String(localized: "Recovered to the library.")
                : String(localized: "Recovered to the library (ended early).")
        case .deleted: String(localized: "Deleted permanently.")
        case .alreadySaved:
            notice.nothingWasDeleted
                ? String(localized: "Not deleted. Already saved in the library.")
                : String(localized: "Already saved in the library.")
        case .recordingDeleted: String(localized: "Removed. Its recording was deleted earlier.")
        case .empty: String(localized: "It held no audio and was removed.")
        case .libraryReadable: String(localized: "The library can be read again.")
        case .audioIsBack: String(localized: "The audio file is back.")
        case .movedToRecentlyDeleted: String(localized: "Moved to Recently Deleted.")
        case .entryRemoved: String(localized: "Removed permanently.")
        case .entryReadable:
            notice.nothingWasDeleted
                ? String(localized: "Not removed. Readable again in Recently Deleted.")
                : String(localized: "Readable again in Recently Deleted.")
        case .entryGone:
            notice.nothingWasDeleted
                ? String(localized: "Not removed. Already gone from Recently Deleted.")
                : String(localized: "It is no longer in Recently Deleted.")
        case .unexplained: String(localized: "No longer needs attention (reason unknown).")
        }
    }

    static func tone(of notice: AttentionNotice) -> StatusLine.Tone {
        switch notice.outcome {
        case .recovered, .alreadySaved, .libraryReadable, .audioIsBack, .entryReadable: .success
        case .deleted, .recordingDeleted, .empty, .movedToRecentlyDeleted, .entryRemoved, .entryGone, .unexplained: .neutral
        }
    }

    /// What the notice is about, as it was last shown.
    static func subject(of notice: AttentionNotice, in library: LibraryAttention) -> String {
        switch notice.subject {
        case .capture(let capture): line([entry(for: capture).title, facts(of: capture)])
        case .library(let finding):
            { line([$0.title, $0.facts]) }(entry(for: finding, in: library))
        }
    }

    // MARK: - Deleting a capture for good

    /// Says what is lost. The button that follows is final.
    static func deleteMessage(for capture: KeptCapture, device: String) -> String {
        let what = if capture.condition == .noAudioFound {
            String(localized: "No audio found. Remaining data will be deleted from this \(device).")
        } else if let duration = capture.audioDuration {
            String(localized: "Its audio (\(RecordWording.length(duration))) will be deleted from this \(device).")
        } else {
            String(localized: "Deletes everything in this recording from this \(device). Audio length is unknown.")
        }
        return what + " " + String(localized: "Not moved to Recently Deleted. Cannot be recovered.")
    }

    /// Blunt on purpose: nobody can say what is lost.
    static func removeMessage(for entry: UnreadableDeletedEntry, device: String) -> String {
        let what = if let bytes = entry.byteCount {
            String(localized: "Deletes all contents (\(size(bytes))) from this \(device).")
        } else {
            String(localized: "Deletes all contents from this \(device). Size unknown.")
        }
        return String(localized: "Can’t read this entry to see which recording it holds.")
            + " " + what + " " + String(localized: "This cannot be undone.")
    }

    /// The entry is still there.
    static func notRemoved(_ detail: String?) -> RecordWording.Message {
        RecordWording.Message(
            title: String(localized: "Nothing was removed"),
            detail: [String(localized: "The entry is still in Recently Deleted."), detail].compactMap { $0 }.joined(separator: " ")
        )
    }

    /// Why the capture may not be deleted after all, compared with what the question said.
    static func refusal(asked: KeptCapture, now: KeptCapture?) -> RecordWording.Message? {
        guard let now else { return inUse(deleting: true) }
        let detail: String
        if now.canRecover, !asked.canRecover {
            detail = String(localized: "Audio found. This recording can now be recovered. Decide again.")
        } else if now.deletion != .allowed {
            detail = String(localized: "This recording may already be saved. It can’t be deleted until the library is readable.")
        } else if now.condition != asked.condition || now.audioDuration != asked.audioDuration {
            detail = String(localized: "This recording changed. Review it again first.")
        } else {
            return nil
        }
        return RecordWording.Message(title: String(localized: "Nothing was deleted"), detail: detail)
    }

    /// Another window or the recorder itself is working on it.
    static func inUse(deleting: Bool) -> RecordWording.Message {
        RecordWording.Message(
            title: deleting ? String(localized: "Nothing was deleted") : String(localized: "Nothing was recovered"),
            detail: String(localized: "This recording is in use. Try again shortly.")
        )
    }

    // MARK: - Raw audio

    static func message(for error: RawAudioExportError) -> String {
        switch error {
        case .notFound: String(localized: "This recording is gone. It was saved or deleted.")
        case .inUse: String(localized: "This recording is in use. Try again shortly.")
        case .noReadableAudio: String(localized: "No readable audio in this recording to save.")
        case .storageFull(let needed): String(localized: "Not enough storage. Needs \(size(needed)).")
        case .tooLong: String(localized: "This recording is too long for a WAV file.")
        case .failed(let detail): String(localized: "The file could not be written. \(detail)")
        }
    }

    static func unreadableParts(_ count: Int) -> String {
        String(localized: "\(count) parts are missing or cut short.")
    }

    /// An export holds only what could be read from the raw pieces. `nil` when that is
    /// all the row speaks of, to the second.
    static func shorter(_ export: RawAudioExport, than capture: KeptCapture) -> String? {
        guard let whole = capture.audioDuration, export.duration <= whole - 1 else { return nil }
        return String(localized: "File is shorter than the \(RecordWording.length(whole)) shown.")
    }

    // MARK: - Parts

    /// Not a place that the Files app shows.
    private static func place(_ folder: String) -> String {
        String(localized: "Private storage, not in Files: \(folder)")
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
    private static func date(_ date: Date) -> String { date.formatted(.dateTime.month().day().year().hour().minute()) }
    /// The space before the dot does not break, so no line starts with one.
    static func line(_ facts: [String]) -> String { facts.joined(separator: "\u{00A0}· ") }
}
