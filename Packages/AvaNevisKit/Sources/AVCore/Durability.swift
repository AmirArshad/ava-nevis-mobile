import CryptoKit
import Foundation

/// The file operations every module uses when data must survive a crash or a
/// power cut. One implementation, so the rules are the same everywhere.
public enum DurableFile {
    public enum Failure: Error, Hashable, Sendable {
        case open(path: String, errno: Int32)
        case sync(path: String, errno: Int32)
        case makeDirectory(path: String, errno: Int32)
    }

    /// Forces a file's contents to the storage device. On Apple systems a plain
    /// `fsync` may stop at the drive's cache (fsync(2)), so this asks for
    /// `F_FULLFSYNC` and falls back to `fsync` only where the volume does not
    /// support it. Any other error is thrown: after a failed flush the data may be
    /// lost, and an `fsync` that then succeeds would hide it.
    public static func sync(fileDescriptor fd: Int32, path: String = "") throws {
        try sync(
            path: path,
            full: { fcntl(fd, F_FULLFSYNC) == 0 ? 0 : errno },
            plain: { fsync(fd) == 0 ? 0 : errno }
        )
    }

    /// The errors of `F_FULLFSYNC` that say "not supported here".
    ///
    /// fcntl(2) says that it is implemented on HFS, FAT, UDF and APFS only and does
    /// not name the error of other file systems. `ENOTSUP` ("operation not
    /// supported") was seen on this system's devfs. `ENOTTY` is the general answer
    /// to a control request that a file system does not know (ioctl(2)). `EINVAL` is
    /// fsync(2)'s word for a file type that cannot be synced; `fsync` then says it
    /// again and it is thrown. `EIO`, `ENOSPC`, `EBADF`, `ENXIO` and `ENODEV` (the
    /// device is gone) are real failures.
    static let fullSyncUnsupported: Set<Int32> = [ENOTSUP, ENOTTY, EINVAL]

    /// The rule without the system calls, for tests. Both return 0 or an `errno`.
    static func sync(path: String, full: () -> Int32, plain: () -> Int32) throws {
        func uninterrupted(_ call: () -> Int32) -> Int32 {
            while true {
                let code = call()
                if code != EINTR { return code }
            }
        }
        var code = uninterrupted(full)
        if fullSyncUnsupported.contains(code) { code = uninterrupted(plain) }
        guard code == 0 else { throw Failure.sync(path: path, errno: code) }
    }

    public static func sync(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw Failure.open(path: url.lastPathComponent, errno: errno) }
        defer { close(fd) }
        try sync(fileDescriptor: fd, path: url.lastPathComponent)
    }

    /// Forces a directory entry (a new file, a rename, a delete) to disk.
    public static func syncDirectory(_ url: URL) throws {
        try sync(url)
    }

    /// Makes a directory and the missing ones above it, and forces each new entry
    /// to disk by syncing its parent. Without that a power cut can take away the
    /// folder with everything in it. Does nothing when the directory exists.
    public static func createDirectory(_ url: URL) throws {
        var info = stat()
        if stat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw Failure.makeDirectory(path: url.lastPathComponent, errno: ENOTDIR)
            }
            return
        }
        guard errno == ENOENT else { throw Failure.makeDirectory(path: url.lastPathComponent, errno: errno) }
        let parent = url.deletingLastPathComponent()
        guard parent.path != url.path else { throw Failure.makeDirectory(path: url.path, errno: ENOENT) }
        try createDirectory(parent)
        guard mkdir(url.path, 0o755) == 0 else {
            let code = errno
            // Somebody else was faster.
            if code == EEXIST, stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                return try syncDirectory(parent)
            }
            throw Failure.makeDirectory(path: url.lastPathComponent, errno: code)
        }
        do {
            try syncDirectory(parent)
        } catch {
            // Otherwise the next call would find it and never force it to disk.
            rmdir(url.path)
            throw error
        }
    }

    /// SHA-256 of a file's bytes, in hexadecimal. Reads the whole file, in small parts.
    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hasher.update(data: data)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `data` so that the file at `url` is either the old content or the
    /// new, never a mix: temporary file in the same folder, sync, rename, sync
    /// the folder.
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw Failure.open(path: temporary.lastPathComponent, errno: errno) }
        do {
            try writeAll(data, path: temporary.path) { write(fd, $0.baseAddress, $0.count) }
            try sync(fileDescriptor: fd, path: temporary.lastPathComponent)
            close(fd)
        } catch {
            close(fd)
            unlink(temporary.path)
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
        }
        try syncDirectory(directory)
    }

    /// The name of the file that `writeAtomically` was writing when the app ended, for one of its
    /// temporary files. `nil` for every other name, also for one that only looks similar.
    public static func target(ofTemporary name: String) -> String? {
        guard name.hasPrefix("."), let end = name.range(of: ".tmp-", options: .backwards) else { return nil }
        let id = String(name[end.upperBound...]), target = name[..<end.lowerBound].dropFirst()
        return UUID(uuidString: id)?.uuidString == id && !target.isEmpty ? String(target) : nil
    }

    /// The loop around `write(2)` without the system call, for tests. `write` answers
    /// like the system call, with the error in `errno`.
    static func writeAll(_ data: Data, path: String, write: (UnsafeRawBufferPointer) -> Int) throws {
        try data.withUnsafeBytes { buffer in
            var rest = buffer[...]
            while !rest.isEmpty {
                let written = write(UnsafeRawBufferPointer(rebasing: rest))
                if written < 0 {
                    if errno == EINTR { continue }
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
                }
                // No error, and no progress either: trying again could go on for ever.
                guard written > 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: POSIXError(.EIO)])
                }
                rest = rest.dropFirst(written)
            }
        }
    }
}

/// An error of a module of its own that has an `errno` in it. For callers that know the module
/// only by its interface, as the recorder and AVImport know the encoder.
public protocol SystemErrorCarrying: Error {
    var systemErrorCode: Int32? { get }
}

/// The `errno` behind an error, however it was wrapped.
public func underlyingErrno(_ error: any Error) -> Int32? { underlyingErrno(error, depth: 0) }

private func underlyingErrno(_ error: any Error, depth: Int) -> Int32? {
    // Not `POSIXError.code`: that stops the app for a number without a name, 0 for example.
    if let error = error as? POSIXError { return Int32((error as NSError).code) }
    if let error = error as? DurableFile.Failure {
        switch error {
        case .open(_, let code), .sync(_, let code), .makeDirectory(_, let code): return code
        }
    }
    if let error = error as? any SystemErrorCarrying { return error.systemErrorCode }
    let error = error as NSError
    if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
    if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return ENOSPC }
    // An error can name itself as its cause.
    guard depth < 8, let underlying = error.userInfo[NSUnderlyingErrorKey] as? any Error else { return nil }
    return underlyingErrno(underlying, depth: depth + 1)
}

public func isOutOfSpace(_ error: any Error) -> Bool {
    let code = underlyingErrno(error)
    return code == ENOSPC || code == EDQUOT
}

/// Sends each value to every subscriber. The building block behind the
/// "a new stream for each caller" functions of the service protocols.
public final class Broadcaster<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]

    public init() {}

    /// A new stream. `initial`, when given, is delivered first.
    public func stream(initial: Value? = nil, bufferingNewest limit: Int = 64) -> AsyncStream<Value> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(limit))
        if let initial { continuation.yield(initial) }
        lock.lock()
        continuations[id] = continuation
        lock.unlock()
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.continuations[id] = nil
            self.lock.unlock()
        }
        return stream
    }

    public func send(_ value: Value) {
        lock.lock()
        let targets = Array(continuations.values)
        lock.unlock()
        for continuation in targets { continuation.yield(value) }
    }

    public func finish() {
        lock.lock()
        let targets = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in targets { continuation.finish() }
    }
}

/// Where the app keeps its files. Everything private sits under Application
/// Support; only `exports` is in Documents, which the Files app shows.
public struct AppDirectories: Hashable, Sendable {
    /// The private root, for example `<Application Support>/AvaNevis`.
    public var root: URL
    /// The folder the Files app shows, for example `<Documents>/Exports`.
    public var exports: URL

    public init(root: URL, exports: URL) {
        self.root = root
        self.exports = exports
    }

    /// `meetings.json` and `meeting_<id>.*`, as on desktop.
    public var recordings: URL { root.appendingPathComponent("recordings", isDirectory: true) }
    /// Recordings the user deleted, kept for `RecentlyDeleted.keepingTime`, one folder each.
    ///
    /// Beside the recordings folder and never inside it. Both are on one volume, so a
    /// move between them is a rename. And the recordings folder stays exactly a desktop
    /// library: should it ever be exchanged with the desktop, that sees whole recordings
    /// only. It would import the audio of a deleted one as a new recording, and judge its
    /// files as leftovers by its own rules.
    public var recentlyDeleted: URL { root.appendingPathComponent("recently-deleted", isDirectory: true) }
    /// One `<session>.capture` folder per unfinished capture.
    public var captures: URL { root.appendingPathComponent("captures", isDirectory: true) }
    /// The files of an import that is running, and copies that Photos handed over for one.
    /// Never inside `captures`: everything there is offered for recovery. Emptied at launch.
    public var importStaging: URL { root.appendingPathComponent("import-staging", isDirectory: true) }
    /// Verified, installed models. Always left out of device backups.
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    /// Downloads being staged and verified. Always left out of device backups.
    public var modelStaging: URL { root.appendingPathComponent("model-staging", isDirectory: true) }
    /// The transcription queue's jobs and checkpoints.
    public var transcriptionJobs: URL { root.appendingPathComponent("transcription-jobs", isDirectory: true) }
    /// The order of all model work, one small file for each job. Always left out of device backups.
    public var workQueue: URL { root.appendingPathComponent("work-queue", isDirectory: true) }
    /// The disposable search index.
    public var search: URL { root.appendingPathComponent("search", isDirectory: true) }

    /// The standard places inside the app's container.
    public static func standard(fileManager: FileManager = .default) throws -> AppDirectories {
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let documents = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return AppDirectories(
            root: support.appendingPathComponent("AvaNevis", isDirectory: true),
            exports: documents.appendingPathComponent("Exports", isDirectory: true)
        )
    }
}
