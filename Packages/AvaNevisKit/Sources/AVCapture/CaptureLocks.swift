import AVCore
import Foundation

/// The claims one recorder holds. They tell every other recorder in this process
/// what is in use.
///
/// - The captures folder, for as long as the recorder lives: only its holder
///   starts, recovers, discards or cleans up captures.
/// - A capture folder, for as long as the capture is open: from its start, or
///   from the beginning of its recovery or discard, to its end.
///
/// The claims live in memory, not in file locks. An iOS app is one process, so
/// memory covers every recorder there can be, and a crash clears it by itself.
/// File locks were the first design and were taken out before any device test:
/// Apple documents that iOS terminates a suspended app that still holds a file
/// lock (exception code 0xdead10cc), and a recorder holds its claim for its whole
/// life, also while a recording is paused and the app is suspended.
final class CaptureLocks: @unchecked Sendable {
    /// Names of the lock files of the first design. Nothing creates them now;
    /// recovery still ignores them in folders made by an earlier build.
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

    /// Every claim in the process: the claimed path and who holds it.
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: ObjectIdentifier] = [:]

    private let lock = NSLock()
    private var recorder: String?
    private var captures: [CaptureSessionID: String] = [:]
    private var isDead = false

    deinit { releaseAll() }

    /// True also when this recorder has it already.
    func takeRecorder(in directory: URL) -> Answer {
        lock.withLock {
            guard !isDead else { return .inUse }
            let key = Self.key(directory)
            if recorder == key { return .held }
            if let old = recorder {
                Self.unclaim(old, by: self)
                recorder = nil
            }
            let answer = Self.claim(key, at: directory, by: self)
            if case .held = answer { recorder = key }
            return answer
        }
    }

    func take(_ folder: CaptureFolder) -> Answer {
        lock.withLock {
            guard !isDead else { return .inUse }
            guard captures[folder.id] == nil else { return .inUse }
            let key = Self.key(folder.url)
            let answer = Self.claim(key, at: folder.url, by: self)
            if case .held = answer { captures[folder.id] = key }
            return answer
        }
    }

    func release(_ id: CaptureSessionID) {
        lock.withLock {
            if let key = captures.removeValue(forKey: id) { Self.unclaim(key, by: self) }
        }
    }

    /// What happens when the process dies: every claim goes, nothing else
    /// happens. This object takes none again. For tests, through the recorder.
    func die() {
        lock.withLock {
            isDead = true
            releaseAll()
        }
    }

    private func releaseAll() {
        if let recorder { Self.unclaim(recorder, by: self) }
        recorder = nil
        captures.values.forEach { Self.unclaim($0, by: self) }
        captures = [:]
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func claim(_ key: String, at url: URL, by owner: CaptureLocks) -> Answer {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            // "Cannot be looked at" is not "not there".
            let error = CaptureFileOperations.posixError()
            return [.ENOENT, .ENOTDIR].contains(error.code) ? .gone : .failed(error)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .gone }
        return registryLock.withLock {
            guard registry[key] == nil else { return .inUse }
            registry[key] = ObjectIdentifier(owner)
            return .held
        }
    }

    private static func unclaim(_ key: String, by owner: CaptureLocks) {
        registryLock.withLock {
            if registry[key] == ObjectIdentifier(owner) { registry[key] = nil }
        }
    }
}
