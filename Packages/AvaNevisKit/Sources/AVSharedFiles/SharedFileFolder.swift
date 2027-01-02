import AVCore
import Foundation

/// The shared folder in the App Group container: implements `SharedFileShelf` for the app
/// and receives copies from the Share Extension.
///
/// Layout under `root`:
/// - `incoming/<id>/` — staging area while a copy is being made (never listed).
/// - `waiting/<id>/` — committed waiting copies (`file/<safeName>`, `note.json`, optional `shown`).
/// - `removing/<id>-<uuid>/` — atomically unlinked items being deleted.
///
/// Every folder is excluded from device backups and protected with
/// `completeUntilFirstUserAuthentication`. No file locks are ever taken (0xdead10cc).
public final class SharedFileFolder: SharedFileShelf, @unchecked Sendable {
    /// Kept free on the volume when a real copy (not a clone) is needed.
    public static let storageReserve: Int64 = 200_000_000
    /// Incoming remains whose newest change is further than this from now (in either direction
    /// of the clock) are treated as abandoned and removed at clean-up.
    public static let unfinishedAgeLimit: TimeInterval = 3600

    /// Checkpoints for fault-injection tests simulating a process kill at every step.
    enum Step: Hashable, Sendable {
        case incomingFolderCreated
        case fileCopied
        case fileSynced
        case noteWritten
        case committed
        case movedToRemoving
        case removed
    }

    private struct Note: Codable, Hashable {
        var id: ImportID
        var fileName: String
        var byteCount: Int64
        var receivedAt: Date
    }

    private static let incomingName = "incoming"
    private static let waitingName = "waiting"
    private static let removingName = "removing"
    private static let fileFolderName = "file"
    private static let noteName = "note.json"
    private static let shownName = "shown"

    public let root: URL
    private let storage: any FreeStorageProvider
    private let now: @Sendable () -> Date
    private let allowClone: Bool
    private let chunkSize: Int
    private let onStep: (@Sendable (Step) async throws -> Void)?
    private let broadcaster = Broadcaster<Void>()
    private var notifier: DarwinNotifier?

    public convenience init(
        root: URL,
        storage: any FreeStorageProvider = VolumeFreeStorage(),
        notificationName: String? = nil
    ) {
        self.init(
            root: root,
            storage: storage,
            now: { Date() },
            allowClone: true,
            chunkSize: 262_144,
            notificationName: notificationName,
            onStep: nil
        )
    }

    init(
        root: URL,
        storage: any FreeStorageProvider = VolumeFreeStorage(),
        now: @escaping @Sendable () -> Date = { Date() },
        allowClone: Bool = true,
        chunkSize: Int = 262_144,
        notificationName: String? = nil,
        onStep: (@Sendable (Step) async throws -> Void)? = nil
    ) {
        self.root = root
        self.storage = storage
        self.now = now
        self.allowClone = allowClone
        self.chunkSize = max(1, chunkSize)
        self.onStep = onStep
        let name = notificationName ?? DarwinNotifier.name(for: root)
        self.notifier = DarwinNotifier(name: name) { [weak broadcaster] in
            broadcaster?.send(())
        }
    }

    /// The shared folder URL inside an App Group container, or `nil` when the group is unavailable.
    public static func containerURL(forAppGroup groupIdentifier: String, fileManager: FileManager = .default) -> URL? {
        fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
            .appendingPathComponent("SharedFiles", isDirectory: true)
    }

    /// The folder of an App Group, or `nil` when the build has none.
    ///
    /// Both processes listen under the name of the group. A name made of the path could differ:
    /// how the system writes it depends on whether the folder exists already.
    public convenience init?(appGroup: String) {
        guard !appGroup.isEmpty, let root = Self.containerURL(forAppGroup: appGroup) else { return nil }
        self.init(root: root, notificationName: "\(appGroup).shared-files")
    }

    private var incomingURL: URL { root.appendingPathComponent(Self.incomingName, isDirectory: true) }
    private var waitingURL: URL { root.appendingPathComponent(Self.waitingName, isDirectory: true) }
    private var removingURL: URL { root.appendingPathComponent(Self.removingName, isDirectory: true) }

    // MARK: - Backup exclusion, protection & storage accounting

    /// Sets backup exclusion and file protection on the shared folder if it exists, or creates
    /// nothing if no file has ever been shared. Call at app launch.
    public func ensureProtectedAndExcluded() throws {
        guard let kind = try Self.presentFileType(of: root) else { return }
        guard kind == S_IFDIR else { throw SharedFileShelfError.unsafePath }
        // Every folder is tried, and then the first error is thrown.
        var failure: (any Error)?
        for folder in [root, incomingURL, waitingURL, removingURL] {
            do {
                guard try Self.presentFileType(of: folder) == S_IFDIR else { continue }
                do { try Self.protectAndExclude(folder) } catch {
                    // Gone meanwhile: the Share Extension is another process.
                    if try Self.presentFileType(of: folder) != nil { throw error }
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// Total allocated bytes of regular files inside `root`, without following symlinks.
    public func byteCount() -> Int64 {
        guard Self.fileType(of: root) == S_IFDIR else { return 0 }
        return Self.allocatedBytes(in: root)
    }

    // MARK: - Receiving (Share Extension side)

    /// Copies one regular file into the waiting folder. The source is only read, never modified,
    /// moved, renamed, removed, or hard-linked.
    ///
    /// Returns the committed `SharedFile` only after file, note, and folders are forced to disk
    /// and atomically renamed into `waiting/`. On cancellation or failure before commit, removes
    /// its own incoming folder and leaves nothing behind.
    @discardableResult
    public func receive(
        from source: URL,
        suggestedName: String? = nil,
        id: ImportID = ImportID(),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws(SharedFileReceiveError) -> SharedFile {
        guard Self.isSafeID(id.rawValue) else { throw .notCopied }
        if Task.isCancelled { throw .cancelled }

        // Open source without following symlinks and without blocking on FIFOs.
        let srcFD = source.withUnsafeFileSystemRepresentation { rep -> Int32 in
            guard let rep else { return -1 }
            return open(rep, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard srcFD >= 0 else {
            let code = errno
            if code == ELOOP || code == EISDIR { throw .unsupported }
            throw .notReadable
        }
        defer { close(srcFD) }

        var initialStat = stat()
        guard fstat(srcFD, &initialStat) == 0 else { throw .notReadable }
        guard (initialStat.st_mode & S_IFMT) == S_IFREG else { throw .unsupported }
        let initialSize = Int64(initialStat.st_size)
        guard initialSize > 0 else { throw .unsupported }

        let safeName = SafeFileName.sanitize(suggestedName ?? source.lastPathComponent)
        let receivedAt = now()

        do {
            try ensureBaseFolders()
        } catch {
            throw Self.mapWriteError(error)
        }

        let itemIncoming = incomingURL.appendingPathComponent(id.rawValue, isDirectory: true)
        let fileDir = itemIncoming.appendingPathComponent(Self.fileFolderName, isDirectory: true)
        let destFile = fileDir.appendingPathComponent(safeName, isDirectory: false)
        let noteFile = itemIncoming.appendingPathComponent(Self.noteName, isDirectory: false)
        let itemWaiting = waitingURL.appendingPathComponent(id.rawValue, isDirectory: true)

        var committed = false
        defer {
            if !committed {
                Self.removeTreeWithoutFollowingSymlinks(at: itemIncoming)
            }
        }

        do {
            try DurableFile.createDirectory(fileDir)
            try Self.protectAndExclude(itemIncoming)
            try Self.protectAndExclude(fileDir)
            try await runStep(.incomingFolderCreated)

            // Try APFS copy-on-write clone first; fall back to chunked copy.
            let cloned = try cloneIfPossible(
                srcFD: srcFD,
                initialStat: initialStat,
                into: fileDir,
                name: safeName,
                destFile: destFile
            )
            if cloned {
                // A clone has the dates of its original too. With one far from now the clean-up of
                // the app would take the copy for an abandoned one. A lock would refuse the change.
                chflags(destFile.path, 0)
                utimes(destFile.path, nil)
                progress(1.0)
            } else {
                try copyInChunks(
                    srcFD: srcFD,
                    initialStat: initialStat,
                    to: destFile,
                    progress: progress
                )
            }
            try await runStep(.fileCopied)

            // Force media file to disk and protect it.
            // A clone of a locked file is locked too, and could never be removed.
            chflags(destFile.path, 0)
            chmod(destFile.path, 0o644)
            try DurableFile.sync(destFile)
            Self.protect(destFile)
            try await runStep(.fileSynced)

            // Write note atomically and force incoming folder to disk.
            let note = Note(id: id, fileName: safeName, byteCount: initialSize, receivedAt: receivedAt)
            try DurableFile.writeAtomically(JSONEncoder().encode(note), to: noteFile)
            Self.protect(noteFile)
            try DurableFile.syncDirectory(fileDir)
            try DurableFile.syncDirectory(itemIncoming)
            try await runStep(.noteWritten)

            if Task.isCancelled { throw SharedFileReceiveError.cancelled }

            // Verify waiting folder is still safe (not replaced by a symlink).
            try Self.assertNotSymlink(root)
            try Self.assertNotSymlink(waitingURL)

            // Single atomic step: incoming/<id> -> waiting/<id>.
            guard rename(itemIncoming.path, itemWaiting.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            committed = true
            do {
                try DurableFile.syncDirectory(waitingURL)
            } catch {
                // The person is told that nothing was kept, so nothing may be.
                takeBack(itemWaiting)
                throw error
            }
            try await runStep(.committed)
            // Cancelled in the last moment: the person expects nothing to wait.
            if Task.isCancelled {
                takeBack(itemWaiting)
                throw SharedFileReceiveError.cancelled
            }

            notifier?.post()
            broadcaster.send(())

            let waitingMedia = itemWaiting
                .appendingPathComponent(Self.fileFolderName, isDirectory: true)
                .appendingPathComponent(safeName, isDirectory: false)
            return SharedFile(id: id, file: waitingMedia, byteCount: initialSize, receivedAt: receivedAt, isNew: true)
        } catch let error as SharedFileReceiveError {
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw Self.mapWriteError(error)
        }
    }

    /// Out of the list in one step and only then deleted, as in `remove`: the system can end the
    /// extension in between, and the next clean-up finishes what is in `removing/`.
    private func takeBack(_ item: URL) {
        let claimed = removingURL.appendingPathComponent("\(item.lastPathComponent)-\(UUID().uuidString.lowercased())", isDirectory: false)
        guard rename(item.path, claimed.path) == 0 else { return Self.removeTreeWithoutFollowingSymlinks(at: item) }
        try? DurableFile.syncDirectory(waitingURL)
        Self.removeTreeWithoutFollowingSymlinks(at: claimed)
    }

    // MARK: - SharedFileShelf (App side)

    public func files() async throws -> [SharedFile] {
        guard let rootType = Self.fileType(of: root) else {
            if errno == ENOENT { return [] }
            throw SharedFileShelfError.notReadable
        }
        guard rootType == S_IFDIR else { throw SharedFileShelfError.unsafePath }

        guard let waitingType = Self.fileType(of: waitingURL) else {
            if errno == ENOENT { return [] }
            throw SharedFileShelfError.notReadable
        }
        guard waitingType == S_IFDIR else { throw SharedFileShelfError.unsafePath }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: waitingURL.path)
        } catch {
            throw SharedFileShelfError.notReadable
        }

        let decoder = JSONDecoder()
        var found: [SharedFile] = []
        for entry in entries where !entry.hasPrefix(".") && Self.isSafeID(entry) {
            let itemDir = waitingURL.appendingPathComponent(entry, isDirectory: false)
            guard Self.fileType(of: itemDir) == S_IFDIR else { continue }

            guard let (note, mediaURL) = try Self.contents(of: itemDir, id: entry, decoder) else { continue }

            let shownURL = itemDir.appendingPathComponent(Self.shownName, isDirectory: false)
            let isNew = Self.fileType(of: shownURL) != S_IFREG

            found.append(SharedFile(
                id: note.id,
                file: mediaURL,
                byteCount: note.byteCount,
                receivedAt: note.receivedAt,
                isNew: isNew
            ))
        }

        return found.sorted {
            if $0.receivedAt != $1.receivedAt { return $0.receivedAt > $1.receivedAt }
            return $0.id.rawValue > $1.id.rawValue
        }
    }

    /// The note and the copy. A copy whose note is damaged or cannot be read now is shown with what the file itself
    /// says: it must not stay on the phone unseen. `nil` when there is no copy.
    private static func contents(of itemDir: URL, id: String, _ decoder: JSONDecoder) throws -> (Note, URL)? {
        let fileDir = itemDir.appendingPathComponent(fileFolderName, isDirectory: false)
        guard fileType(of: fileDir) == S_IFDIR else { return nil }

        let noteURL = itemDir.appendingPathComponent(noteName, isDirectory: false)
        if fileType(of: noteURL) == S_IFREG, let data = try? Data(contentsOf: noteURL) {
            if let note = try? decoder.decode(Note.self, from: data), note.id.rawValue == id,
               !note.fileName.isEmpty, !note.fileName.utf8.contains(UInt8(ascii: "/")), note.fileName != ".", note.fileName != ".."
            {
                let media = fileDir.appendingPathComponent(note.fileName, isDirectory: false)
                if fileType(of: media) == S_IFREG { return (note, media) }
            }
        }

        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: fileDir.path) } catch {
            guard fileType(of: fileDir) != nil else { return nil }
            throw SharedFileShelfError.notReadable
        }
        for name in names.sorted() {
            let media = fileDir.appendingPathComponent(name, isDirectory: false)
            var file = stat(), folder = stat()
            guard lstat(media.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, lstat(itemDir.path, &folder) == 0 else { continue }
            let received = Date(timeIntervalSince1970: TimeInterval(folder.st_birthtimespec.tv_sec))
            return (Note(id: ImportID(rawValue: id), fileName: name, byteCount: Int64(file.st_size), receivedAt: received), media)
        }
        return nil
    }

    public func changes() async -> AsyncStream<Void> {
        broadcaster.stream()
    }

    public func markShown(_ ids: Set<ImportID>) async {
        guard !ids.isEmpty,
              Self.fileType(of: root) == S_IFDIR,
              Self.fileType(of: waitingURL) == S_IFDIR
        else { return }

        for id in ids where Self.isSafeID(id.rawValue) {
            let itemDir = waitingURL.appendingPathComponent(id.rawValue, isDirectory: false)
            guard Self.fileType(of: itemDir) == S_IFDIR else { continue }
            let shownURL = itemDir.appendingPathComponent(Self.shownName, isDirectory: false)
            if Self.fileType(of: shownURL) == S_IFREG { continue }
            try? DurableFile.writeAtomically(Data(), to: shownURL)
            Self.protect(shownURL)
        }
    }

    public func remove(_ id: ImportID) async throws {
        guard Self.isSafeID(id.rawValue) else { throw SharedFileShelfError.unsafePath }
        guard let rootType = Self.fileType(of: root) else {
            if errno == ENOENT { return }
            throw SharedFileShelfError.notRemoved
        }
        guard rootType == S_IFDIR else { throw SharedFileShelfError.unsafePath }

        guard let waitingType = Self.fileType(of: waitingURL) else {
            if errno == ENOENT { return }
            throw SharedFileShelfError.notRemoved
        }
        guard waitingType == S_IFDIR else { throw SharedFileShelfError.unsafePath }

        let target = waitingURL.appendingPathComponent(id.rawValue, isDirectory: false)
        guard let targetType = Self.fileType(of: target) else {
            if errno == ENOENT { return }
            throw SharedFileShelfError.notRemoved
        }
        guard targetType == S_IFDIR else { throw SharedFileShelfError.unsafePath }

        try Self.assertNotSymlink(removingURL)
        try DurableFile.createDirectory(removingURL)
        try? Self.protectAndExclude(removingURL)

        let stagedRemoval = removingURL.appendingPathComponent("\(id.rawValue)-\(UUID().uuidString.lowercased())", isDirectory: false)
        guard rename(target.path, stagedRemoval.path) == 0 else {
            if errno == ENOENT { return }
            throw SharedFileShelfError.notRemoved
        }
        do {
            try DurableFile.syncDirectory(waitingURL)
        } catch {
            // Rename succeeded, so the item is no longer in waiting/; still surface sync error
            // only if the file were somehow still in waiting/.
            if Self.fileType(of: target) != nil { throw SharedFileShelfError.notRemoved }
        }
        try await runStep(.movedToRemoving)

        Self.removeTreeWithoutFollowingSymlinks(at: stagedRemoval)
        if Self.fileType(of: stagedRemoval) != nil {
            // Something is left. It goes back where it is seen and can be removed again. When not
            // even that works, the next clean-up finishes it. No change is announced: who reads the
            // folder again would remove it again, without end.
            if rename(stagedRemoval.path, target.path) == 0 { try? DurableFile.syncDirectory(waitingURL) }
            throw SharedFileShelfError.notRemoved
        }
        try? DurableFile.syncDirectory(removingURL)
        try await runStep(.removed)

        notifier?.post()
        broadcaster.send(())
    }

    public func removeUnfinished() async {
        guard Self.fileType(of: root) == S_IFDIR else { return }

        // 1. Finish any half-removed items in removing/.
        if Self.fileType(of: removingURL) == S_IFDIR,
           let entries = try? FileManager.default.contentsOfDirectory(atPath: removingURL.path)
        {
            for entry in entries {
                let item = removingURL.appendingPathComponent(entry, isDirectory: false)
                Self.removeTreeWithoutFollowingSymlinks(at: item)
            }
            try? DurableFile.syncDirectory(removingURL)
        }

        // 2. Remove incoming items whose newest change is > 1 hour away from now in either direction.
        if Self.fileType(of: incomingURL) == S_IFDIR,
           let entries = try? FileManager.default.contentsOfDirectory(atPath: incomingURL.path)
        {
            let reference = now()
            var removedAny = false
            for entry in entries {
                let item = incomingURL.appendingPathComponent(entry, isDirectory: false)
                let newest = Self.newestModificationDate(in: item)
                if let newest, abs(reference.timeIntervalSince(newest)) > Self.unfinishedAgeLimit {
                    // Out of the way in one step first: a suspended extension that wakes up now
                    // must not put a half deleted copy into the list.
                    let claimed = removingURL.appendingPathComponent("\(entry)-\(UUID().uuidString.lowercased())", isDirectory: false)
                    // A link in place of removing/ would take the copy elsewhere, to be deleted there.
                    guard (try? Self.assertNotSymlink(removingURL)) != nil,
                          (try? DurableFile.createDirectory(removingURL)) != nil,
                          rename(item.path, claimed.path) == 0
                    else { continue }
                    Self.removeTreeWithoutFollowingSymlinks(at: claimed)
                    removedAny = true
                }
            }
            if removedAny {
                try? DurableFile.syncDirectory(incomingURL)
            }
        }
    }

    // MARK: - Cloning and chunked copy

    private func cloneIfPossible(
        srcFD: Int32,
        initialStat: stat,
        into fileDir: URL,
        name: String,
        destFile: URL
    ) throws -> Bool {
        guard allowClone else { return false }
        // Such a clone is only whole with its flag, and the flags are cleared. A copy is read out.
        guard initialStat.st_flags & UInt32(UF_COMPRESSED) == 0 else { return false }
        let dirFD = fileDir.withUnsafeFileSystemRepresentation { rep -> Int32 in
            guard let rep else { return -1 }
            return open(rep, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard dirFD >= 0 else { return false }
        defer { close(dirFD) }

        let rc = name.withCString { cName in
            fclonefileat(srcFD, dirFD, cName, 0)
        }
        guard rc == 0 else { return false }

        // Verify source did not change during clone and destination is a distinct regular file.
        var afterSrc = stat()
        var destStat = stat()
        guard fstat(srcFD, &afterSrc) == 0,
              Self.sameFileState(initialStat, afterSrc),
              lstat(destFile.path, &destStat) == 0,
              (destStat.st_mode & S_IFMT) == S_IFREG,
              destStat.st_size == initialStat.st_size,
              destStat.st_nlink == 1,
              destStat.st_ino != initialStat.st_ino
        else {
            unlink(destFile.path)
            if fstat(srcFD, &afterSrc) != 0 || !Self.sameFileState(initialStat, afterSrc) {
                throw SharedFileReceiveError.changed
            }
            return false
        }
        return true
    }

    private func copyInChunks(
        srcFD: Int32,
        initialStat: stat,
        to destFile: URL,
        progress: @Sendable (Double) -> Void
    ) throws {
        let initialSize = Int64(initialStat.st_size)

        // Check free space (leaving 200 MB reserve). Unknown free space never refuses.
        if let free = storage.freeBytes(at: root) {
            let needed = initialSize + Self.storageReserve
            if free < needed {
                throw SharedFileReceiveError.notEnoughSpace(needed: needed)
            }
        }

        let dstFD = destFile.withUnsafeFileSystemRepresentation { rep -> Int32 in
            guard let rep else { return -1 }
            return open(rep, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        }
        guard dstFD >= 0 else {
            throw Self.mapWriteError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        defer { close(dstFD) }

        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var totalWritten: Int64 = 0
        var lastReportedPercent = -1

        while true {
            if Task.isCancelled { throw SharedFileReceiveError.cancelled }

            let nRead = buffer.withUnsafeMutableBytes { ptr -> Int in
                while true {
                    let r = read(srcFD, ptr.baseAddress, chunkSize)
                    if r < 0 && errno == EINTR { continue }
                    return r
                }
            }
            if nRead < 0 {
                throw SharedFileReceiveError.notReadable
            }
            if nRead == 0 {
                break
            }

            totalWritten += Int64(nRead)
            if totalWritten > initialSize {
                throw SharedFileReceiveError.changed
            }

            var writtenInChunk = 0
            while writtenInChunk < nRead {
                if Task.isCancelled { throw SharedFileReceiveError.cancelled }
                let nWritten = buffer.withUnsafeBytes { ptr -> Int in
                    while true {
                        let w = write(dstFD, ptr.baseAddress! + writtenInChunk, nRead - writtenInChunk)
                        if w < 0 && errno == EINTR { continue }
                        return w
                    }
                }
                if nWritten < 0 {
                    let code = errno
                    if code == ENOSPC || code == EDQUOT {
                        throw SharedFileReceiveError.notEnoughSpace(needed: nil)
                    }
                    throw SharedFileReceiveError.notCopied
                }
                guard nWritten > 0 else { throw SharedFileReceiveError.notCopied }
                writtenInChunk += nWritten
            }

            let percent = Int((Double(totalWritten) / Double(initialSize) * 100).rounded(.down))
            if percent > lastReportedPercent {
                lastReportedPercent = percent
                progress(min(1.0, Double(totalWritten) / Double(initialSize)))
            }
        }

        guard totalWritten == initialSize else {
            throw SharedFileReceiveError.changed
        }

        var afterSrc = stat()
        guard fstat(srcFD, &afterSrc) == 0, Self.sameFileState(initialStat, afterSrc) else {
            throw SharedFileReceiveError.changed
        }
    }

    // MARK: - Helpers

    private func ensureBaseFolders() throws {
        try Self.assertNotSymlink(root)
        try DurableFile.createDirectory(root)
        try Self.protectAndExclude(root)

        for sub in [incomingURL, waitingURL, removingURL] {
            try Self.assertNotSymlink(sub)
            try DurableFile.createDirectory(sub)
            try Self.protectAndExclude(sub)
        }
    }

    private func runStep(_ step: Step) async throws {
        if let onStep { try await onStep(step) }
    }

    private static func sameFileState(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
            && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }

    private static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0 == "\0" }
    }

    /// `nil` when `lstat` fails (check `errno`). Never follows symlinks.
    private static func fileType(of url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    /// `nil` only when there is nothing. Any other failure to look is thrown: it says
    /// nothing about whether there is something.
    private static func presentFileType(of url: URL) throws -> mode_t? {
        if let kind = fileType(of: url) { return kind }
        guard errno == ENOENT else { throw SharedFileShelfError.notReadable }
        return nil
    }

    private static func assertNotSymlink(_ url: URL) throws {
        if let kind = fileType(of: url), kind != S_IFDIR {
            throw SharedFileShelfError.unsafePath
        }
    }

    private static func protectAndExclude(_ url: URL) throws {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
        protect(url)
    }

    private static func protect(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    private static func mapWriteError(_ error: any Error) -> SharedFileReceiveError {
        if let receive = error as? SharedFileReceiveError { return receive }
        if isOutOfSpace(error) { return .notEnoughSpace(needed: nil) }
        if error is CancellationError { return .cancelled }
        return .notCopied
    }

    /// Recursively removes `url` without ever following a symbolic link.
    private static func removeTreeWithoutFollowingSymlinks(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        // A clone of a locked file keeps its lock when the copying was cut off.
        if info.st_flags != 0 { lchflags(url.path, 0) }
        if (info.st_mode & S_IFMT) != S_IFDIR {
            unlink(url.path)
            return
        }
        guard let dir = opendir(url.path) else { return }
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let child = url.appendingPathComponent(name, isDirectory: false)
            removeTreeWithoutFollowingSymlinks(at: child)
        }
        closedir(dir)
        rmdir(url.path)
    }

    /// Newest `mtime` of `url` and all descendants without following symlinks.
    private static func newestModificationDate(in url: URL) -> Date? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        var newest = Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        guard (info.st_mode & S_IFMT) == S_IFDIR, let dir = opendir(url.path) else { return newest }
        defer { closedir(dir) }
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let child = url.appendingPathComponent(name, isDirectory: false)
            if let childDate = newestModificationDate(in: child), childDate > newest {
                newest = childDate
            }
        }
        return newest
    }

    /// Total allocated bytes of regular files under `url`, without following symlinks.
    private static func allocatedBytes(in url: URL) -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFREG {
            return Int64(info.st_blocks) * 512
        }
        guard kind == S_IFDIR, let dir = opendir(url.path) else { return 0 }
        defer { closedir(dir) }
        var total: Int64 = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            total += allocatedBytes(in: url.appendingPathComponent(name, isDirectory: false))
        }
        return total
    }
}

/// Used when the build has no App Group container. The app still runs, and the waiting list
/// reports that the folder cannot be read instead of claiming nothing waits.
public struct UnavailableSharedFileShelf: SharedFileShelf {
    public init() {}

    public func files() async throws -> [SharedFile] { throw SharedFileShelfError.unavailable }
    public func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    public func markShown(_ ids: Set<ImportID>) async {}
    public func remove(_ id: ImportID) async throws { throw SharedFileShelfError.unavailable }
    public func removeUnfinished() async {}
}
