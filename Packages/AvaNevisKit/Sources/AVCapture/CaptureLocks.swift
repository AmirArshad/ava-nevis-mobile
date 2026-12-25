import AVCore
import Foundation

/// The locks one recorder holds. They tell every other recorder, in this process or
/// another, what is in use.
///
/// - `<captures>/recorder.lock`, for as long as the recorder lives: only its holder
///   starts, recovers, discards or cleans up captures.
/// - `<capture folder>/capture.lock`, for as long as a capture is open: from its
///   start, or from the beginning of its recovery or discard, to its end.
///
/// The locks are advisory `flock` locks. They belong to the open file, so a second
/// `open` conflicts even inside one process, and the kernel drops them when the
/// process dies (flock(2)). A lock file without a lock means nothing: a crashed
/// capture is unlocked by itself, and the files are never a reason to keep one.
final class CaptureLocks: @unchecked Sendable {
    static let recorderFileName = "recorder.lock"
    static let captureFileName = "capture.lock"

    enum Answer {
        case held
        /// Somebody holds it, perhaps this recorder itself.
        case inUse
        /// The folder is not there any more.
        case gone
        case failed(any Error)
    }

    private let lock = NSLock()
    private var recorder: Int32?
    private var captures: [CaptureSessionID: Int32] = [:]
    private var isDead = false

    deinit { closeAll() }

    /// True also when this recorder has it already.
    func takeRecorder(in directory: URL) -> Answer {
        lock.withLock {
            guard !isDead else { return .inUse }
            let url = directory.appendingPathComponent(Self.recorderFileName)
            if let fd = recorder {
                if Self.isStill(fd, at: url) { return .held }
                // The whole folder was replaced under us; the lock guards nothing now.
                close(fd)
                recorder = nil
            }
            return Self.open(url) { recorder = $0 }
        }
    }

    func take(_ folder: CaptureFolder) -> Answer {
        lock.withLock {
            guard !isDead else { return .inUse }
            guard captures[folder.id] == nil else { return .inUse }
            return Self.open(folder.url.appendingPathComponent(Self.captureFileName)) { captures[folder.id] = $0 }
        }
    }

    func release(_ id: CaptureSessionID) {
        lock.withLock { if let fd = captures.removeValue(forKey: id) { close(fd) } }
    }

    /// What the kernel does when the process dies: every lock goes, nothing else
    /// happens. This object takes none again. For tests, through the recorder.
    func die() {
        lock.withLock {
            isDead = true
            closeAll()
        }
    }

    private func closeAll() {
        if let recorder { close(recorder) }
        recorder = nil
        captures.values.forEach { close($0) }
        captures = [:]
    }

    private static func open(_ url: URL, _ keep: (Int32) -> Void) -> Answer {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            return errno == ENOENT ? .gone : .failed(CaptureFileOperations.posixError())
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            return code == EWOULDBLOCK ? .inUse : .failed(CaptureFileOperations.posixError(code))
        }
        // The holder before us may have deleted the folder between `open` and `flock`.
        guard isStill(fd, at: url) else {
            close(fd)
            return .gone
        }
        CaptureFolder.allowWritingWhileLocked(url)
        keep(fd)
        return .held
    }

    private static func isStill(_ fd: Int32, at url: URL) -> Bool {
        var mine = stat(), there = stat()
        return fstat(fd, &mine) == 0 && lstat(url.path, &there) == 0
            && mine.st_ino == there.st_ino && mine.st_dev == there.st_dev
    }
}
