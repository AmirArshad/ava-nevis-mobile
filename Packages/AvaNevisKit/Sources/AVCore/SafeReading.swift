import Foundation

/// Something is there and cannot be read now: protected before the first unlock, refused, or a
/// disk error. It says nothing about what is in it, so nothing may be deleted, made anew or
/// started because of it.
public struct NoAccess: Error {
    public var path: String
    public var reason: any Error

    public init(path: String, reason: any Error) {
        self.path = path
        self.reason = reason
    }
}

/// Reading what must not be lost. Every read has three answers: it is not there (`nil`), here are
/// its bytes, which may make no sense, or there is no access.
public extension DurableFile {
    /// `nil`: there is no such file.
    static func contents(of url: URL) throws(NoAccess) -> Data? {
        do { return try Data(contentsOf: url) } catch {
            if isAbsent(url, wantsFolder: false) { return nil }
            throw NoAccess(path: url.lastPathComponent, reason: error)
        }
    }

    /// `nil`: there is no such folder.
    static func names(in folder: URL) throws(NoAccess) -> [String]? {
        do { return try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            if isAbsent(folder, wantsFolder: true) { return nil }
            throw NoAccess(path: folder.lastPathComponent, reason: error)
        }
    }

    /// Asked of the file system itself: how Foundation wraps the reason differs from call to call.
    private static func isAbsent(_ url: URL, wantsFolder: Bool) -> Bool {
        var info = stat()
        // A file where a folder belongs is no folder.
        guard lstat(url.path, &info) != 0 else { return wantsFolder && info.st_mode & S_IFMT == S_IFREG }
        return errno == ENOENT || errno == ENOTDIR
    }
}
