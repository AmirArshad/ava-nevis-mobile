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
    /// Where the files are, for what cannot be settled in the app.
    var place: String?
    /// The services' own words, unchanged.
    var technical: [String] = []
    var actions: [AttentionAction] = []
}

/// Every sentence of "Needs attention". Kept together for the copy pass.
///
/// The rules behind them: say what is lost, unsaved or permanent as it is, say "not
/// known" where that is the truth, and offer nothing that is not possible.
enum AttentionWording {
    // MARK: - Captures

    static func entry(for capture: KeptCapture, device: String) -> AttentionEntry {
        var entry: AttentionEntry
        switch capture.condition {
        case .cutOff:
            entry = AttentionEntry(
                title: String(localized: "A recording that was cut off before it was saved"), facts: "",
                reason: capture.canRecover
                    ? String(localized: "It is not in History yet. Recover saves its audio as a recording that ended early.")
                    : String(localized: "It is not in History, and it cannot be recovered right now.")
            )
        case .saveFailed:
            entry = AttentionEntry(
                title: String(localized: "A recording that was stopped but could not be saved"), facts: "",
                reason: capture.canRecover
                    ? String(localized: "It is not in History yet. Recover tries to save it again.")
                    : String(localized: "It is not in History, and it cannot be recovered right now.")
            )
        case .unreadable:
            entry = AttentionEntry(
                title: String(localized: "A recording that cannot be read right now"), facts: "",
                reason: String(localized: "AvaNevis cannot tell whether its audio can be recovered. Nothing can be done to repair it in the app now."),
                place: place(capture.location, device: device)
            )
        case .noAudioFound:
            entry = AttentionEntry(
                title: String(localized: "A damaged recording without audio"), facts: "",
                reason: String(localized: "Its record is damaged and no audio was found in it. There is nothing to recover.")
            )
        case .newerVersion:
            entry = AttentionEntry(
                title: String(localized: "A recording made by a newer version of AvaNevis"), facts: "",
                reason: String(localized: "This version cannot read it. Update AvaNevis to recover it.")
            )
        case .libraryUnavailable:
            entry = AttentionEntry(
                title: String(localized: "A recording that may already be saved"), facts: "",
                reason: String(localized: "AvaNevis could not check the library, so it is not offered as unsaved. It cannot be deleted until the library can be read."),
                place: capture.canExportRawAudio ? nil : place(capture.location, device: device)
            )
        }
        entry.facts = facts(of: capture)
        if capture.deletion == .libraryUnavailable, capture.condition != .libraryUnavailable {
            entry.reason += " " + String(localized: "It cannot be deleted until the library can be read, because it may already be saved.")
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

    static func entry(for finding: LibraryFinding, in library: LibraryAttention, device: String) -> AttentionEntry {
        entry(for: finding.item, in: library, device: device)
    }

    /// The one place that must know every kind of finding.
    private static func entry(for item: LibraryAttentionItem, in library: LibraryAttention, device: String) -> AttentionEntry {
        switch item {
        case .libraryUnreadable(let reason):
            AttentionEntry(
                title: String(localized: "The library cannot be read right now"),
                facts: String(localized: "No recording is listed"),
                reason: String(localized: "Your recordings are not shown while this lasts. AvaNevis removes nothing meanwhile."),
                technical: [reason], actions: [.checkAgain]
            )
        case .listDamaged(let problem, let backup?, let kept):
            AttentionEntry(
                title: String(localized: "The list of recordings was damaged"),
                facts: recordingsKept(kept),
                reason: String(localized: "An exact copy of the damaged file was kept: \(backup). Nothing more can be done with it in the app."),
                place: place(library.recordingsLocation, device: device), technical: [problem]
            )
        case .listDamaged(let problem, nil, let kept):
            AttentionEntry(
                title: String(localized: "The list of recordings is damaged"),
                facts: recordingsKept(kept),
                reason: String(localized: "No copy of the damaged file has been kept yet. AvaNevis makes one before it changes the list. If that fails, new recordings cannot be saved; they stay here as captures."),
                tone: .error, place: place(library.recordingsLocation, device: device), technical: [problem], actions: [.checkAgain]
            )
        case .audioMissing(let recording):
            AttentionEntry(
                title: String(localized: "“\(recording.title)” has no complete audio file"),
                facts: line([date(recording.date), RecordWording.length(recording.duration)]),
                reason: recording.transcription == .completed || recording.engineRun != nil
                    ? String(localized: "It is in History, but its audio file is missing or incomplete. It is listed with a transcript.")
                    : String(localized: "It is in History, but its audio file is missing or incomplete. It has no transcript."),
                actions: [.open(recording.id), .deleteRecording(recording)]
            )
        case .filesKeptInDoubt(let count, let bytes):
            AttentionEntry(
                title: String(localized: "Files that match no recording"),
                facts: line([files(count), size(bytes)]),
                reason: String(localized: "AvaNevis could not tell whether they belong to a recording, or could not add them to History, so it keeps them. Nothing can be done with them in the app."),
                place: place(library.recordingsLocation, device: device)
            )
        case .earlierDamagedLists(let count, let bytes):
            AttentionEntry(
                title: String(localized: "Copies of earlier damaged lists of recordings"),
                facts: line([files(count), size(bytes)]),
                reason: String(localized: "AvaNevis made them at earlier launches and does not need them. Nothing needs to be done."),
                tone: .neutral, place: place(library.recordingsLocation, device: device)
            )
        case .unreadableDeletedRecordings(let entries):
            // The model hands them over one by one.
            entry(for: entries.first ?? UnreadableDeletedEntry(id: DeletedRecordingID("")))
        case .unfinishedWork(let texts):
            AttentionEntry(
                title: String(localized: "Work that could not be finished"),
                facts: tasks(texts.count),
                reason: String(localized: "It is from an earlier launch or from Recently Deleted. AvaNevis tries again the next time it starts. Nothing can be done in the app now."),
                technical: texts
            )
        }
    }

    /// The same in History and on the Recently Deleted screen.
    static func entry(for unreadable: UnreadableDeletedEntry) -> AttentionEntry {
        var facts = [unreadable.byteCount.map(size) ?? String(localized: "Size not known")]
        // Not the date of a recording, so it says what it is the date of.
        if let changed = unreadable.lastChanged { facts.append(String(localized: "folder last changed \(date(changed))")) }
        return AttentionEntry(
            title: String(localized: "A deleted recording that AvaNevis cannot read"),
            facts: line(facts),
            reason: String(localized: "It is kept in Recently Deleted, uses storage and is not removed after \(RecentlyDeleted.keepingDays) days."),
            actions: [.removeUnreadable(unreadable)]
        )
    }

    private static func recordingsKept(_ count: Int) -> String { String(localized: "\(count) recordings were kept") }
    private static func files(_ count: Int) -> String { String(localized: "\(count) files") }
    private static func tasks(_ count: Int) -> String { String(localized: "\(count) unfinished tasks") }

    static func imported(_ count: Int) -> String {
        String(localized: "\(count) audio files that no recording listed were added to History.")
    }

    // MARK: - Notices

    /// Why it is gone. Never names what it is about, see `subject(of:)`.
    static func text(for notice: AttentionNotice) -> String {
        switch notice.outcome {
        case .recovered(let recording):
            recording.endReason == .stopped
                ? String(localized: "Recovered. It is in History now.")
                : String(localized: "Recovered. It is in History now, marked as ended early.")
        case .deleted: String(localized: "Deleted for good.")
        case .alreadySaved:
            notice.nothingWasDeleted
                ? String(localized: "Nothing was deleted. Already saved: this capture is in History as a recording.")
                : String(localized: "Already saved: this capture is in History as a recording.")
        case .recordingDeleted: String(localized: "Its recording was deleted earlier, so the capture was removed.")
        case .empty: String(localized: "It held no audio and was removed.")
        case .libraryReadable: String(localized: "The library can be read again.")
        case .audioIsBack: String(localized: "The audio file is back.")
        case .movedToRecentlyDeleted: String(localized: "Moved to Recently Deleted.")
        case .entryRemoved: String(localized: "Removed for good.")
        case .entryReadable:
            notice.nothingWasDeleted
                ? String(localized: "Nothing was removed. It can be read again and is listed in Recently Deleted.")
                : String(localized: "It can be read again and is listed in Recently Deleted.")
        case .entryGone:
            notice.nothingWasDeleted
                ? String(localized: "Nothing was removed now. It was no longer in Recently Deleted.")
                : String(localized: "It is no longer in Recently Deleted.")
        case .unexplained: String(localized: "No longer needs attention. AvaNevis does not know why.")
        }
    }

    static func tone(of notice: AttentionNotice) -> StatusLine.Tone {
        switch notice.outcome {
        case .recovered, .alreadySaved, .libraryReadable, .audioIsBack, .entryReadable: .success
        case .deleted, .recordingDeleted, .empty, .movedToRecentlyDeleted, .entryRemoved, .entryGone, .unexplained: .neutral
        }
    }

    /// What the notice is about, as it was last shown.
    static func subject(of notice: AttentionNotice, in library: LibraryAttention, device: String) -> String {
        switch notice.subject {
        case .capture(let capture): line([entry(for: capture, device: device).title, facts(of: capture)])
        case .library(let finding):
            { line([$0.title, $0.facts]) }(entry(for: finding, in: library, device: device))
        }
    }

    // MARK: - Deleting a capture for good

    /// Says what is lost. The button that follows is final.
    static func deleteMessage(for capture: KeptCapture, device: String) -> String {
        let what = if capture.condition == .noAudioFound {
            String(localized: "No audio was found in it. What is left of it will be deleted from this \(device).")
        } else if let duration = capture.audioDuration {
            String(localized: "Its audio (\(RecordWording.length(duration))) will be deleted from this \(device).")
        } else {
            String(localized: "Everything in it will be deleted from this \(device). How much audio it holds is not known.")
        }
        return what + " " + String(localized: "It is not moved to Recently Deleted and cannot be recovered.")
    }

    /// Blunt on purpose: nobody can say what is lost.
    static func removeMessage(for entry: UnreadableDeletedEntry, device: String) -> String {
        let what = if let bytes = entry.byteCount {
            String(localized: "Removing it deletes everything in it (\(size(bytes))) from this \(device).")
        } else {
            String(localized: "Removing it deletes everything in it from this \(device). Its size is not known.")
        }
        return String(localized: "AvaNevis cannot read this entry, so it cannot tell which recording it holds.")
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
            detail = String(localized: "Audio was found in this capture, so it can be recovered now. Decide again.")
        } else if now.deletion != .allowed {
            detail = String(localized: "This capture may already be saved, and AvaNevis could not check the library. It cannot be deleted until the library can be read.")
        } else if now.condition != asked.condition || now.audioDuration != asked.audioDuration {
            detail = String(localized: "This capture has changed since you were asked. Look at it again first.")
        } else {
            return nil
        }
        return RecordWording.Message(title: String(localized: "Nothing was deleted"), detail: detail)
    }

    /// Another window or the recorder itself is working on it.
    static func inUse(deleting: Bool) -> RecordWording.Message {
        RecordWording.Message(
            title: deleting ? String(localized: "Nothing was deleted") : String(localized: "Nothing was recovered"),
            detail: String(localized: "This capture is in use right now. Try again in a moment.")
        )
    }

    // MARK: - Raw audio

    static func message(for error: RawAudioExportError) -> String {
        switch error {
        case .notFound: String(localized: "This capture is no longer here. It was saved or deleted meanwhile.")
        case .inUse: String(localized: "This capture is in use right now. Try again in a moment.")
        case .noReadableAudio: String(localized: "No audio could be read from this capture, so there is no file to save.")
        case .storageFull(let needed): String(localized: "There is not enough free storage. The file needs \(size(needed)).")
        case .tooLong: String(localized: "This capture holds more audio than one WAV file can hold.")
        case .failed(let detail): String(localized: "The file could not be written. \(detail)")
        }
    }

    static func unreadableParts(_ count: Int) -> String {
        String(localized: "\(count) parts could not be read completely. They are missing from the file or cut short.")
    }

    /// An export holds only what could be read from the raw pieces. `nil` when that is
    /// all the row speaks of, to the second.
    static func shorter(_ export: RawAudioExport, than capture: KeptCapture) -> String? {
        guard let whole = capture.audioDuration, export.duration <= whole - 1 else { return nil }
        return String(localized: "This file holds less than the \(RecordWording.length(whole)) shown for this capture.")
    }

    // MARK: - Parts

    private static func place(_ folder: String, device: String) -> String {
        String(localized: "The files are in AvaNevis’s private storage on this \(device), in the folder \(folder). The Files app does not show it.")
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
    private static func date(_ date: Date) -> String { date.formatted(.dateTime.month().day().year().hour().minute()) }
    /// The space before the dot does not break, so no line starts with one.
    static func line(_ facts: [String]) -> String { facts.joined(separator: "\u{00A0}· ") }
}
