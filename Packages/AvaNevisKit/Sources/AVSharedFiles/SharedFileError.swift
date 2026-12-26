import Foundation

/// Why a shared file could not be received into AvaNevis's waiting folder.
public enum SharedFileReceiveError: Error, Equatable, Sendable {
    /// Not enough free space for a real copy (leaving the 200 MB reserve). `needed` is the
    /// total free bytes required when known.
    case notEnoughSpace(needed: Int64?)
    /// Not a regular file (directory, package, symlink, FIFO) or empty.
    case unsupported
    /// The source file could not be opened or read.
    case notReadable
    /// The source file changed or grew while being copied.
    case changed
    /// The copy was cancelled before it finished.
    case cancelled
    /// Writing or committing the copy failed.
    case notCopied
}

/// Why the waiting folder could not be read or updated by the app.
public enum SharedFileShelfError: Error, Equatable, Sendable {
    /// The App Group container is unavailable in this build.
    case unavailable
    /// The folder exists but could not be read.
    case notReadable
    /// A symbolic link or non-directory sits where one of our folders should be.
    case unsafePath
    /// The waiting file could not be removed and is still present.
    case notRemoved
}
