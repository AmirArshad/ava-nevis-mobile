import AVCore
import Foundation

/// Points at which a test can cut the work off, as a crash would. Nothing in
/// the library tidies up after a cut.
enum LibraryStep: Hashable, Sendable {
    case commitStarted, audioCopied, audioInPlace, noteWritten, metadataSaved
    case copyForgotten
    /// The move to Recently Deleted. Files are counted from 1.
    case deletionNoted, entryWritten, fileCopied(Int), fileMoved(Int), filesSetAside
    /// `copyDropped`: a restored recording shares a file again, and the entry's own copy went.
    case restorePlanned, fileRestored(Int), filesRestored, copyDropped(Int)
    /// `removalNoted`: a purge has written down that an entry is past its time.
    case removalNoted, removalDecided, fileRemoved(Int)
    /// A new transcript, or the removal of an older one. `transcriptFilesNoted`: the files that
    /// may be left over are written down. `transcriptFilesDropped`: those left over are gone.
    case transcriptFilesNoted, transcriptWritten, transcriptFilesDropped
    /// The files for a part of a new search index, one recording, were read. Counted from 1.
    case indexPartRead(Int)
    /// A search is about to bring the index in line.
    case indexUpdating
}

struct LibraryHooks: Sendable {
    var cut: @Sendable (LibraryStep) throws -> Void = { _ in }
    /// Called before a file is written, to make that write fail. Before a move into a
    /// folder it gets `<folder>/<file>`, and before that folder is synced `<folder>/`.
    var willWrite: @Sendable (_ fileName: String) throws -> Void = { _ in }
    /// Called when a written file has its name, to make the flush after that fail.
    var didRename: @Sendable (_ fileName: String) throws -> Void = { _ in }
}

/// The files of the recordings folder. All names are single components: nothing
/// here can reach outside the folder.
struct LibraryFolder: Sendable {
    var url: URL
    var hooks = LibraryHooks()

    static let libraryName = "meetings.json"
    static let doubtName = ".library-leftovers-to-keep"
    private static let doubtFile = TextPattern(#"\.library-leftovers-to-keep(?:-[0-9]+)?"#)

    /// The desktop's file, or a further one of this app: see `rememberLeftoversInDoubt`.
    static func isDoubtFile(_ name: String) -> Bool { doubtFile.wholeMatch(in: name) != nil }

    subscript(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

    struct Info: Hashable {
        var size: Int64
        var modified: Int64
        var inode: UInt64
    }

    /// A regular file, or `nil`. Links are not followed.
    func info(_ name: String) -> Info? {
        var value = stat()
        guard lstat(self[name].path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
        return Info(
            size: Int64(value.st_size),
            // Only compared. A date of the year 1601, which Windows gives, does not fit and must not trap.
            modified: Int64(value.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(value.st_mtimespec.tv_nsec),
            inode: UInt64(value.st_ino)
        )
    }

    /// `nil` only when nothing has this name. An error that may pass is thrown, and so is
    /// anything that is not a file: neither is an absent file.
    func infoUnlessMissing(_ name: String) throws -> Info? {
        if let info = info(name) { return info }
        if isMissing(name) { return nil }
        if exists(name) { throw LibraryError.damaged("\(name) is not a file") }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    func isMissing(_ name: String) -> Bool {
        var value = stat()
        return lstat(self[name].path, &value) != 0 && errno == ENOENT
    }

    /// Anything under this name, also a link or a folder.
    func exists(_ name: String) -> Bool {
        var value = stat()
        return lstat(self[name].path, &value) == 0
    }

    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    /// The text of a regular file, `nil` when it cannot be read. Bytes that are no UTF-8 are replaced.
    func text(_ name: String) -> String? {
        (try? contents(name)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The bytes of a regular file. Links are not followed. The error says why it failed.
    func contents(_ name: String, atMost limit: Int64 = .max) throws(POSIXError) -> Data {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Without O_NONBLOCK the open of a pipe would wait for a writer.
        let descriptor = open(self[name].path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw failure() }
        defer { close(descriptor) }
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw failure() }
        guard value.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        guard value.st_size <= limit else { throw POSIXError(.EFBIG) }
        var data = Data()
        // Only a first guess, and bounded: a sparse file can claim any size.
        data.reserveCapacity(Int(max(0, min(value.st_size, 16 << 20))))
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count == 0 { return data }
            if count > 0 { data.append(contentsOf: buffer[..<count]) } else if errno != EINTR { throw failure() }
        }
    }

    /// The first bytes of a regular file, `nil` when it cannot be read. Links are not followed.
    func start(of name: String, count: Int) -> [UInt8]? {
        let descriptor = open(self[name].path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        let found = pread(descriptor, &bytes, count, 0)
        return found < 0 ? nil : Array(bytes.prefix(found))
    }

    func write(_ data: Data, to name: String) throws {
        try hooks.willWrite(name)
        try DurableFile.writeAtomically(data, to: self[name])
        try hooks.didRename(name)
        Self.protect(self[name])
    }

    /// Renames, never over an existing file unless `replacing` says so.
    func rename(_ old: String, to new: String, replacing: Bool = false) throws {
        guard renamex_np(self[old].path, self[new].path, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Moves a file into another folder of the same volume, never over an existing file.
    func move(_ name: String, to other: LibraryFolder, as newName: String) throws {
        try hooks.willWrite("\(other.url.lastPathComponent)/\(newName)")
        guard renamex_np(self[name].path, other[newName].path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Copies a file into another folder, never over an existing file. The copy has its
    /// name only when it is whole and on disk. Where the file system can, it is a clone and
    /// takes no room; `copyfile` makes an ordinary copy everywhere else.
    func copy(_ name: String, to other: LibraryFolder) throws {
        try hooks.willWrite("\(other.url.lastPathComponent)/\(name)")
        let temporary = ".copy.tmp-\(UUID().uuidString)"
        do {
            guard copyfile(self[name].path, other[temporary].path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard let size = info(name)?.size, other.info(temporary)?.size == size else { throw POSIXError(.EIO) }
            Self.protect(other[temporary])
            try DurableFile.sync(other[temporary])
            try other.rename(temporary, to: name)
        } catch {
            try? other.remove(temporary)
            throw error
        }
    }

    /// Whether two regular files hold the same bytes. Reads no more than it has to.
    func hasSameBytes(_ name: String, as otherName: String, in other: LibraryFolder) throws -> Bool {
        guard let size = info(name)?.size, let otherSize = other.info(otherName)?.size, size == otherSize else { return false }
        let (first, second) = (try FileHandle(forReadingFrom: self[name]), try FileHandle(forReadingFrom: other[otherName]))
        defer {
            try? first.close()
            try? second.close()
        }
        while true {
            let isAtEnd = try autoreleasepool { () -> Bool? in
                let (one, two) = (try first.read(upToCount: 1 << 20) ?? Data(), try second.read(upToCount: 1 << 20) ?? Data())
                return one == two ? one.isEmpty : nil
            }
            guard let isAtEnd else { return false }
            if isAtEnd { return true }
        }
    }

    func remove(_ name: String) throws {
        guard unlink(self[name].path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A file, or a folder with all that is in it. Links go, and what they point to stays.
    func removeAll(_ name: String) throws {
        var value = stat()
        guard lstat(self[name].path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { return try remove(name) }
        chmod(self[name].path, 0o700)
        let inner = LibraryFolder(url: url.appendingPathComponent(name, isDirectory: true), hooks: hooks)
        for name in try inner.names() { try inner.removeAll(name) }
        guard rmdir(self[name].path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// The size of a file, or of all files in a folder. Links are not followed. Throws when
    /// a folder cannot be opened.
    func byteCount(_ name: String) throws -> Int64 {
        var value = stat()
        guard lstat(self[name].path, &value) == 0 else { return 0 }
        switch value.st_mode & S_IFMT {
        case S_IFREG: return Int64(value.st_size)
        case S_IFDIR:
            let inner = LibraryFolder(url: url.appendingPathComponent(name, isDirectory: true), hooks: hooks)
            return try inner.names().reduce(0) { try $0 + inner.byteCount($1) }
        default: return 0
        }
    }

    func sync() throws {
        try hooks.willWrite("\(url.lastPathComponent)/")
        try DurableFile.syncDirectory(url)
    }

    /// Readable after the first unlock since boot and from then on also behind
    /// the lock screen, where transcription and playback go on. This is iOS's
    /// default; it is set so that an app-wide stricter default cannot break
    /// that. The Mac has no such classes.
    static func protect(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }

    // MARK: Names of files that are not part of the library

    private static let tombstone = TextPattern(#"\.(.+)\.deleting\.[0-9]+(?:\.[0-9]+)?"#)
    /// The names `DurableFile.writeAtomically` and the audio copy use before the final rename.
    private static let ownTemporary = TextPattern(
        #"\..+\.tmp-[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|\.meeting_[^/]*\.copying"#
    )

    /// The original name of a file that a delete has set aside.
    static func originalName(ofTombstone name: String) -> String? { tombstone.wholeMatch(in: name)?[1] }

    static func isOwnTemporary(_ name: String) -> Bool { ownTemporary.wholeMatch(in: name) != nil }
}

/// Written by an earlier version of the app, which removed files for good: after a
/// delete had set them aside and before it saved the list. It goes when the files are
/// gone. It proves that the delete became real, also when it was the last recording: an
/// empty list alone could be a lost one. This version writes it again only when a move
/// to Recently Deleted changes the list while such files are still there.
struct DeletionNote: Codable, Hashable {
    static let name = ".delete-in-progress.json"

    /// Of the library file as the delete saves it.
    var libraryHash: String
    /// The names the files have while they are set aside.
    var files: [String]

    static func hash(_ library: Data) -> String { TextRules.sha256Hex(library) }
}

/// Written before the transcript of a recording changes, removed when its files are settled.
/// It names every file that nothing may need afterwards: the new ones when the change did
/// not become real, the old ones when it did. A start removes those that the recording, still
/// listed, does not use. It is dropped unread when the list was damaged, lost or empty,
/// because such a list cannot tell what is unused.
struct TranscriptFilesNote: Codable, Hashable {
    var recordingID: String
    var files: [String]

    static let prefix = ".transcript-files-"

    static func fileName(recordingID: String) -> String {
        prefix + TextRules.sha256Hex(Data(recordingID.utf8)).prefix(32) + ".json"
    }
}

/// Written before the audio of a capture or an import is copied in, removed after the
/// metadata is saved. It ties a copy that no recording lists to what it was copied from.
struct CommitIntent: Codable, Hashable {
    /// The capture's session ID, or `source(of:)` for an import.
    var sessionID: String
    var recordingID: String
    var audioName: String

    static let prefix = ".meeting-commit-"
    private static let importPrefix = "import:"

    /// Never the name of a capture: those are made of letters, digits and hyphens.
    static func source(of id: ImportID) -> String { importPrefix + id.rawValue }

    /// Nothing of an import outlives the process that ran it, so a copy left by one that was
    /// cut off is never needed again. A capture's folder says whether its copy is.
    var isImport: Bool { Self.isImport(sessionID) }

    static func isImport(_ source: String) -> Bool { source.hasPrefix(importPrefix) }

    static func fileName(sessionID: String) -> String {
        prefix + TextRules.sha256Hex(Data(sessionID.utf8)).prefix(32) + ".json"
    }
}
