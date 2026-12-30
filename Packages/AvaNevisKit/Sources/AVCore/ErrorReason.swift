import Foundation

/// Why something failed, in words for people. Never an error's code, type or
/// description for developers: those belong in the log, or behind a tap on "Details"
/// (`technical`).
public enum ErrorReason {
    public static func text(_ error: any Error) -> String {
        switch error {
        // However it was wrapped: Cocoa's own sentence would only say that a file could not be saved.
        case _ where isOutOfSpace(error): "There is not enough free storage."
        case let error as LibraryError: library(error)
        case DurableFile.Failure.open(_, let code), DurableFile.Failure.sync(_, let code), DurableFile.Failure.makeDirectory(_, let code):
            system(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
        case let error as any SystemErrorCarrying:
            error.systemErrorCode.map { system(NSError(domain: NSPOSIXErrorDomain, code: Int($0))) } ?? unexpected
        case let error as any LocalizedError: error.errorDescription ?? unexpected
        default: system(error as NSError)
        }
    }

    /// The error itself, for the log's readers: type, code and what is behind it. Only
    /// shown when somebody asks for it. Without the path of the app's own folder.
    public static func technical(_ error: any Error) -> String {
        var parts: [String] = []
        var next: NSError? = error as NSError
        // An error can name itself as its cause.
        while let error = next, parts.count < 4 {
            // One of Swift's own has its type as the domain and says more in its own words.
            let isPlain = error.domain == String(reflecting: type(of: error as any Error))
            parts.append(isPlain ? "\(type(of: error as any Error)).\(error as any Error)" : "\(error.domain) \(error.code)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let home = NSHomeDirectory()
        let text = parts.joined(separator: "\n")
            .replacingOccurrences(of: "/private\(home)", with: "~").replacingOccurrences(of: home, with: "~")
        return String(text.prefix(1000))
    }

    private static let unexpected = "Something unexpected went wrong."

    /// Only these two domains have sentences of their own. The others give a type name and a number.
    private static func system(_ error: NSError) -> String {
        switch error.domain {
        case NSPOSIXErrorDomain: "\(String(cString: strerror(Int32(truncatingIfNeeded: error.code))))."
        // The sentence for the code alone. With its details it names the app's own files, also temporary ones.
        case NSCocoaErrorDomain: NSError(domain: error.domain, code: error.code).localizedDescription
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

/// A sentence for people, and the error behind it for whoever asks for the details.
public struct FailureReason: Hashable, Sendable, ExpressibleByStringInterpolation {
    public var text: String
    /// From `ErrorReason.technical`. `nil` when the text says all there is.
    public var technical: String?

    public init(_ text: String, technical: String? = nil) {
        self.text = text
        self.technical = technical
    }

    public init(stringLiteral text: String) { self.init(text) }

    /// Of a Discard that worked: the recording is gone, and what stays is not listed anywhere.
    public static let onlyLibraryCopyStayed: FailureReason = "The temporary recording was removed, but not its copy in the library."
}
