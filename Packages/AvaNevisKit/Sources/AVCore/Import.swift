import Foundation

// Importing an audio or video file, as the rest of the app sees it. AVImport
// implements `MediaImporter`; AVLibrary implements `FinishedImportSink`.
//
// The sound is taken out of the file and written as the app's usual 48 kHz mono
// `.opus` into a folder of its own, `AppDirectories.importStaging`. The library
// then saves it as crash-safely as a recording. The picked file is only read:
// never changed, moved or removed.

/// One import, from the moment it starts until its audio is in the library or
/// given up. Makes the save idempotent, as `CaptureSessionID` does for a capture.
public struct ImportID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init() { self.rawValue = UUID().uuidString.lowercased() }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// What a recording was imported from.
public enum ImportSourceKind: String, Codable, Sendable {
    case audio
    case video
}

/// What a look at a file found. Nothing was written, and the file was not decoded.
public struct ImportCandidate: Hashable, Sendable {
    /// Where the file is. The caller keeps its access to it (a security-scoped
    /// address) open until the import has ended.
    public var file: URL
    public var kind: ImportSourceKind
    /// The title the recording gets: the file's name without its ending.
    public var title: String
    /// `nil` when the file does not say, or says what its size cannot hold.
    public var duration: TimeInterval?
    /// How many audio tracks the file has. The first one is imported, with its channels mixed
    /// down to one, and the screen says so when there are more.
    public var audioTrackCount: Int
    /// The storage the import needs, about. `nil` when the length is not known.
    public var neededBytes: Int64?
    /// What is free for it, without the part that is kept for recordings. `nil` when the system does not say, which never stops an import.
    public var freeBytes: Int64?
    /// Tells whether the file is still the one that was looked at.
    public var identity: FileIdentity

    public struct FileIdentity: Hashable, Sendable {
        public var byteCount: Int64
        public var modified: Date

        public init(byteCount: Int64, modified: Date) {
            self.byteCount = byteCount
            self.modified = modified
        }
    }

    public init(
        file: URL, kind: ImportSourceKind, title: String, duration: TimeInterval?, audioTrackCount: Int = 1,
        neededBytes: Int64?, freeBytes: Int64?, identity: FileIdentity
    ) {
        self.file = file
        self.kind = kind
        self.title = title
        self.duration = duration
        self.audioTrackCount = audioTrackCount
        self.neededBytes = neededBytes
        self.freeBytes = freeBytes
        self.identity = identity
    }

    /// False only when it is certain that the import cannot fit.
    public var fits: Bool {
        guard let neededBytes, let freeBytes else { return true }
        return neededBytes <= freeBytes
    }
}

public enum ImportProgress: Hashable, Sendable {
    /// A recording is open and goes first. The import goes on by itself afterwards.
    case waitingForRecording
    /// `seconds` of sound are done. It starts again from 0 when the system stopped the
    /// reading and the import had to begin anew. `total` is `nil` when it is not known.
    case converting(seconds: TimeInterval, total: TimeInterval?)
    /// The audio is whole and goes into the library. Cancelling has no effect any more.
    case saving
}

/// Why a file was not imported. Each has its own sentence on the screen.
public enum ImportError: Error, Hashable, Sendable {
    /// A video without a sound track.
    case noSound
    /// Protected by its maker (DRM).
    case protected
    /// Not a kind of file the system can open.
    case unsupported
    /// It starts like a file of its kind and cannot be read to its end.
    case damaged
    /// It keeps its sound in another file or at a web address, which is never followed.
    case refersElsewhere
    /// The sound is not between 1,000 and 384,000 samples per second.
    case sampleRate
    /// Longer than `ImportLimits.maxDuration`, as it says or as it turned out.
    case tooLong
    /// `needed` is what must be free, with the part that is kept for recordings, so it is
    /// more than `ImportCandidate.neededBytes`. `nil` when only the full storage told.
    case notEnoughSpace(needed: Int64?)
    /// Nothing moved for `ImportLimits.stallTime`.
    case stalled
    /// The file is gone, or not the one that was looked at.
    case changed
    /// The system refuses access to the file.
    case notReadable
    /// Another import is running.
    case busy
    case cancelled
    /// The library did not take the audio. `reason` is for people, from `ErrorReason`.
    case saveFailed(reason: String)
}

/// The desktop's limits (its `src/main/audio-import/limits.js`).
public enum ImportLimits {
    public static let sampleRates = 1_000...384_000
    public static let maxDuration: TimeInterval = 7 * 86_400
    /// Counted only while the import could have moved: not while a recording runs, and
    /// not while the system had suspended the app.
    public static let stallTime: TimeInterval = 300
}

public struct ImportedRecording: Hashable, Sendable {
    public var recordingID: RecordingID
    public var title: String
    public var duration: TimeInterval
    /// Nothing audible was in the file: no sample reached about -60 dBFS. It is saved all the
    /// same, and the screen says so.
    public var isSilent: Bool

    public init(recordingID: RecordingID, title: String, duration: TimeInterval, isSilent: Bool = false) {
        self.recordingID = recordingID
        self.title = title
        self.duration = duration
        self.isSilent = isSilent
    }
}

/// An import that an earlier run of the app did not finish.
public struct UnfinishedImport: Hashable, Sendable {
    public var id: ImportID
    public var title: String

    public init(id: ImportID, title: String) {
        self.id = id
        self.title = title
    }
}

/// Takes the sound out of one file at a time and saves it as a recording.
///
/// A running recording always wins. While the recorder is anything but idle the
/// import reads, encodes and saves nothing, and goes on afterwards.
public protocol MediaImporter: Sendable {
    /// Removes what an earlier run of the app left in the staging folder, once per
    /// process, and returns the imports that were cut off: those that
    /// were neither saved nor cancelled. Called at launch. Every other function waits for it.
    func removeLeftovers() async -> [UnfinishedImport]

    /// Looks at a file. Never opens a network connection and never follows a
    /// reference out of the file.
    func inspect(_ file: URL) async throws(ImportError) -> ImportCandidate

    /// Imports a file that was looked at, and returns once it is in the library and
    /// forced to disk.
    ///
    /// Cancel the calling task to cancel. This then throws `cancelled` after everything
    /// it wrote is gone. Once `saving` was reported it finishes instead. An error leaves
    /// nothing behind either. Something half done is never in the library.
    ///
    /// - Parameters:
    ///   - id: a new one for each import, except for a file that waits: see `SharedFile.id`.
    ///   - progress: called in order, a few times per second at most.
    func run(
        _ candidate: ImportCandidate, as id: ImportID, options: RecordingOptions, progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws(ImportError) -> ImportedRecording

    /// A new empty folder in the staging folder for a copy that the system hands over,
    /// as Photos does. The caller removes it with `removeInbox`. What is left goes at
    /// the next launch.
    func makeInbox() async throws(ImportError) -> URL

    /// Does nothing for a folder that `makeInbox` did not make.
    func removeInbox(_ folder: URL) async
}

// MARK: - Library seam (implemented by AVLibrary, used by AVImport)

/// A finished import on its way into the library.
public struct FinishedImport: Hashable, Sendable {
    public var id: ImportID
    /// The complete audio file, already forced to disk, inside the staging folder.
    public var audioFile: URL
    /// The recording's date: the moment of the import, as on the desktop.
    public var importedAt: Date
    public var duration: TimeInterval
    public var kind: ImportSourceKind
    /// Cleaned and shortened by the library as a title typed by hand is. Without
    /// anything visible in it the recording gets the usual default title.
    public var title: String
    public var audioOnly: Bool
    public var transcription: TranscriptionRequest?

    public init(
        id: ImportID, audioFile: URL, importedAt: Date, duration: TimeInterval, kind: ImportSourceKind, title: String,
        audioOnly: Bool, transcription: TranscriptionRequest?
    ) {
        self.id = id
        self.audioFile = audioFile
        self.importedAt = importedAt
        self.duration = duration
        self.kind = kind
        self.title = title
        self.audioOnly = audioOnly
        self.transcription = transcription
    }
}

/// The rules are those of `FinishedCaptureSink`, with one difference: nothing of an
/// import outlives the process except what the library has. A copy that a crash left in
/// the recordings folder before it was listed is never imported, and is removed.
public protocol FinishedImportSink: Sendable {
    /// Copies the audio; never moves or deletes the source. Returns only after audio and
    /// metadata are forced to disk. A second call with the same ID returns the same recording
    /// and adds nothing. Throws for an import whose recording the user has deleted since.
    func commit(_ finished: FinishedImport) async throws -> Recording

    /// The listed recording that was saved from this import, or `nil`. Only reads.
    func recording(importedAs id: ImportID) async throws -> Recording?

    /// Removes what a commit that failed left in the recordings folder. Does nothing to a
    /// saved recording. Returns only after the removal is forced to disk. Throws while the
    /// list is damaged: the lost one may have named the recording.
    func forgetUnfinishedImport(_ id: ImportID) async throws
}
