import Foundation

// What is on disk and is not an ordinary listed recording: History shows it under
// "Needs attention". The recorder answers for capture folders, the library for its
// own folders. Both answer with facts only; the wording belongs to the screens.
//
// Rules for both sides:
// - An action is offered only when it is real right now. Asking again can give
//   another answer: the device was unlocked, the library can be read again.
// - Nothing is removed by a guess. See `KeptCapture.Deletion`.
// - Nothing leaves these lists silently. See `SettledCapture`.

// MARK: - Captures (answered by the recorder)

/// A capture folder that is neither being recorded nor settled: its audio was never
/// saved, or something is wrong with it. Kept until the user decides.
public struct KeptCapture: Hashable, Identifiable, Sendable {
    public enum Condition: String, Hashable, Codable, Sendable {
        /// The recording was cut off (crash, forced quit, dead battery). Its audio can
        /// be saved as a recording that ended early.
        case cutOff
        /// The recording was ended properly and saving it to the library failed.
        /// Its audio can be saved.
        case saveFailed
        /// The folder or a file in it cannot be read now.
        case unreadable
        /// The record of the capture is damaged and no raw audio was found.
        case noAudioFound
        /// Written by a newer version of the app.
        case newerVersion
        /// The capture may already be a recording, and the library could not be asked.
        /// Until it can, the capture is neither offered as unsaved nor removed.
        case libraryUnavailable
    }

    /// Whether the user may delete the capture for good, and if not, why not.
    public enum Deletion: String, Hashable, Codable, Sendable {
        /// `discardRecoverable` looks again and still refuses when the audio of a capture
        /// that was last shown as `unreadable` or `noAudioFound` can be read by then.
        case allowed
        /// The library could not be asked whether it has this recording. Deleting the
        /// capture would also remove an unfinished copy in the library: a guess.
        case libraryUnavailable
    }

    public var id: CaptureSessionID
    public var condition: Condition
    /// The start that `recoverableCaptures()` shows and that recovery saves. When the record
    /// of the capture is lost, this is the date its folder was made. `nil` when not known.
    public var startedAt: Date?
    /// What `recover` would save: the same as `recoverableDuration` in
    /// `recoverableCaptures()`. An export can hold less, because it is made from the raw
    /// pieces only and leaves out what it cannot open; `RawAudioExport.duration` says how
    /// much it has. `nil` when not known.
    public var audioDuration: TimeInterval?
    /// Everything in the capture folder. `nil` when it could not be measured.
    public var byteCount: Int64?
    /// `nil` when the capture does not say.
    public var audioOnly: Bool?
    /// `recover` would save it as a recording.
    public var canRecover: Bool
    /// There are raw pieces with audio, and at least one can be opened now, so that
    /// `exportRawAudio` can write a playable file.
    public var canExportRawAudio: Bool
    public var deletion: Deletion
    /// Where the folder is, below the app's private storage, for example
    /// `captures/<id>.capture`. Never an absolute path.
    public var location: String

    public init(
        id: CaptureSessionID,
        condition: Condition,
        startedAt: Date? = nil,
        audioDuration: TimeInterval? = nil,
        byteCount: Int64? = nil,
        audioOnly: Bool? = nil,
        canRecover: Bool = false,
        canExportRawAudio: Bool = false,
        deletion: Deletion = .allowed,
        location: String
    ) {
        self.id = id
        self.condition = condition
        self.startedAt = startedAt
        self.audioDuration = audioDuration
        self.byteCount = byteCount
        self.audioOnly = audioOnly
        self.canRecover = canRecover
        self.canExportRawAudio = canExportRawAudio
        self.deletion = deletion
        self.location = location
    }
}

/// A kept capture that left `Recorder.keptCaptures()`, and why. The recorder remembers
/// these for the life of the process, so that a row never just disappears.
public struct SettledCapture: Hashable, Identifiable, Sendable {
    public enum Outcome: Hashable, Sendable {
        /// The library has it as this recording. It is in History.
        case saved(RecordingID)
        /// It was saved earlier and the user deleted that recording. It is in Recently
        /// Deleted or was removed from there.
        case recordingDeleted
        /// The user discarded it. It is gone for good.
        case discarded
        /// It held no audio and was removed.
        case empty
    }

    public var id: CaptureSessionID
    public var outcome: Outcome

    public init(id: CaptureSessionID, outcome: Outcome) {
        self.id = id
        self.outcome = outcome
    }
}

public struct KeptCaptures: Hashable, Sendable {
    /// Oldest first; captures without a start time last.
    public var captures: [KeptCapture]
    /// Every capture that was in `captures` in an earlier answer of this process, or
    /// was recovered or discarded through this recorder, and is settled now.
    public var settled: [SettledCapture]

    public init(captures: [KeptCapture] = [], settled: [SettledCapture] = []) {
        self.captures = captures
        self.settled = settled
    }
}

/// A playable copy of a capture's raw audio, outside the capture.
public struct RawAudioExport: Hashable, Sendable {
    public var file: URL
    public var duration: TimeInterval
    public var byteCount: Int64
    /// Raw pieces that could not be read, or that are gone. The copy does not have them,
    /// or not all of them.
    public var unreadablePieces: Int

    public init(file: URL, duration: TimeInterval, byteCount: Int64, unreadablePieces: Int = 0) {
        self.file = file
        self.duration = duration
        self.byteCount = byteCount
        self.unreadablePieces = unreadablePieces
    }
}

public enum RawAudioExportError: Error, Hashable, Sendable {
    /// The capture is gone, or was saved or discarded meanwhile.
    case notFound
    /// It is being recorded, recovered, discarded or exported right now.
    case inUse
    /// No raw audio could be read.
    case noReadableAudio
    /// Not enough free storage for the copy. `needed` is the size of the copy.
    case storageFull(needed: Int64)
    /// More audio than the file format can hold.
    case tooLong
    case failed(String)
}

// MARK: - The library's own findings (answered by the library)

/// One entry of Recently Deleted whose record cannot be read, so that the app
/// cannot tell which recording it holds.
public struct UnreadableDeletedEntry: Hashable, Identifiable, Sendable {
    public var id: DeletedRecordingID
    /// Everything in the entry's own folder. `nil` when it could not be measured.
    public var byteCount: Int64?
    /// When the entry's folder was last changed. `nil` when not known. It is not
    /// the date of a recording.
    public var lastChanged: Date?

    public init(id: DeletedRecordingID, byteCount: Int64? = nil, lastChanged: Date? = nil) {
        self.id = id
        self.byteCount = byteCount
        self.lastChanged = lastChanged
    }
}

public enum LibraryAttentionItem: Hashable, Identifiable, Sendable {
    /// The library cannot be read at all right now. No recording is listed, and
    /// nothing is removed while this lasts.
    case libraryUnreadable(reason: String)
    /// The list of recordings (`meetings.json`) was damaged. Its sound entries are
    /// kept. `backupName` is the byte-exact copy of the damaged file in the
    /// recordings folder. `nil` means that there is no copy: it could not be written, or
    /// the damage is new and nothing has used the library since. The damaged file is
    /// then left alone, and nothing is saved before its copy is on disk.
    case listDamaged(problem: String, backupName: String?, recordingsKept: Int)
    /// A listed recording whose audio file is gone, empty, or not complete: it has
    /// another size than when it was saved.
    case audioMissing(Recording)
    /// Files in the recordings folder that belong to no listed recording, to no kept
    /// capture and to nothing in Recently Deleted, and that are not added as recordings
    /// either: files that were set aside and that no list can account for (the list was
    /// damaged, empty or lost when they were judged), the copy of a capture that is gone,
    /// files of a kind the library does not import, and audio that is never added because
    /// a listed transcript has its name. They are kept.
    case filesKeptInDoubt(count: Int, byteCount: Int64)
    /// Byte-exact copies of damaged lists from earlier starts, in the recordings folder.
    /// The library goes on without them and never removes them. The copy of this
    /// start's damage is not counted: see `listDamaged`.
    case earlierDamagedLists(count: Int, byteCount: Int64)
    /// Entries of Recently Deleted that cannot be read. They are kept and never
    /// removed by time. The user can remove one with
    /// `RecordingLibrary.removeUnreadableDeleted`, after a blunt warning.
    case unreadableDeletedRecordings([UnreadableDeletedEntry])
    /// Work from an earlier run that could not be finished and is tried again at the
    /// next start, and entries of Recently Deleted that miss a file. Each text names one
    /// thing; the texts are technical.
    case unfinishedWork([String])

    public var id: String {
        switch self {
        case .libraryUnreadable: "library-unreadable"
        case .listDamaged: "list-damaged"
        case .audioMissing(let recording): "audio-missing-\(recording.id.rawValue)"
        case .filesKeptInDoubt: "files-in-doubt"
        case .earlierDamagedLists: "earlier-damaged-lists"
        case .unreadableDeletedRecordings: "unreadable-deleted"
        case .unfinishedWork: "unfinished-work"
        }
    }
}

public struct LibraryAttention: Hashable, Sendable {
    public var items: [LibraryAttentionItem]
    /// Recordings added at this start from audio files that no recording listed.
    /// They are ordinary recordings now; this is said once, it needs no action.
    public var importedAtStart: [RecordingID]
    /// The folders these findings are in, below the app's private storage
    /// (`recordings`, `recently-deleted`). Never absolute paths.
    public var recordingsLocation: String
    public var recentlyDeletedLocation: String

    public init(
        items: [LibraryAttentionItem] = [],
        importedAtStart: [RecordingID] = [],
        recordingsLocation: String = "recordings",
        recentlyDeletedLocation: String = "recently-deleted"
    ) {
        self.items = items
        self.importedAtStart = importedAtStart
        self.recordingsLocation = recordingsLocation
        self.recentlyDeletedLocation = recentlyDeletedLocation
    }
}

// MARK: - Until both sides are built
//
// This default lets the app and the test doubles of the library compile until they
// have their own. It is removed at integration.

extension RecordingLibrary {
    public func attention() async -> LibraryAttention { LibraryAttention() }
    public func unreadableRecentlyDeleted() async throws -> [UnreadableDeletedEntry] { [] }
    public func removeUnreadableDeleted(_ id: DeletedRecordingID) async throws {
        throw LibraryError.notInRecentlyDeleted(id)
    }
}
