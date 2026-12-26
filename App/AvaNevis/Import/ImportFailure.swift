import AVCore
import FileProvider
import Foundation
import Photos

/// Why a chosen file did not become a recording.
enum ImportFailure: Error, Equatable {
    case refused(ImportError)
    /// The system could not bring the file to the device. `reason` is for people.
    case notFetched(ImportState.Source, reason: String)

    /// Finds the real reason in what the system says, which is often one error inside another.
    init(fetching error: any Error, from source: ImportState.Source) {
        switch error {
        case let error as ImportFailure: self = error; return
        case let error as ImportError: self = .refused(error); return
        case is CancellationError: self = .refused(.cancelled); return
        default: break
        }
        var next: NSError? = error as NSError
        while let error = next {
            if let refusal = Self.refusal(error) { self = .refused(refusal); return }
            if let reason = Self.reason(error) { self = .notFetched(source, reason: reason); return }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        self = .notFetched(source, reason: ErrorReason.text(error))
    }

    /// The same file may come through a moment later.
    var canPass: Bool {
        switch self {
        case .refused(.notReadable), .refused(.changed): true
        case .refused: false
        case .notFetched(_, let reason): reason != ImportWording.noConnection
        }
    }

    private static func refusal(_ error: NSError) -> ImportError? {
        switch (error.domain, error.code) {
        case (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)), (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError):
            .notEnoughSpace(needed: nil)
        case (NSCocoaErrorDomain, NSUserCancelledError): .cancelled
        case (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSCocoaErrorDomain, NSFileNoSuchFileError): .changed
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError): .notReadable
        default: nil
        }
    }

    private static func reason(_ error: NSError) -> String? {
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet), (NSURLErrorDomain, NSURLErrorDataNotAllowed):
            ImportWording.noConnection
        case (NSURLErrorDomain, _), (PHPhotosErrorDomain, PHPhotosError.networkError.rawValue): ImportWording.connectionFailed
        case (NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
             (NSCocoaErrorDomain, NSUbiquitousFileUbiquityServerNotAvailable): ImportWording.serverUnreachable
        case (NSFileProviderErrorDomain, NSFileProviderError.notAuthenticated.rawValue): ImportWording.signedOut
        case (NSCocoaErrorDomain, NSUbiquitousFileUnavailableError): ImportWording.notInICloud
        default: nil
        }
    }
}
