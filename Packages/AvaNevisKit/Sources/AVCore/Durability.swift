import Foundation

/// The file operations every module uses when data must survive a crash or a
/// power cut. One implementation, so the rules are the same everywhere.
public enum DurableFile {
    public enum Failure: Error, Hashable, Sendable {
        case open(path: String, errno: Int32)
        case sync(path: String, errno: Int32)
    }

    /// Forces a file's contents to the storage device. On Apple systems a plain
    /// `fsync` may stop at the drive's cache, so this asks for `F_FULLFSYNC` and
    /// falls back to `fsync` where the volume does not support it.
    public static func sync(fileDescriptor fd: Int32, path: String = "") throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        if fsync(fd) == 0 { return }
        throw Failure.sync(path: path, errno: errno)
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

    /// Writes `data` so that the file at `url` is either the old content or the
    /// new, never a mix: temporary file in the same folder, sync, rename, sync
    /// the folder.
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw Failure.open(path: temporary.lastPathComponent, errno: errno) }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
                    }
                    offset += written
                }
            }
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
    /// One `<session>.capture` folder per unfinished capture.
    public var captures: URL { root.appendingPathComponent("captures", isDirectory: true) }
    /// Verified, installed models. Always left out of device backups.
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    /// Downloads being staged and verified. Always left out of device backups.
    public var modelStaging: URL { root.appendingPathComponent("model-staging", isDirectory: true) }
    /// The transcription queue's jobs and checkpoints.
    public var transcriptionJobs: URL { root.appendingPathComponent("transcription-jobs", isDirectory: true) }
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
