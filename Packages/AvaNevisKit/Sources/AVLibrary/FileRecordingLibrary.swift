import AVCore
import Foundation

/// What the library found and did when it was opened.
public struct LibraryStartupReport: Hashable, Sendable {
    public struct Damage: Hashable, Sendable {
        /// What was wrong with `meetings.json`.
        public var problem: String
        /// The byte-exact copy inside the recordings folder. `nil` when it could
        /// not be written; the damaged file is then left alone and nothing can be saved.
        public var backupName: String?
        public var recordingsKept: Int
    }

    public var damage: Damage?
    /// Audio files that no recording listed and that were added.
    public var imported: [RecordingID] = []
    /// Files of interrupted deletes that were put back because their recording is still listed.
    public var restoredFiles: [String] = []
    /// Things that could not be done now and are tried again at the next start.
    public var problems: [String] = []
}

/// The recordings library in the desktop app's file formats: `meetings.json`,
/// `meeting_<id>.*`, Markdown transcripts and caption timing files.
///
/// There is one process and one writer, so there are no lock files. Every
/// function runs without giving up the actor, so no two changes can mix. Only
/// `search` gives it up, while the first index is made, and changes nothing else.
/// `meetings.json` is the truth: a file belongs to the library when a record
/// lists it, and each change becomes real with one atomic write of that file.
///
/// The library opens itself at the first use. Call `start()` at launch to have
/// interrupted work settled early and to learn about damage.
public actor FileRecordingLibrary: RecordingLibrary, FinishedImportSink {
    public static let maximumTitleLength = 200

    let directories: AppDirectories
    let folder: LibraryFolder
    let naming: DesktopNaming
    let mapping: RecordMapping
    let now: @Sendable () -> Date
    let broadcaster = Broadcaster<LibraryChange>()

    private(set) var startup: LibraryStartupReport?
    private var cache: (info: LibraryFolder.Info, rows: [JSONObject])?
    /// The bytes of a damaged library file until a copy of them is on disk.
    private var unsecuredDamage: Data?
    private(set) var damage: LibraryStartupReport.Damage?
    /// The list was found empty, and the files set aside that it cannot account for are
    /// not noted yet. That has to happen before a list with recordings replaces it.
    var leftoversAreUnjudged = false
    /// The latest time seen, and what of it is on disk. See `noteTime`.
    var latestTime: TimeMark?
    var writtenTime: TimeMark?
    /// From the last time the entries of Recently Deleted were settled.
    var entryState = EntryState()
    /// What the recordings that were deleted since launch had been saved from. For an import
    /// that is enough: it does not outlive the process.
    var deletedSources: Set<String> = []
    private var index: SearchIndex?
    /// Makes the first index. Every search that comes in the meantime waits for it.
    private var building: Task<Bool, Never>?
    var includedInBackup: Bool?
    private(set) var lastRead: ReadTranscript?

    public init(directories: AppDirectories) {
        self.init(directories: directories, hooks: LibraryHooks())
    }

    init(
        directories: AppDirectories,
        hooks: LibraryHooks,
        timeZone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directories = directories
        folder = LibraryFolder(url: directories.recordings, hooks: hooks)
        naming = DesktopNaming(timeZone: timeZone)
        mapping = RecordMapping(naming: naming)
        self.now = now
    }

    // MARK: - Opening

    /// Opens the library and settles what an earlier run left unfinished. Later
    /// calls return the first report.
    @discardableResult
    public func start() throws -> LibraryStartupReport {
        if let startup { return startup }
        try makeFolder(directories.recordings)
        try makeSearchFolder()
        // An earlier run ended while it made one.
        Self.removeIndex(newIndexURL)
        // Fails when the file cannot be read, for example before the first unlock.
        // An unreadable library must never be taken for an empty one.
        _ = try load()
        noteTime(now())
        var report = LibraryStartupReport()
        settleLeftovers(&report)
        report.damage = damage
        startup = report
        if damage != nil { broadcaster.send(.reloaded) }
        for id in report.imported { broadcaster.send(.added(id)) }
        return report
    }

    /// What was wrong with the library file, if it was damaged since launch.
    public func damageReport() -> LibraryStartupReport.Damage? { damage }

    private func makeSearchFolder() throws {
        try makeFolder(directories.search)
        // The index holds transcript text and can always be made again.
        try? Self.setExcludedFromBackup(true, directories.search)
    }

    func makeFolder(_ url: URL) throws {
        do {
            try DurableFile.createDirectory(url)
        } catch {
            throw LibraryError.writeFailed("The folder \(url.lastPathComponent) could not be made: \(ErrorReason.text(error))")
        }
        LibraryFolder.protect(url)
    }

    // MARK: - The library file

    /// The rows of `meetings.json`. A damaged file gives its sound rows, after
    /// its bytes were copied aside.
    func load() throws -> [JSONObject] {
        guard let info = try folder.infoUnlessMissing(LibraryFolder.libraryName) else {
            cache = nil
            return []
        }
        if let cache, cache.info == info { return cache.rows }
        let data = try Data(contentsOf: folder[LibraryFolder.libraryName])
        let contents = LibraryContents.parse(data)
        unsecuredDamage = nil
        if let problem = contents.problem {
            unsecuredDamage = data
            let backup = try? secureDamage()
            damage = .init(problem: problem, backupName: backup, recordingsKept: contents.rows.count)
            if startup != nil { broadcaster.send(.reloaded) }
        }
        cache = (info, contents.rows)
        return contents.rows
    }

    /// The rows as they are on disk now, without writing or remembering anything. Damage that
    /// nobody has met yet has no copy: `load` makes it, at the next real use of the library.
    func peek() throws -> (rows: [JSONObject], damage: LibraryStartupReport.Damage?) {
        guard let info = folder.info(LibraryFolder.libraryName), info != cache?.info else { return (try load(), damage) }
        let data = try Data(contentsOf: folder[LibraryFolder.libraryName])
        let contents = LibraryContents.parse(data)
        guard let problem = contents.problem else { return (contents.rows, damage) }
        return (contents.rows, .init(problem: problem, backupName: try copyOfDamage(data), recordingsKept: contents.rows.count))
    }

    /// Puts an exact copy of the damaged file on disk, once. Only then may the
    /// file be overwritten.
    @discardableResult
    private func secureDamage() throws -> String? {
        guard let bytes = unsecuredDamage else { return nil }
        let name: String
        if let existing = try copyOfDamage(bytes) {
            name = existing
            try DurableFile.sync(folder[existing])
        } else {
            let stamp = naming.baseID(for: now())
            var candidate = "meetings.corrupt.\(stamp).json"
            var counter = 1
            while folder.exists(candidate) {
                candidate = "meetings.corrupt.\(stamp)_\(counter).json"
                counter += 1
            }
            name = candidate
            try folder.write(bytes, to: name)
        }
        try rememberLeftoversInDoubt()
        unsecuredDamage = nil
        return name
    }

    private func copyOfDamage(_ bytes: Data) throws -> String? {
        try folder.names().first { name in
            name.hasPrefix("meetings.corrupt.") && name.hasSuffix(".json")
                && folder.info(name)?.size == Int64(bytes.count)
                && (try? Data(contentsOf: folder[name])) == bytes
        }
    }

    enum SaveFailure: Error {
        /// The old library is still in place.
        case notSaved(LibraryError)
        /// The new library is in place, or may be, but is not known to be on disk.
        case inDoubt(LibraryError)

        var reported: LibraryError {
            switch self { case .notSaved(let error), .inDoubt(let error): error }
        }
    }

    /// The one atomic write that makes a change real.
    func save(_ rows: [JSONObject]) throws(SaveFailure) {
        if unsecuredDamage != nil {
            do {
                let backup = try secureDamage()
                damage?.backupName = backup
            } catch {
                throw .notSaved(.damaged("The library is damaged and couldn’t be backed up. Nothing was changed. \(ErrorReason.text(error))"))
            }
        } else if folder.isMissing(LibraryFolder.libraryName) {
            // The list was lost, or this is a new library. Old leftovers cannot be judged by it.
            do { try rememberLeftoversInDoubt() } catch { throw .notSaved(.writeFailed(ErrorReason.text(error))) }
        } else {
            do { try judgeLeftoversByEmptyList() } catch { throw .notSaved(.writeFailed(ErrorReason.text(error))) }
        }
        let data = LibraryContents.serialize(rows)
        cache = nil
        do {
            try folder.write(data, to: LibraryFolder.libraryName)
        } catch {
            let failure = LibraryError.writeFailed("The library could not be saved: \(ErrorReason.text(error))")
            // The write can fail after its rename. Then the new list is the library already.
            let present = try? Data(contentsOf: folder[LibraryFolder.libraryName])
            if present == data || (present == nil && !folder.isMissing(LibraryFolder.libraryName)) { throw .inDoubt(failure) }
            throw .notSaved(failure)
        }
        if let info = folder.info(LibraryFolder.libraryName) { cache = (info, rows) }
        repeatBackupChoice(directories.recordings)
    }

    private func saveReporting(_ rows: [JSONObject]) throws {
        do throws(SaveFailure) { try save(rows) } catch { throw error.reported }
    }

    /// Changes one record with one write. Nothing is written when nothing changed.
    func update(_ id: RecordingID, _ change: (inout JSONObject) throws -> Void) throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        let before = rows[index]
        try change(&rows[index])
        guard rows[index] != before else { return }
        try saveReporting(rows)
        broadcaster.send(.updated(id))
    }

    func row(_ id: RecordingID) throws -> JSONObject {
        try start()
        guard let row = try load().first(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        return row
    }

    // MARK: - Reading

    public func recordings() throws -> [Recording] {
        try start()
        return try Signposts.interval("library.list") { Self.newestFirst(try load().map(recording), date: \.date) }
    }

    /// Of one date, the one that comes first in the list stays first.
    static func newestFirst<Item>(_ items: [Item], date: (Item) -> Date) -> [Item] {
        items.map { (item: $0, date: date($0)) }
            .enumerated()
            .sorted { ($1.element.date, $0.offset) < ($0.element.date, $1.offset) }
            .map(\.element.item)
    }

    public func recording(_ id: RecordingID) throws -> Recording? {
        try start()
        return try load().first { RecordMapping.id($0) == id.rawValue }.map(recording)
    }

    /// `async` although it never waits: see `attention()`.
    public func recording(savedFrom sessionID: CaptureSessionID) async throws -> Recording? {
        try start()
        return try load().first { RecordMapping.sessionID($0) == sessionID.rawValue }.map(recording)
    }

    func recording(_ row: JSONObject) -> Recording { recording(row, in: folder) }

    /// - Parameter folder: where the files of the recording are.
    func recording(_ row: JSONObject, in folder: LibraryFolder) -> Recording {
        let size = RecordMapping.fileName(row, "audioPath").flatMap { folder.info($0)?.size }
        // A new attempt that waits or failed leaves the earlier transcript in place.
        let hasTranscript = RecordMapping.status(row) == .completed || hasTranscriptText(row, in: folder)
        return mapping.recording(row, hasTranscript: hasTranscript, audioByteCount: size)
    }

    /// Every change is kept until it is heard, however long a reader takes: a missed one would
    /// leave old content on screen. There are never many, and each is only an ID.
    public func changes() -> AsyncStream<LibraryChange> { broadcaster.stream(initial: .reloaded, bufferingNewest: .max) }

    public func audioURL(for id: RecordingID) throws -> URL {
        guard let name = RecordMapping.fileName(try row(id), "audioPath"), folder.info(name) != nil else {
            throw LibraryError.audioMissing(id)
        }
        return folder[name]
    }

    private func transcriptName(_ row: JSONObject) -> String? {
        RecordMapping.fileName(row, "transcriptPath").flatMap { $0.lowercased().hasSuffix(".md") ? $0 : nil }
    }

    /// The saved Markdown, or `nil` when there is only the note.
    func transcriptText(_ row: JSONObject, in place: LibraryFolder? = nil) -> String? {
        let folder = place ?? self.folder
        guard let name = transcriptName(row), let text = folder.text(name), Self.isTranscript(text) else { return nil }
        return text
    }

    private static func isTranscript(_ text: String) -> Bool { !TextRules.trimmed(text).isEmpty && TranscriptMarkdown.note(in: text) == nil }

    /// Whether `transcriptText` finds one. The first bytes of nearly every transcript tell.
    private func hasTranscriptText(_ row: JSONObject, in place: LibraryFolder) -> Bool {
        guard let name = transcriptName(row), let bytes = place.start(of: name, count: TranscriptMarkdown.noteStart.count) else { return false }
        return TranscriptMarkdown.isTranscript(startingWith: bytes) || transcriptText(row, in: place) != nil
    }

    func captionsName(_ row: JSONObject) -> String? {
        let name = RecordMapping.fileName(row, "captionsPath")
            ?? RecordMapping.fileName(row, "audioPath").map { DesktopNaming.stem($0) + ".captions.json" }
        return name.flatMap { $0.lowercased().hasSuffix(".json") ? $0 : nil }
    }

    func captionsData(_ row: JSONObject) -> Data? {
        captionsName(row).flatMap { folder.info($0) != nil ? try? Data(contentsOf: folder[$0]) : nil }
    }

    /// The timings that belong to exactly this transcript text.
    static func captions(_ data: Data?, for markdown: String) throws(TranscriptExportError) -> CaptionSidecar {
        guard let data else { throw .subtitleTimingsMissing }
        do throws(CaptionSidecar.Problem) {
            return try CaptionSidecar(data: data, transcriptHash: TextRules.transcriptHash(markdown))
        } catch {
            throw error == .stale ? .subtitleTimingsStale : .subtitleTimingsInvalid
        }
    }

    /// What a transcript and its timing file say together.
    struct ReadTranscript {
        /// With the labels of the engine as speakers.
        var segments: [TranscriptSegment]
        /// The hash in the timing file, also when it is that of another text.
        var timedHash: String?
        /// Its lines can be written again with other labels. `nil`: nobody has asked yet.
        fileprivate var canBeLabelled: Bool?
        fileprivate var markdown: String
        fileprivate var captions: String?
        fileprivate var state: LibraryFolder.Info?
    }

    /// The last one is kept. A page asks for the same transcript about five times in a row,
    /// a summary before every piece, and for a long recording that is megabytes each time.
    /// It counts as long as the text is the same and the timing file is the very same file:
    /// every change of one makes a new file.
    func read(_ row: JSONObject, markdown: String) -> ReadTranscript {
        let name = captionsName(row)
        let state = name.flatMap(folder.info)
        if let lastRead, lastRead.captions == name, lastRead.state == state, lastRead.markdown == markdown { return lastRead }
        let data = captionsData(row)
        let object = data.flatMap { (try? JSONValue.parse($0))?.value.objectValue }
        let read = ReadTranscript(
            segments: Self.labelledSegments(markdown, captions: object), timedHash: object?["sourceTranscriptHash"]?.stringValue,
            markdown: markdown, captions: name, state: state
        )
        // A file that is there and could not be read now can be read the next time.
        lastRead = state != nil && data == nil ? nil : read
        return read
    }

    /// Gives back what is only kept to be fast: a long transcript is megabytes.
    public func releaseCaches() { lastRead = nil }

    /// Only the text tells, so the timing file is not read for it. The answer is kept with the
    /// last transcript that was read, when that has this text.
    func canBeLabelled(_ markdown: String) -> Bool {
        let isLastRead = lastRead?.markdown == markdown
        if isLastRead, let known = lastRead?.canBeLabelled { return known }
        let can = TranscriptMarkdown.parse(markdown).isEmpty || TranscriptMarkdown.replacingLines(of: markdown, with: []) != nil
        if isLastRead { lastRead?.canBeLabelled = can }
        return can
    }

    private static func labelledSegments(_ markdown: String, captions object: JSONObject?) -> [TranscriptSegment] {
        let segments = object.flatMap { try? CaptionSidecar($0, transcriptHash: TextRules.transcriptHash(markdown)) }?.transcriptSegments ?? []
        return segments.isEmpty ? TranscriptMarkdown.segments(markdown) : segments
    }

    private func segments(_ row: JSONObject, markdown: String) -> [TranscriptSegment] {
        let names = SpeakerNames(record: row)
        return read(row, markdown: markdown).segments.map { segment in
            var named = segment
            named.speaker = names.display(segment.speaker)
            return named
        }
    }

    public func transcript(for id: RecordingID) throws -> Transcript? {
        let row = try row(id)
        return Signposts.interval("library.loadTranscript") { transcriptText(row).map { transcript(row, markdown: $0) } }
    }

    func transcript(_ row: JSONObject, markdown: String) -> Transcript {
        let run = RecordMapping.currentRun(row)
        let language = run.map { $0["language"]?.stringValue }
            ?? TranscriptMarkdown.primaryLanguage(row["detectedLanguage"]?.stringValue ?? row["language"]?.stringValue)
        return Transcript(
            segments: segments(row, markdown: markdown),
            language: language,
            duration: run?["duration"]?.doubleValue.map(TextRules.seconds) ?? RecordMapping.duration(row),
            engineRun: mapping.engineRun(
                row,
                headerLabel: TranscriptMarkdown.headerValue("Transcribed with", in: markdown),
                transcriptDate: TranscriptMarkdown.headerValue("Date", in: markdown).flatMap(naming.parse)
            )
        )
    }

    // MARK: - Adding a capture or an import

    public func commit(_ capture: FinishedCapture) throws -> RecordingID {
        try add(Addition(
            source: capture.sessionID.rawValue, audioFile: capture.audioFile, audioSHA256: capture.audioSHA256, isIntact: capture.isIntact, date: capture.startedAt,
            duration: capture.duration, audioOnly: capture.audioOnly
        ) { [mapping] in mapping.row(for: capture, id: $0, audioPath: $1, notePath: $2) })
    }

    public func commit(_ finished: FinishedImport) throws -> Recording {
        let id = try add(Addition(
            source: CommitIntent.source(of: finished.id), audioFile: finished.audioFile, date: finished.importedAt,
            duration: finished.duration, audioOnly: finished.audioOnly
        ) { [mapping] in mapping.row(for: finished, id: $0, audioPath: $1, notePath: $2) })
        return recording(try row(id))
    }

    /// `async` although it never waits: see `attention()`.
    public func recording(importedAs id: ImportID) async throws -> Recording? {
        try start()
        let source = CommitIntent.source(of: id)
        return try load().first { RecordMapping.commitSource($0) == source }.map(recording)
    }

    /// As `recordingID(forCapture:)`, for the copy an import was made from: it may go only when
    /// the recording is whole and forced to disk. Throws while the list is damaged: the lost one
    /// may have named the recording.
    public func saveState(forImport id: ImportID) throws -> CaptureSaveState {
        try start()
        let source = CommitIntent.source(of: id)
        if let row = try load().first(where: { RecordMapping.commitSource($0) == source }) {
            if !hasWholeAudio(row) { _ = try settleRecentlyDeleted(for: row) }
            guard let audio = RecordMapping.fileName(row, "audioPath"), try hasSavedAudio(row) else { return .notSaved }
            try completeCommit(of: source, audioName: audio)
            return .saved(RecordingID(RecordMapping.id(row)))
        }
        if isDeletedImport(source) { return .deleted }
        guard damage == nil else { throw LibraryError.writeFailed("The list of recordings is damaged.") }
        return .notSaved
    }

    /// Finished audio on its way into the list, whatever it comes from.
    private struct Addition {
        /// See `RecordMapping.commitSource`.
        var source: String
        var audioFile: URL
        /// `nil`: the file is taken as it is.
        var audioSHA256: String?
        /// See `FinishedCapture.isIntact`.
        var isIntact = true
        var date: Date
        var duration: TimeInterval
        var audioOnly: Bool
        /// Makes the new row, without the size of the audio.
        var row: (_ id: String, _ audioPath: String, _ notePath: String) -> JSONObject
    }

    private func add(_ capture: Addition) throws -> RecordingID {
        try start()
        let rows = try load()
        let session = capture.source
        let source = LibraryFolder(url: capture.audioFile.deletingLastPathComponent())
        let sourceSize = source.info(capture.audioFile.lastPathComponent)?.size ?? 0
        let intentName = CommitIntent.fileName(sessionID: session)

        if let index = rows.firstIndex(where: { RecordMapping.commitSource($0) == session }) {
            let known = rows[index]
            let id = RecordingID(RecordMapping.id(known))
            guard let audio = RecordMapping.fileName(known, "audioPath") else { throw LibraryError.audioMissing(id) }
            do {
                if try !(hasWholeAudio(known) || hasAudioAfterSettling(known)) || !hasSavedAudio(known, noted: capture.isIntact ? capture.audioSHA256 : nil) {
                    // Listed, but its audio is gone, cut off or damaged. The capture still has it.
                    guard sourceSize > 0 else { throw LibraryError.audioMissing(id) }
                    let left = lengthLeft(known, audio: audio)
                    if capture.isIntact ? capture.duration < min(left, RecordMapping.duration(known)) - 1 : left > 0 && left >= capture.duration - 1 {
                        // Less than the recording had, and no more than the library still has of
                        // it, damaged as it is. Neither can take the place of the other.
                        throw LibraryError.writeFailed("The saved recording is damaged, and this copy is not whole either. Both are kept.")
                    }
                    try copyAudio(from: capture.audioFile, size: sourceSize, sha256: capture.audioSHA256, to: audio) { digest in
                        guard RecordMapping.audioBytes(known) != sourceSize || RecordMapping.audioSHA256(known) != digest else { return }
                        // Encoded again. Saved before the file gets its place: a failure then leaves the
                        // old one there, and the next attempt compares with that and not with its own
                        // copy. Until both are there they do not fit, and the capture stays.
                        var changed = rows
                        RecordMapping.setAudio(bytes: sourceSize, sha256: digest, in: &changed[index])
                        RecordMapping.setTimes(from: capture.row(id.rawValue, folder[audio].path, ""), in: &changed[index])
                        try saveReporting(changed)
                    }
                    broadcaster.send(.updated(id))
                }
            } catch let error as LibraryError {
                throw error
            } catch {
                throw LibraryError.writeFailed("The recording could not be saved: \(ErrorReason.text(error))")
            }
            try completeCommit(of: session, audioName: audio)
            return id
        }
        // Deletion is the user's last word.
        let isDeleted: Bool
        do { isDeleted = try isDeletedImport(session) || isDeletedCapture(session) } catch {
            throw LibraryError.writeFailed("The recording could not be saved: \(ErrorReason.text(error))")
        }
        guard !isDeleted else {
            throw LibraryError.writeFailed("This recording was deleted.")
        }

        guard sourceSize > 0 else {
            throw LibraryError.writeFailed("The finished audio file is missing or empty.")
        }
        let fileExtension = capture.audioFile.pathExtension.lowercased()
        guard !fileExtension.isEmpty, fileExtension.utf8.allSatisfy({ isalnum(Int32($0)) != 0 }) else {
            throw LibraryError.writeFailed("The finished audio file has no usable file extension.")
        }

        let id: String
        let audioName: String
        do {
            // An earlier attempt that never reached the metadata: its copy is replaced, not doubled.
            let earlier = intent(intentName).flatMap { $0.sessionID == session ? $0 : nil }
            let taken = Set(rows.map(RecordMapping.id))
            if let earlier, !taken.contains(earlier.recordingID), !FileReferences(rows).contains(earlier.audioName),
               earlier.audioName == "meeting_\(earlier.recordingID).\(fileExtension)" {
                id = earlier.recordingID
            } else {
                id = try freeID(naming.baseID(for: capture.date), taken: taken)
            }
            audioName = "meeting_\(id).\(fileExtension)"
            let intent = CommitIntent(sessionID: session, recordingID: id, audioName: audioName)
            try folder.write(JSONEncoder().encode(intent), to: intentName)
        } catch {
            throw LibraryError.writeFailed("The recording could not be saved: \(ErrorReason.text(error))")
        }
        try folder.hooks.cut(.commitStarted)

        let noteName = "meeting_\(id).md"
        let digest: String
        do {
            digest = try copyAudio(from: capture.audioFile, size: sourceSize, sha256: capture.audioSHA256, to: audioName)
            try folder.hooks.cut(.audioInPlace)
            // The desktop keeps a note beside every recording that has no transcript yet.
            let note = TranscriptMarkdown.note(
                audioFileName: audioName, stamp: naming.headerStamp(now()), duration: capture.duration, audioOnly: capture.audioOnly
            )
            try folder.write(Data(note.utf8), to: noteName)
        } catch let error where error is CocoaError || error is POSIXError || error is DurableFile.Failure {
            throw LibraryError.writeFailed("The recording could not be saved: \(ErrorReason.text(error))")
        }
        try folder.hooks.cut(.noteWritten)

        // On failure the copy and its intent stay: the next call takes them up again.
        var row = capture.row(id, folder[audioName].path, folder[noteName].path)
        RecordMapping.setAudio(bytes: sourceSize, sha256: digest, in: &row)
        try saveReporting([row] + rows)
        try folder.hooks.cut(.metadataSaved)
        broadcaster.send(.added(RecordingID(id)))
        try removeIntent(intentName)
        return RecordingID(id)
    }

    /// The audio is there with the size it was saved with. Nothing in the app changes a
    /// saved audio file. An older record does not say the size; then it must not be empty.
    func hasWholeAudio(_ row: JSONObject) -> Bool {
        guard let name = RecordMapping.fileName(row, "audioPath"), let size = folder.info(name)?.size, size > 0 else { return false }
        return RecordMapping.audioBytes(row).map { $0 == size } ?? true
    }

    /// About how much of a recording its file still holds, in seconds. The file itself knows when
    /// it has an end. One that was cut off is judged by its size.
    private func lengthLeft(_ row: JSONObject, audio: String) -> TimeInterval {
        guard let size = folder.info(audio)?.size, size > 0 else { return 0 }
        if let whole = AudioProbe.duration(of: folder[audio]) { return TextRules.seconds(whole) }
        let share = RecordMapping.audioBytes(row).map { $0 > 0 ? min(1, Double(size) / Double($0)) : 1 } ?? 1
        return RecordMapping.duration(row) * share
    }

    /// Reads the audio again: its size alone does not say that the bytes are the saved ones. To
    /// be asked before the only other copy of it goes. An older record has no digest; then the
    /// size decides. Throws while the file cannot be read for a reason that may pass.
    /// - Parameter noted: what the capture says about the digest, for a record that does not.
    private func hasSavedAudio(_ row: JSONObject, noted: String? = nil) throws -> Bool {
        guard hasWholeAudio(row), let name = RecordMapping.fileName(row, "audioPath") else { return false }
        guard let digest = RecordMapping.audioSHA256(row) ?? noted else { return true }
        return try self.digest(ofSaved: name) == digest
    }

    /// `nil` when the file cannot be read and waiting will not change that.
    private func digest(ofSaved name: String) throws -> String? {
        do {
            return try DurableFile.sha256(of: folder[name])
        } catch {
            // An error that will not pass is damage: waiting for it would keep the whole copy
            // from the user for ever.
            let code = underlyingErrno(error).flatMap(POSIXErrorCode.init(rawValue:))
            if let code, !Self.passes(code), isLibraryReadable() { return nil }
            throw LibraryError.writeFailed("The saved audio could not be checked: \(ErrorReason.text(error))")
        }
    }

    /// The audio of a listed recording can be in Recently Deleted, after a delete that failed
    /// and could not put it back. To be asked before the capture's audio takes its place:
    /// after that the entry would look like another recording. Throws while the audio is
    /// there and cannot come back.
    private func hasAudioAfterSettling(_ row: JSONObject) throws -> Bool {
        guard try settleRecentlyDeleted(for: row) || hasWholeAudio(row) else {
            throw LibraryError.writeFailed("An earlier change to this recording could not be finished yet.")
        }
        return hasWholeAudio(row)
    }

    /// Makes sure that a listed recording is saved for good. An earlier call may
    /// have failed between the rename and the flush, or before the intent was gone.
    private func completeCommit(of session: String, audioName: String) throws {
        do {
            try DurableFile.sync(folder[audioName])
            try DurableFile.sync(folder[LibraryFolder.libraryName])
            try folder.sync()
        } catch {
            throw LibraryError.writeFailed("The recording could not be saved: \(ErrorReason.text(error))")
        }
        let intentName = CommitIntent.fileName(sessionID: session)
        if folder.exists(intentName) { try removeIntent(intentName) }
    }

    public func recordingID(forCapture sessionID: CaptureSessionID) throws -> CaptureSaveState {
        try recordingID(forCapture: sessionID, noted: FinishedAudioNote())
    }

    public func recordingID(forCapture sessionID: CaptureSessionID, noted: FinishedAudioNote) throws -> CaptureSaveState {
        try start()
        let session = sessionID.rawValue
        if let row = try load().first(where: { RecordMapping.sessionID($0) == session }) {
            if !hasWholeAudio(row) { _ = try settleRecentlyDeleted(for: row) }
            // Listed, but its audio is gone, cut off or damaged: the capture has the only whole copy.
            let id = RecordingID(RecordMapping.id(row))
            guard let audio = RecordMapping.fileName(row, "audioPath"), try hasSavedAudio(row, noted: noted.sha256) else { return .audioLost(id) }
            try completeCommit(of: session, audioName: audio)
            return .saved(id)
        }
        if try isDeletedCapture(session) { return .deleted }
        // Found again after a lost list, then deleted. Damaged audio is not what this capture holds:
        // that was offered beside it, and deleting the one does not decide on the other.
        if let id = noted.recordingID, storedEntries().contains(where: {
            RecordMapping.id($0.row) == id.rawValue && RecordMapping.commitSource($0.row) == nil && holds(noted.sha256, $0)
        }) {
            return .deleted
        }
        return try adoptFoundAgain(noted, by: session).map { .saved($0) } ?? .notSaved
    }

    /// After a list was lost, its audio is listed again and nothing says which capture it came
    /// from. The one with the noted audio gets that back, so that a later deletion counts too.
    private func adoptFoundAgain(_ noted: FinishedAudioNote, by session: String) throws -> RecordingID? {
        var rows = try load()
        for (index, row) in rows.enumerated() where RecordMapping.commitSource(row) == nil {
            guard let audio = RecordMapping.fileName(row, "audioPath"), let size = folder.info(audio)?.size, size > 0 else { continue }
            let isNamed = RecordMapping.id(row) == noted.recordingID?.rawValue
            guard isNamed || (noted.sha256 != nil && size == noted.byteCount), let digest = try digest(ofSaved: audio) else { continue }
            // Without a noted digest, a file that has its end.
            guard noted.sha256.map({ $0 == digest }) ?? (AudioProbe.duration(of: folder[audio]) != nil) else { continue }
            RecordMapping.setCapture(session, in: &rows[index])
            RecordMapping.setAudio(bytes: size, sha256: digest, in: &rows[index])
            try saveReporting(rows)
            try completeCommit(of: session, audioName: audio)
            return RecordingID(RecordMapping.id(row))
        }
        return nil
    }

    public func forgetUnfinishedCommit(of sessionID: CaptureSessionID) throws { try forgetUnfinished(sessionID.rawValue) }

    public func forgetUnfinishedImport(_ id: ImportID) throws {
        try start()
        // The list that was lost may have named it. A capture is different: there the user decides.
        guard damage == nil else { throw LibraryError.writeFailed("The list of recordings is damaged.") }
        try forgetUnfinished(CommitIntent.source(of: id))
    }

    private func forgetUnfinished(_ session: String) throws {
        try start()
        let intentName = CommitIntent.fileName(sessionID: session)
        guard folder.exists(intentName) else { return }
        let rows = try load()
        guard !rows.contains(where: { RecordMapping.commitSource($0) == session }) else { return }
        guard let intent = intent(intentName), intent.sessionID == session else {
            throw LibraryError.writeFailed("The unfinished recording could not be found.")
        }
        do {
            let references = FileReferences(rows)
            // The intent goes last: until then it says whose copy this is.
            if !references.contains(intent.audioName) {
                let note = "\(DesktopNaming.stem(intent.audioName)).md"
                try folder.remove(Self.temporaryCopyName(intent.audioName))
                try folder.remove(intent.audioName)
                if !references.contains(note) { try folder.remove(note) }
                try folder.sync()
            }
            try folder.hooks.cut(.copyForgotten)
            try folder.remove(intentName)
            try folder.sync()
        } catch {
            throw LibraryError.writeFailed("The unfinished recording could not be removed: \(ErrorReason.text(error))")
        }
    }

    private static func temporaryCopyName(_ name: String) -> String { ".\(name).copying" }

    /// Part of the commit, not tidying up. Once `commit` has returned, the recorder
    /// deletes the capture. An intent still there without its capture means
    /// "discarded" to a later start, which then removes the audio, the only copy, if
    /// the list was damaged or lost in between. When this fails the capture stays, and
    /// asking again returns the same recording.
    private func removeIntent(_ name: String) throws {
        do {
            try folder.remove(name)
            try folder.sync()
        } catch {
            throw LibraryError.writeFailed("The recording was saved, but finishing up failed: \(ErrorReason.text(error))")
        }
    }

    /// Copies under a temporary name, forces the copy to disk, checks it, and
    /// only then gives it its name.
    /// - Parameter sha256: what the bytes must be. `nil`: those of the source as it is now.
    /// - Parameter beforeItCounts: runs when the copy is whole and has not got its name yet.
    /// - Returns: the digest of the copy.
    @discardableResult
    private func copyAudio(
        from source: URL, size: Int64, sha256: String?, to name: String, beforeItCounts: (_ digest: String) throws -> Void = { _ in }
    ) throws -> String {
        let temporary = Self.temporaryCopyName(name)
        let digest = try sha256 ?? DurableFile.sha256(of: source)
        try folder.remove(temporary)
        do {
            try folder.hooks.willWrite(temporary)
            try FileManager.default.copyItem(at: source, to: folder[temporary])
            guard folder.info(temporary)?.size == size else {
                throw LibraryError.writeFailed("The copy of the audio is not complete.")
            }
            LibraryFolder.protect(folder[temporary])
            try DurableFile.sync(folder[temporary])
            guard try DurableFile.sha256(of: folder[temporary]) == digest else {
                throw LibraryError.writeFailed("The copy of the audio is not the same as the recording.")
            }
            try beforeItCounts(digest)
        } catch {
            // A large half copy must not keep a full disk full.
            try? folder.remove(temporary)
            throw error
        }
        try folder.hooks.cut(.audioCopied)
        try folder.rename(temporary, to: name, replacing: true)
        try folder.sync()
        return digest
    }

    func intent(_ name: String) -> CommitIntent? {
        guard folder.info(name) != nil, let data = try? Data(contentsOf: folder[name]),
              let intent = try? JSONDecoder().decode(CommitIntent.self, from: data),
              DesktopNaming.fileName(inPath: intent.audioName) == intent.audioName
        else { return nil }
        return intent
    }

    /// The ID itself or the next free `_N`. A number is also taken when any file
    /// carries it, listed or not, and while it is in Recently Deleted: a new recording
    /// must not take the place that a restore gives back. Upper and lower case are the same:
    /// for the desktop's file systems they name one file.
    func freeID(_ base: String, taken: Set<String>) throws -> String {
        let deleted = storedEntries()
        let names = try folder.names().map { name in
            LibraryFolder.originalName(ofTombstone: name) ?? name
        } + deleted.flatMap { $0.files.map(\.name) }
        let intents = names.filter { $0.hasPrefix(CommitIntent.prefix) }.compactMap { intent($0)?.recordingID }
        let used = Set((taken + intents + deleted.flatMap { [RecordMapping.id($0.row), $0.plan?.id].compactMap(\.self) }).map { $0.lowercased() })
        let usedNames = names.map { $0.lowercased() }
        func isTaken(_ id: String) -> Bool { used.contains(id) || usedNames.contains { $0.hasPrefix("meeting_\(id).") } }
        var candidate = base
        var counter = 1
        while isTaken(candidate.lowercased()) {
            candidate = "\(base)_\(counter)"
            counter += 1
        }
        return candidate
    }

    // MARK: - Changing

    public func rename(_ id: RecordingID, to title: String) throws {
        guard let clean = RecordMapping.cleanTitle(title), clean.count <= Self.maximumTitleLength else { throw LibraryError.invalidTitle }
        try update(id) { $0["title"] = .string(clean) }
    }

    /// Takes a slug, label or alias from the desktop's list; `nil` or an empty text clears the tag.
    public func setTag(_ tag: String?, for id: RecordingID) throws {
        let wanted = TextRules.trimmed(tag ?? "")
        var slug: String?
        if !wanted.isEmpty {
            slug = RecordingTag.normalized(wanted)
            if slug == nil { throw InvalidRecordingTag(value: wanted) }
        }
        try update(id) { row in
            if slug != nil || row["tag"] != nil { row["tag"] = .optional(slug) }
        }
    }

    public func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) throws {
        try update(id) { RecordMapping.markPending(&$0, request: request) }
    }

    public func keepTranscriptionRequest(_ request: TranscriptionRequest, for id: RecordingID) throws {
        try update(id) { RecordMapping.keep(&$0, request: request) }
    }

    public func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) throws {
        try update(id) { RecordMapping.markFailed(&$0, code: code, message: message) }
    }

    public func saveTranscript(_ transcript: Transcript, for id: RecordingID) throws {
        try saveNow(transcript, for: id, replacing: nil)
    }

    func saveNow(_ transcript: Transcript, for id: RecordingID, replacing answer: ReplacementAnswer?) throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        let before = rows[index]
        guard let audioName = RecordMapping.fileName(before, "audioPath") else { throw LibraryError.audioMissing(id) }
        // Before anything is written.
        let handwork = try handwork(before)
        if let handwork, !handwork.isEmpty, answer?.stamp != handwork.stamp { throw LibraryError.replacementNotAnswered(id) }

        var clean = transcript
        clean.segments = TranscriptMarkdown.writable(transcript.segments)
        clean.duration = TextRules.seconds(transcript.duration)
        let markdown = TranscriptMarkdown.build(
            audioFileName: audioName,
            datedAt: naming.headerStamp(transcript.engineRun.completedAt),
            duration: clean.duration,
            languageLabel: TranscriptMarkdown.languageLabel(clean.language),
            engineLabel: clean.engineRun.engineLabel,
            segments: clean.segments
        )
        let hash = TextRules.transcriptHash(markdown)
        let sidecar = CaptionSidecar(
            sourceTranscriptHash: hash, engine: RecordMapping.desktopEngine(clean.engineRun.engine),
            segments: clean.segments, duration: clean.duration
        )
        let attempt = UUID().uuidString.lowercased()
        let transcriptName = RecordMapping.transcriptName(audioName: audioName, attemptID: attempt)
        let captionsName = RecordMapping.captionsName(audioName: audioName, attemptID: attempt)
        let left = transcriptFiles(before) + ["\(DesktopNaming.stem(audioName)).captions.json"]
        try noteTranscriptFiles([transcriptName, captionsName] + left, of: id)
        try folder.hooks.cut(.transcriptFilesNoted)
        let unchanged = rows
        func removeNewFiles() { try? dropTranscriptFiles([transcriptName, captionsName], of: id, unchanged) }
        do {
            try folder.write(Data(markdown.utf8), to: transcriptName)
            try folder.write(sidecar.serialized(), to: captionsName)
        } catch {
            removeNewFiles()
            throw LibraryError.writeFailed("The transcript could not be saved: \(ErrorReason.text(error))")
        }
        try folder.hooks.cut(.transcriptWritten)

        mapping.markCompleted(
            &rows[index], transcript: clean, attemptID: attempt,
            transcriptPath: folder[transcriptName].path, captionsPath: folder[captionsName].path, transcriptHash: hash
        )
        if handwork != nil, answer?.choice == .keepAlongside {
            RecordMapping.addVersion(mapping.version(of: before, id: UUID().uuidString.lowercased(), keptAt: now()), to: &rows[index])
        }
        do throws(SaveFailure) {
            try save(rows)
        } catch {
            // In doubt the new files stay: the library on disk may list them.
            if case .notSaved = error { removeNewFiles() }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)

        try dropTranscriptFiles(left, of: id, rows)
        broadcaster.send(.updated(id))
    }

    // MARK: - Deleting (the rest is in RecentlyDeletedFolder.swift)

    private static let ownSuffix = TextPattern(
        #"(?:opus|wav|m4a|mp3|flac|md|captions\.json|speakers\.json|summary\.json|summary\.md|summary-[^/]+\.(?:md|json)|transcript-[^/]+\.(?:md|json)|captions-[^/]+\.json)"#
    )

    private static let audioSuffixes: Set<String> = ["opus", "wav", "m4a", "mp3", "flac"]

    /// The list itself and the copies of a damaged one. A recording can be named
    /// `meetings.standup.opus`.
    static func isLibraryFile(_ name: String) -> Bool {
        let name = name.lowercased()
        return name == LibraryFolder.libraryName || name.hasPrefix("meetings.corrupt.") && name.hasSuffix(".json")
    }

    /// The files that go with a recording: those its record names, those that carry its ID,
    /// and its audio in another format. The desktop removes only what the record names, and
    /// its scan then lists such audio as a new recording. Files another recording refers to,
    /// or that carry the name of another one's audio, are left out.
    func ownedFiles(of row: JSONObject, others: [JSONObject]) throws -> [String] {
        let used = FileReferences(others)
        let named = FileReferences([row])
        let audio = RecordMapping.fileName(row, "audioPath")
        let stem = audio.map(DesktopNaming.stem)
        // The scan does not tell upper from lower case either.
        let isOwnStem = stem.map { !Self.listedStems(others).contains($0.lowercased()) } ?? false
        return try folder.names().filter { name in
            guard !name.hasPrefix("."), !Self.isLibraryFile(name), !used.contains(name), folder.info(name) != nil else { return false }
            return named.contains(name) || isOwnStem && audio.map { Self.isNamed(name, afterAudio: $0) } ?? false
        }
    }

    /// Whether this is the same audio in another format, or a file that carries the ID of a
    /// recording with this audio.
    static func isNamed(_ name: String, afterAudio audio: String) -> Bool {
        let stem = DesktopNaming.stem(audio), lowerStem = stem.lowercased(), lower = name.lowercased()
        if DesktopNaming.stem(lower) == lowerStem, audioSuffixes.contains(String(lower.dropFirst(lowerStem.count + 1))) { return true }
        return DesktopNaming.id(fromStem: stem) != nil && name.hasPrefix("\(stem).")
            && ownSuffix.wholeMatch(in: String(name.dropFirst(stem.count + 1))) != nil
    }

    /// The names that listed audio and transcripts have, without extension and in lower
    /// case. Other audio with one of them is never added as a recording.
    static func listedStems(_ rows: [JSONObject]) -> Set<String> {
        Set(rows.flatMap { row in
            ([RecordMapping.fileName(row, "audioPath"), RecordMapping.fileName(row, "transcriptPath")]
                + RecordMapping.versions(row).map { RecordMapping.fileName($0, "transcriptPath") })
                .compactMap { $0.map { DesktopNaming.stem($0).lowercased() } }
        })
    }

    // MARK: - Search

    private var indexURL: URL { directories.search.appendingPathComponent("library-index.sqlite", isDirectory: false) }

    /// A new index until it is whole.
    private var newIndexURL: URL { directories.search.appendingPathComponent("library-index-new.sqlite", isDirectory: false) }

    func openIndex() throws -> SearchIndex {
        // An index file that was deleted under an open connection would be written to unseen.
        if let index, FileManager.default.fileExists(atPath: indexURL.path) { return index }
        index = nil
        try makeSearchFolder()
        let opened = try SearchIndex(url: indexURL)
        LibraryFolder.protect(indexURL)
        index = opened
        return opened
    }

    func discardIndex() {
        index = nil
        Self.removeIndex(indexURL)
    }

    private static func removeIndex(_ url: URL) {
        for suffix in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// Also when it was damaged: then it is discarded.
    private func isIndexEmpty() -> Bool {
        do { return try openIndex().isEmpty() } catch {
            discardIndex()
            return true
        }
    }

    /// Changes whenever the words of a recording can have changed.
    private func signature(_ row: JSONObject) -> String {
        func file(_ name: String?) -> String {
            guard let name else { return "-" }
            return "\(name)|" + (folder.info(name).map { "\($0.size),\($0.modified),\($0.inode)" } ?? "-")
        }
        return [
            RecordMapping.title(row), file(RecordMapping.fileName(row, "transcriptPath")), file(captionsName(row)),
            SpeakerNames(record: row).fingerprint,
        ].joined(separator: "\n")
    }

    /// What the lines of a recording are made of, read in one go. Making them needs no library.
    private struct SearchSource: Sendable {
        var title: String
        var text: String?
        var captions: Data?

        var lines: [SearchableLine] {
            let title = SearchableLine(position: nil, text: title)
            guard let text, FileRecordingLibrary.isTranscript(text) else { return [title] }
            let timings = captions.flatMap { (try? JSONValue.parse($0))?.value.objectValue }
            return [title] + FileRecordingLibrary.labelledSegments(text, captions: timings).map { SearchableLine(position: $0.start, text: $0.text) }
        }
    }

    /// - Parameter timed: also read the timing file, which has the finer times of the lines.
    private func searchSource(_ row: JSONObject, timed: Bool = true) -> SearchSource {
        SearchSource(title: RecordMapping.title(row), text: transcriptName(row).flatMap(folder.text), captions: timed ? captionsData(row) : nil)
    }

    private func searchableLines(_ row: JSONObject) -> [SearchableLine] { searchSource(row).lines }

    /// Recordings newest first; in each, the title and then the lines by time.
    /// A line matches when it holds every word of the query, also as part of a word.
    public func search(_ query: String) async throws -> SearchResult {
        let words = SearchText.words(query)
        guard !words.isEmpty else { return SearchResult(hits: []) }
        try start()
        if let result = try result(words, mayWait: true) { return result }
        let diskIsFull = await building?.value ?? false
        return try result(words, mayWait: false, withIndex: !diskIsFull) ?? SearchResult(hits: [])
    }

    /// Brings the index in line with the library and asks it, without giving up the actor in
    /// between: the answer is always that of the whole library.
    ///
    /// - Parameter mayWait: without any index `nil` is returned, and `building` is under way.
    /// - Parameter withIndex: `false` when there was no room for one a moment ago.
    private func result(_ words: [String], mayWait: Bool, withIndex: Bool = true) throws -> SearchResult? {
        if mayWait, building != nil { return nil }
        let state = Signposts.begin("library.searchQuery")
        defer { Signposts.end("library.searchQuery", state) }
        let list = try load()
        let rows = Dictionary(list.map { (RecordMapping.id($0), $0) }, uniquingKeysWith: { first, _ in first })
        let signatures = rows.mapValues(signature)
        if mayWait, !signatures.isEmpty, isIndexEmpty() {
            building = Task {
                let diskIsFull = await buildIndex(signatures.keys.sorted())
                building = nil
                return diskIsFull
            }
            return nil
        }
        var found: SearchLines?
        for _ in 0..<2 where found == nil && withIndex {
            do {
                let index = try openIndex()
                try folder.hooks.cut(.indexUpdating)
                try index.update(signatures: signatures) { id in rows[id].map(searchableLines) ?? [] }
                found = try index.search(words)
            } catch {
                discardIndex()
                // A second try mends a damaged index. On a full disk it would only read every file again.
                if (error as? SearchIndex.Failure)?.isDiskFull == true { break }
            }
        }
        // Only the rows with hits, and only their dates: a whole `Recording` reads files.
        let ordered = Self.newestFirst(found.map { found in list.filter { found.lines[RecordMapping.id($0)] != nil } } ?? list, date: mapping.date)
        let result = found ?? linesWithoutIndex(words, in: ordered)
        let hits = ordered.flatMap { row -> [SearchHit] in
            let id = RecordMapping.id(row)
            var seen = Set<String>()
            return (result.lines[id] ?? [])
                .map { SearchHit(recordingID: RecordingID(id), position: $0.position, snippet: $0.text) }
                // The same words at the same position are one place to jump to.
                .filter { seen.insert($0.id).inserted }
        }
        return SearchResult(hits: hits, leavesOut: result.leavesOut)
    }

    /// Without a usable index (a full disk, for example): reads the transcripts, and not the timing
    /// files, which are many times as large. The positions are whole seconds then. It ends with
    /// enough lines, so a common word is found in the newest recordings only.
    private func linesWithoutIndex(_ words: [String], in rows: [JSONObject]) -> SearchLines {
        let wanted = words.map { Array($0.utf8) }
        var result = SearchLines()
        var room = SearchIndex.mostHits
        for row in rows where !result.leavesOut {
            var found = autoreleasepool {
                Array(searchSource(row, timed: false).lines.lazy.filter { SearchText.matches($0.text, words: wanted) }.prefix(room + 1))
            }
            // One more only tells that there are more.
            if found.count > room {
                result.leavesOut = true
                found.removeLast()
            }
            if !found.isEmpty { result.lines[RecordMapping.id(row)] = found }
            room -= found.count
        }
        return result
    }

    /// Makes the first index in a file of its own, outside of the actor: everything else in the
    /// library goes on, and nothing can ask an index that is not whole. The file takes its place
    /// when it is done. It says for which state of each recording it stands, so the search that
    /// waits brings in what has changed since. Without it that search makes the index itself,
    /// unless the disk is full, which is what this answers.
    private func buildIndex(_ ids: [String]) async -> Bool {
        let state = Signposts.begin("library.searchColdBuild")
        defer { Signposts.end("library.searchColdBuild", state) }
        let url = newIndexURL
        Self.removeIndex(url)
        do {
            try await fillIndex(at: url, ids)
            LibraryFolder.protect(url)
            discardIndex()
            try FileManager.default.moveItem(at: url, to: indexURL)
            return false
        } catch {
            Self.removeIndex(url)
            return (error as? SearchIndex.Failure)?.isDiskFull == true
        }
    }

    @concurrent nonisolated private func fillIndex(at url: URL, _ ids: [String]) async throws {
        let index = try SearchIndex(url: url)
        try index.begin()
        // One at a time: a timing file is large, and much larger once it is parsed.
        for (offset, id) in ids.enumerated() {
            guard let (signature, source) = try await searchSource(id, part: offset + 1) else { continue }
            try autoreleasepool { try index.add(id, signature, source.lines) }
        }
        try index.commit()
    }

    /// The files and their signature belong together, so they are read in one turn.
    /// `nil` when the recording is gone by now.
    private func searchSource(_ id: String, part: Int) throws -> (signature: String, source: SearchSource)? {
        let source = try load().first { RecordMapping.id($0) == id }.map { (signature($0), searchSource($0)) }
        try folder.hooks.cut(.indexPartRead(part))
        return source
    }

    // MARK: - Exports

    /// Makes the Exports folder, which the Files app shows, and returns it.
    @discardableResult
    public func prepareExportsDirectory() throws -> URL {
        try makeFolder(directories.exports)
        return directories.exports
    }

    public func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) throws -> URL {
        let row = try row(id)
        guard let markdown = transcriptText(row) else { throw TranscriptExportError.noTranscript }
        return try export(row, markdown: markdown, as: format, base: TranscriptExport.fileBaseName(title: RecordMapping.title(row)))
    }

    func export(_ row: JSONObject, markdown: String, as format: TranscriptExportFormat, base: String) throws -> URL {
        let names = SpeakerNames(record: row)
        let text: String
        switch format {
        case .markdown: text = names.applied(toMarkdown: markdown)
        case .plainText: text = TranscriptExport.plainText(names.applied(toMarkdown: markdown))
        case .srt, .vtt:
            let cues = try Self.captions(captionsData(row), for: markdown).cues
            guard !cues.isEmpty else { throw TranscriptExportError.subtitleTimingsMissing }
            text = format == .srt ? TranscriptExport.srt(cues, names: names) : TranscriptExport.vtt(cues, names: names)
        }
        return try writeExport(text, base: base, fileExtension: format.fileExtension)
    }

    /// Never replaces a file that is there: the next free number is added to the name.
    func writeExport(_ text: String, base: String, fileExtension: String) throws -> URL {
        try prepareExportsDirectory()
        var counter = 1
        while true {
            let name = (counter == 1 ? base : "\(base) \(counter)") + "." + fileExtension
            let url = directories.exports.appendingPathComponent(name, isDirectory: false)
            // Taking the name first makes sure that no existing file is replaced.
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard descriptor >= 0 else {
                if errno == EEXIST {
                    counter += 1
                    continue
                }
                throw LibraryError.writeFailed("The export could not be written: \(String(cString: strerror(errno)))")
            }
            close(descriptor)
            do {
                try DurableFile.writeAtomically(Data(text.utf8), to: url)
                LibraryFolder.protect(url)
                return url
            } catch {
                unlink(url.path)
                throw LibraryError.writeFailed("The export could not be written: \(ErrorReason.text(error))")
            }
        }
    }

    // MARK: - Device backup

    /// Applies the user's choice whether recordings go into the device backup.
    ///
    /// The flag sits on the recordings folder and on the one of Recently Deleted, and
    /// covers what is in them. Apple calls it guidance, not a guarantee, and warns that file operations can
    /// reset it. The library never replaces the folders and sets the flag again
    /// after each change, but only while it knows the choice: call this at every
    /// launch. The search index is always left out. Exported files are in
    /// Documents and are not covered. When it throws, both folders are as they were.
    public func setIncludedInDeviceBackup(_ included: Bool) throws {
        let folders = [directories.recordings, directories.recentlyDeleted]
        for folder in folders { try makeFolder(folder) }
        var changed: [(folder: URL, wasExcluded: Bool)] = []
        do {
            for folder in folders {
                // A new URL, because the values are cached in the old one.
                let before = try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
                try Self.setExcludedFromBackup(!included, folder)
                changed.append((folder, before.isExcludedFromBackup ?? false))
            }
        } catch {
            for (folder, wasExcluded) in changed { try? Self.setExcludedFromBackup(wasExcluded, folder) }
            throw LibraryError.writeFailed("The backup choice could not be applied: \(ErrorReason.text(error))")
        }
        includedInBackup = included
    }

    func repeatBackupChoice(_ folder: URL) {
        if let includedInBackup { try? Self.setExcludedFromBackup(!includedInBackup, folder) }
    }

    private static func setExcludedFromBackup(_ excluded: Bool, _ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try url.setResourceValues(values)
    }
}
