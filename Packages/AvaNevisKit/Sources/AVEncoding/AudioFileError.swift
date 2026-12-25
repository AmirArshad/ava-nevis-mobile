import Foundation

/// What can go wrong when AVEncoding writes, reads or exports an audio file.
/// Names are file names, never full paths, so an error can be shown or logged.
public enum AudioFileError: Error, Hashable, Sendable {
    /// There is no file at the given place.
    case notFound(name: String)
    /// A file is already at the place where a new one was to be written.
    case alreadyExists(name: String)
    /// The system refused to open or create the file.
    case cannotOpen(name: String, errno: Int32)
    /// The file is not Ogg Opus or 16-bit PCM WAV, or the format asked for is
    /// not one this module handles.
    case unsupportedFormat(String)
    /// The file starts like a supported one but cannot be read.
    case damaged(name: String, detail: String)
    case readFailed(name: String, errno: Int32)
    /// Writing failed. `errno` is `ENOSPC` when the storage is full.
    case writeFailed(name: String, errno: Int32)
    /// The codec reported an error of its own.
    case codecFailed(String)
    /// The number of samples is not a whole number of frames.
    case incompleteFrame
    /// `append` or `finish` after a successful `finish`.
    case alreadyFinished
    /// `append` or `finish` after `abandon`.
    case abandoned
    /// The reader was closed.
    case closed
    /// A seek to a frame the file does not have.
    case invalidSeek(frame: Int64)
}

extension URL {
    /// Calls `body` with the path as the file system wants it.
    func withPath<Result>(_ body: (UnsafePointer<CChar>) throws -> Result) throws -> Result {
        try withUnsafeFileSystemRepresentation { path in
            guard let path else { throw AudioFileError.cannotOpen(name: lastPathComponent, errno: EINVAL) }
            return try body(path)
        }
    }
}

/// Writes all bytes at the current position of `fd`. Returns 0 or the `errno`.
func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Int32 {
    var offset = 0
    while offset < bytes.count {
        let written = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
        if written < 0 {
            if errno == EINTR { continue }
            return errno
        }
        if written == 0 { return EIO }
        offset += written
    }
    return 0
}
