import Foundation

// The library as the rest of the app sees it. AVLibrary implements
// `RecordingLibrary` on top of the desktop's file formats (`meetings.json`,
// `meeting_<id>.*`, Markdown transcripts, caption timing files). Fields the
// mobile app does not know are kept as they are when a record is rewritten.

/// The saved state of a recording's transcript, as on desktop: `pending`,
/// `completed` or `failed`. Live progress (running, paused, waiting for a model)
/// is not stored here: ask the transcription queue.
public enum TranscriptionStatus: Hashable, Codable, Sendable {
    /// Waiting to be transcribed.
    case pending
    case completed
    /// `code` is stable (for example `AUDIO_ONLY_NOT_TRANSCRIBED`); `message` is
    /// for the user.
    case failed(code: String, message: String?)

    /// The desktop's code for "Record audio only".
    public static let audioOnlyCode = "AUDIO_ONLY_NOT_TRANSCRIBED"
}

public struct Recording: Hashable, Identifiable, Codable, Sendable {
    public var id: RecordingID
    public var title: String
    /// Local time of the start of the recording.
    public var date: Date
    public var duration: TimeInterval
    public var audioOnly: Bool
    /// Set when the recording ended without the user pressing Stop.
    public var endReason: CaptureEndReason?
    public var gaps: [CaptureGap]
    public var markers: [TimeInterval]
    public var inputName: String?
    /// Set when the audio was taken from a file. Such a recording has no microphone, gaps,
    /// markers or end reason.
    public var importedFrom: ImportSourceKind?
    public var transcription: TranscriptionStatus
    /// What made the saved transcript. `nil` without a transcript.
    public var engineRun: EngineRun?
    /// The engine asked for and not yet run (kept for retry and recovery).
    public var transcriptionRequest: TranscriptionRequest?
    /// One of the desktop's canonical tags (`meeting`, `lecture`, …) or `nil`.
    public var tag: String?
    public var audioByteCount: Int64?

    public init(
        id: RecordingID,
        title: String,
        date: Date,
        duration: TimeInterval,
        audioOnly: Bool = false,
        endReason: CaptureEndReason? = nil,
        gaps: [CaptureGap] = [],
        markers: [TimeInterval] = [],
        inputName: String? = nil,
        importedFrom: ImportSourceKind? = nil,
        transcription: TranscriptionStatus = .pending,
        engineRun: EngineRun? = nil,
        transcriptionRequest: TranscriptionRequest? = nil,
        tag: String? = nil,
        audioByteCount: Int64? = nil
    ) {
        self.id = id
        self.title = title
        self.date = date
        self.duration = duration
        self.audioOnly = audioOnly
        self.endReason = endReason
        self.gaps = gaps
        self.markers = markers
        self.inputName = inputName
        self.importedFrom = importedFrom
        self.transcription = transcription
        self.engineRun = engineRun
        self.transcriptionRequest = transcriptionRequest
        self.tag = tag
        self.audioByteCount = audioByteCount
    }
}

public enum LibraryChange: Hashable, Sendable {
    case added(RecordingID)
    case updated(RecordingID)
    /// The recording left the list: it was moved to Recently Deleted.
    case deleted(RecordingID)
    /// What Recently Deleted holds has changed: read it again.
    case recentlyDeletedChanged
    /// The whole list should be read again (first load, repair of a damaged file).
    case reloaded
}

public struct SearchHit: Hashable, Identifiable, Sendable {
    public var recordingID: RecordingID
    /// Start of the matching transcript line; `nil` for a title match.
    public var position: TimeInterval?
    /// The matching line or title, plain text.
    public var snippet: String

    /// With the words: several lines can start at one position, because a transcript
    /// without a timing file has whole seconds only.
    public var id: String { "\(recordingID.rawValue)@\(position.map { String($0) } ?? "title") \(snippet)" }

    public init(recordingID: RecordingID, position: TimeInterval?, snippet: String) {
        self.recordingID = recordingID
        self.position = position
        self.snippet = snippet
    }
}

/// What a search gives.
public struct SearchResult: Hashable, Sendable {
    /// Newest recording first, and the lines of each in time order.
    public var hits: [SearchHit]
    /// There are more matches than these.
    public var leavesOut: Bool

    public init(hits: [SearchHit], leavesOut: Bool = false) {
        self.hits = hits
        self.leavesOut = leavesOut
    }
}

/// One entry of Recently Deleted. It is not a recording ID: after a restore under
/// another name, two entries could once have carried the same recording ID.
public struct DeletedRecordingID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A saved recording the user deleted. It is kept, with all its files, until
/// `removalDate`, and still uses storage until then.
public struct DeletedRecording: Hashable, Identifiable, Sendable {
    public var id: DeletedRecordingID
    /// The recording as it was when it was deleted.
    public var recording: Recording
    public var deletedAt: Date
    /// `deletedAt` plus `RecentlyDeleted.keepingTime`.
    public var removalDate: Date
    /// Past its date. It is removed by the next check that comes at least
    /// `RecentlyDeleted.graceTime` after the first one that found it so.
    public var isDue: Bool
    /// All files of the recording together.
    public var byteCount: Int64

    public init(id: DeletedRecordingID, recording: Recording, deletedAt: Date, removalDate: Date, isDue: Bool, byteCount: Int64) {
        self.id = id
        self.recording = recording
        self.deletedAt = deletedAt
        self.removalDate = removalDate
        self.isDue = isDue
        self.byteCount = byteCount
    }
}

/// The rules of Recently Deleted that screens and the library share.
public enum RecentlyDeleted {
    public static let keepingDays = 30
    public static let keepingTime: TimeInterval = 30 * 86_400
    /// A recording past its date is removed only by a second check, this long
    /// after the first. A clock that was wrong for a moment destroys nothing.
    public static let graceTime: TimeInterval = 86_400

    /// Whole days until removal, rounded up, never below 0 and never above
    /// `keepingDays`. 0 means due.
    public static func daysLeft(until removalDate: Date, now: Date) -> Int {
        let seconds = removalDate.timeIntervalSince(now)
        guard seconds > 0 else { return 0 }
        return min(keepingDays, Int((seconds / 86_400).rounded(.up)))
    }
}

public enum LibraryError: Error, Hashable, Sendable {
    case notFound(RecordingID)
    /// The entry is no longer in Recently Deleted.
    case notInRecentlyDeleted(DeletedRecordingID)
    /// The library file is damaged. A byte-exact copy was kept before any rewrite.
    case damaged(String)
    case writeFailed(String)
    case audioMissing(RecordingID)
    case invalidTitle
    /// The recording's transcript carries hand-made things and no answer was
    /// given for exactly that transcript. Nothing was changed.
    case replacementNotAnswered(RecordingID)
    /// The older transcript is no longer kept.
    case versionNotFound(RecordingID, TranscriptVersionID)
}

public enum TranscriptExportFormat: String, CaseIterable, Codable, Sendable {
    case markdown
    case plainText
    case srt
    case vtt

    public var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .plainText: "txt"
        case .srt: "srt"
        case .vtt: "vtt"
        }
    }
}

/// Recently Deleted as one look at its folder found it.
public struct RecentlyDeletedSummary: Hashable, Sendable {
    /// As `recentlyDeleted()` gives them: most recently deleted first.
    public var entries: [DeletedRecording]
    /// As `unreadableRecentlyDeleted()` gives them. Their number is what
    /// `recentlyDeletedUnreadableCount()` answers.
    public var unreadable: [UnreadableDeletedEntry]
    /// As `recentlyDeletedByteCount()` answers. `nil` when it could not be measured.
    public var byteCount: Int64?

    /// What the way into Recently Deleted shows: every entry, readable or not.
    public var count: Int { entries.count + unreadable.count }

    public init(entries: [DeletedRecording], unreadable: [UnreadableDeletedEntry], byteCount: Int64?) {
        self.entries = entries
        self.unreadable = unreadable
        self.byteCount = byteCount
    }
}

public protocol RecordingLibrary: FinishedCaptureSink {
    /// Newest first.
    func recordings() async throws -> [Recording]
    func recording(_ id: RecordingID) async throws -> Recording?

    /// The listed recording that was saved from this capture session, or `nil`.
    /// Only reads: unlike `recordingID(forCapture:)` it settles and completes
    /// nothing, and it does not build the whole list to find one row.
    func recording(savedFrom sessionID: CaptureSessionID) async throws -> Recording?

    /// A new stream for each caller. The first value is always `.reloaded`, and every change
    /// after the call follows. Whoever reads everything once it has subscribed drops the first
    /// value, which would only make it read all of it again.
    func changes() async -> AsyncStream<LibraryChange>

    /// Changes the title in metadata. Never renames files.
    func rename(_ id: RecordingID, to title: String) async throws

    /// Moves the recording, its audio, transcript and every sidecar out of the
    /// library into Recently Deleted. All of it or nothing, also across a crash.
    /// From then on the recording is not listed, found by search, exported or
    /// transcribed. Nothing is removed for good here. Sends `.deleted` and
    /// `.recentlyDeletedChanged`.
    ///
    /// This is not Discard: a capture that was discarded while recording was
    /// never saved and never comes here.
    func delete(_ id: RecordingID) async throws

    // MARK: Recently Deleted

    /// Most recently deleted first. Without those that `recentlyDeletedUnreadableCount` counts.
    func recentlyDeleted() async throws -> [DeletedRecording]

    /// How many deleted recordings are kept and cannot be read right now. While that is
    /// so they are never removed by time or with `deletePermanently`, only one by one
    /// with `removeUnreadableDeleted`. Recently Deleted is empty only when this is 0 too.
    func recentlyDeletedUnreadableCount() async throws -> Int

    /// Puts the recording and all its files back as they were, and returns its
    /// ID. The ID is another one only when a newer recording has taken the old
    /// one. All of it or nothing. Sends `.added` and `.recentlyDeletedChanged`.
    @discardableResult
    func restore(_ id: DeletedRecordingID) async throws -> RecordingID

    /// Removes one entry for good. It cannot be undone. All of it or nothing:
    /// once this returns, or after a crash past its one decisive step, nothing
    /// of the recording is left or comes back.
    func deletePermanently(_ id: DeletedRecordingID) async throws

    /// Removes these entries for good, each one all or nothing. Tries them all
    /// and throws afterwards when some could not be removed. One that is already
    /// gone is no failure. Pass exactly the entries the user was asked about.
    func deletePermanently(_ ids: [DeletedRecordingID]) async throws

    /// The entries `recentlyDeletedUnreadableCount` counts, one by one.
    func unreadableRecentlyDeleted() async throws -> [UnreadableDeletedEntry]

    /// "Remove anyway": removes for good one entry that cannot be read. The app
    /// cannot tell what it holds, and it cannot be undone.
    ///
    /// Removes only that entry's own folder: never a file in the recordings folder,
    /// and nothing that a listed recording or a readable entry still uses. All or
    /// nothing across a crash, like `deletePermanently`. Throws
    /// `notInRecentlyDeleted` when the entry is gone or can be read by now: a
    /// readable entry is removed with `deletePermanently`, never with this. Throws
    /// `writeFailed` when the entry holds a file that a listed recording is missing, and
    /// while it cannot be looked at.
    func removeUnreadableDeleted(_ id: DeletedRecordingID) async throws

    /// Removes for good what is past its time, by the rules at `RecentlyDeleted`.
    /// Called at launch and when History opens. Returns how many were removed.
    @discardableResult
    func purgeExpiredRecentlyDeleted() async throws -> Int

    /// The storage Recently Deleted holds, in bytes.
    func recentlyDeletedByteCount() async throws -> Int64

    /// Everything a screen shows about Recently Deleted, from one look at its
    /// folder: the same answers as `recentlyDeleted`, `unreadableRecentlyDeleted`
    /// and `recentlyDeletedByteCount` give one by one.
    func recentlyDeletedSummary() async throws -> RecentlyDeletedSummary

    func setTag(_ tag: String?, for id: RecordingID) async throws

    /// The audio file of a recording, inside the private library.
    func audioURL(for id: RecordingID) async throws -> URL

    /// The saved transcript with its timings. `nil` when there is none.
    func transcript(for id: RecordingID) async throws -> Transcript?

    /// Saves a finished transcript (Markdown and caption timings written to
    /// temporary files, synced, renamed; then one atomic metadata write) and
    /// marks the recording `completed`. The previous transcript stays readable
    /// until that write has succeeded.
    func saveTranscript(_ transcript: Transcript, for id: RecordingID) async throws

    // MARK: Transcribing again

    /// What is hand-made on the current transcript and a new one cannot keep.
    /// `nil` without a transcript. A value whose `isEmpty` is true means there is a
    /// transcript and nothing to ask about.
    func transcriptHandwork(for id: RecordingID) async throws -> TranscriptHandwork?

    /// `saveTranscript`, with the user's answer about the transcript it replaces.
    ///
    /// When the current transcript carries hand-made things, the answer must be
    /// there and carry the stamp of that transcript as it is now; otherwise this
    /// throws `replacementNotAnswered` and changes nothing. With `.keepAlongside`
    /// the old transcript, its timings and its speaker data become an older
    /// version in the same one metadata write that makes the new one current; none
    /// of its files is removed. With `.replace`, and without hand-made things, the
    /// old transcript is removed as before. The new transcript never gets the old
    /// speaker names.
    func saveTranscript(_ transcript: Transcript, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws

    /// The older transcripts that were kept, most recently kept first.
    func transcriptVersions(for id: RecordingID) async throws -> [TranscriptVersion]

    /// How many those are, without reading their files.
    func transcriptVersionCount(for id: RecordingID) async throws -> Int

    /// An older transcript with its timings and its own speaker names.
    func transcript(for id: RecordingID, version: TranscriptVersionID) async throws -> Transcript

    /// `exportTranscript` for an older transcript, with its own speaker names.
    func exportTranscript(_ id: RecordingID, version: TranscriptVersionID, as format: TranscriptExportFormat) async throws -> URL

    /// Removes one older transcript for good: its entry in one metadata write,
    /// then its files that nothing else uses. It is not moved to Recently Deleted.
    /// The current transcript cannot be removed with this. Sends `.updated`.
    func deleteTranscriptVersion(_ version: TranscriptVersionID, for id: RecordingID) async throws

    /// Keeps what a recording without a transcript is to be asked for, and changes nothing else.
    func keepTranscriptionRequest(_ request: TranscriptionRequest, for id: RecordingID) async throws

    /// Marks the recording `pending` with the engine asked for.
    func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) async throws

    /// Marks the recording `failed`. Audio and any earlier transcript stay.
    func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) async throws

    /// Titles and transcript lines. Of a very common word only the first lines, and the result says so.
    func search(_ query: String) async throws -> SearchResult

    /// Writes the transcript in `format` into the Exports folder (visible in
    /// the Files app) and returns the file, for the share sheet.
    func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) async throws -> URL

    /// The transcript as plain text with the names of its speakers, or that of an older
    /// one. Writes no file.
    func plainTranscript(_ id: RecordingID, version: TranscriptVersionID?) async throws -> String

    /// What the library holds that is not an ordinary listed recording, for "Needs
    /// attention". Never throws: a library that cannot be read is itself a finding.
    func attention() async -> LibraryAttention
}

/// Stand-ins while the library and its doubles learn about older transcripts.
/// `FileRecordingLibrary` implements every one of these itself.
public extension RecordingLibrary {
    func keepTranscriptionRequest(_ request: TranscriptionRequest, for id: RecordingID) async throws {}

    func recording(savedFrom sessionID: CaptureSessionID) async throws -> Recording? { nil }

    func recentlyDeletedSummary() async throws -> RecentlyDeletedSummary {
        RecentlyDeletedSummary(
            entries: try await recentlyDeleted(),
            unreadable: try await unreadableRecentlyDeleted(),
            byteCount: try? await recentlyDeletedByteCount()
        )
    }

    func plainTranscript(_ id: RecordingID, version: TranscriptVersionID?) async throws -> String { throw LibraryError.notFound(id) }

    func transcriptHandwork(for id: RecordingID) async throws -> TranscriptHandwork? { nil }

    func saveTranscript(_ transcript: Transcript, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws {
        try await saveTranscript(transcript, for: id)
    }

    func transcriptVersions(for id: RecordingID) async throws -> [TranscriptVersion] { [] }
    func transcriptVersionCount(for id: RecordingID) async throws -> Int { try await transcriptVersions(for: id).count }

    func transcript(for id: RecordingID, version: TranscriptVersionID) async throws -> Transcript {
        throw LibraryError.versionNotFound(id, version)
    }

    func exportTranscript(_ id: RecordingID, version: TranscriptVersionID, as format: TranscriptExportFormat) async throws -> URL {
        throw LibraryError.versionNotFound(id, version)
    }

    func deleteTranscriptVersion(_ version: TranscriptVersionID, for id: RecordingID) async throws {
        throw LibraryError.versionNotFound(id, version)
    }
}
