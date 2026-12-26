import Foundation

/// Why something failed, in words for people. Never an error's code, type or
/// description for developers: those belong in the log.
public enum ErrorReason {
    public static func text(_ error: any Error) -> String {
        switch error {
        case let error as LibraryError: library(error)
        case DurableFile.Failure.open(_, let code), DurableFile.Failure.sync(_, let code), DurableFile.Failure.makeDirectory(_, let code):
            system(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
        case let error as any LocalizedError: error.errorDescription ?? unexpected
        default: system(error as NSError)
        }
    }

    private static let unexpected = "Something unexpected went wrong."

    /// Only these two domains have sentences of their own. The others give a type name and a number.
    private static func system(_ error: NSError) -> String {
        switch error.domain {
        case NSPOSIXErrorDomain where error.code == Int(ENOSPC), NSPOSIXErrorDomain where error.code == Int(EDQUOT):
            "There is not enough free storage."
        case NSPOSIXErrorDomain: "\(String(cString: strerror(Int32(truncatingIfNeeded: error.code))))."
        case NSCocoaErrorDomain: error.localizedDescription
        default: unexpected
        }
    }

    private static func library(_ error: LibraryError) -> String {
        switch error {
        case .damaged(let reason), .writeFailed(let reason): reason
        case .notFound: "The recording is no longer in the library."
        case .notInRecentlyDeleted: "The recording is no longer in Recently Deleted."
        case .audioMissing: "The audio file of the recording is missing."
        case .invalidTitle: "The recording’s name is not valid."
        case .replacementNotAnswered: "The transcript has manual edits and was kept."
        case .versionNotFound: "The older transcript is no longer in the library."
        }
    }
}
