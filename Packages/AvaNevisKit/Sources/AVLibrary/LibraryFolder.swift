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
    case transcriptWritten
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
            modified: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(value.st_mtimespec.tv_nsec),
            inode: UInt64(value.st_ino)
        )
    }

    /// Anything under this name, also a link or a folder.
    func exists(_ name: String) -> Bool {
        var value = stat()
        return lstat(self[name].path, &value) == 0
    }

    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    func text(_ name: String) -> String? {
        guard info(name) != nil, let data = try? Data(contentsOf: self[name]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The bytes of a regular file. Links are not followed. The error says why it failed.
    func contents(_ name: String) throws(POSIXError) -> Data {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Without O_NONBLOCK the open of a pipe would wait for a writer.
        let descriptor = open(self[name].path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw failure() }
        defer { close(descriptor) }
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw failure() }
        guard value.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count == 0 { return data }
            if count > 0 { data.append(contentsOf: buffer[..<count]) } else if errno != EINTR { throw failure() }
        }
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

/// Written before a capture's audio is copied in, removed after the metadata is
/// saved. It ties a copy that no recording lists to its capture.
struct CommitIntent: Codable, Hashable {
    var sessionID: String
    var recordingID: String
    var audioName: String

    static let prefix = ".meeting-commit-"

    static func fileName(sessionID: String) -> String {
        prefix + TextRules.sha256Hex(Data(sessionID.utf8)).prefix(32) + ".json"
    }
}
