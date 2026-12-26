import AVCore
import AVFoundation

/// The staging folder or the encoder could not write.
struct WriteFailure: Error { var reason: any Error }

extension ImportCandidate.FileIdentity {
    init(of url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ImportError.unsupported }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        self.init(byteCount: Int64(info.st_size), modified: Date(timeIntervalSince1970: modified))
    }
}

enum ImportFailures {
    /// The system took the reading away, as it can when it suspends the app or its media
    /// services start anew. The file is not to blame.
    ///
    /// By number, because AVError.h has the first three for iOS only and the tests run on a Mac.
    static func isInterruption(_ error: any Error) -> Bool {
        let error = error as NSError
        guard error.domain == AVFoundationErrorDomain else { return false }
        return [
            -11_847, // operationInterrupted
            -11_819, // mediaServicesWereReset
            -11_818, // sessionWasInterrupted
            -11_839, // decoderTemporarilyUnavailable
        ].contains(error.code)
    }

    /// - Parameter identity: what the file was when it was looked at.
    static func importError(_ error: any Error, file: URL, identity: ImportCandidate.FileIdentity?) -> ImportError {
        if error is CancellationError { return .cancelled }
        if let error = error as? WriteFailure { return writing(error.reason) }
        let result = (error as? ImportError) ?? reading(error)
        // A file that went away or was closed to the app in the middle looks damaged.
        guard [.damaged, .unsupported, .noSound, .refersElsewhere].contains(result) else { return result }
        do {
            let now = try ImportCandidate.FileIdentity(of: file)
            if let identity, now != identity { return .changed }
            _ = try FileBytes(file).read(1, at: 0)
            return result
        } catch let error as ImportError {
            return error
        } catch {
            return reading(error)
        }
    }

    /// iOS opens fewer kinds than macOS. It reports Ogg Vorbis and AMR as an unknown error, with
    /// this one inside.
    private static func hasNoDecoder(_ error: any Error) -> Bool {
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return underlying?.domain == NSOSStatusErrorDomain && underlying?.code == Int(kAudioFormatUnsupportedDataFormatError)
    }

    static func writing(_ error: any Error) -> ImportError {
        let isFull = [ENOSPC, EDQUOT].contains((error as? any SystemErrorCarrying)?.systemErrorCode) || isOutOfSpace(error)
        return isFull ? .notEnoughSpace(needed: nil) : .saveFailed(reason: ErrorReason.text(error))
    }

    private static func reading(_ error: any Error) -> ImportError {
        // It was tried again, more than once.
        if isInterruption(error) { return .stalled }
        if hasNoDecoder(error) { return .unsupported }
        if let error = error as? AVError {
            switch error.code {
            case .contentIsProtected, .contentIsNotAuthorized, .applicationIsNotAuthorized: return .protected
            case .referenceForbiddenByReferencePolicy: return .refersElsewhere
            case .fileFormatNotRecognized, .decoderNotFound, .operationNotSupportedForAsset, .incompatibleAsset, .formatUnsupported:
                return .unsupported
            default: return .damaged
            }
        }
        if let error = error as? CocoaError {
            if error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return .changed }
            if error.code == .fileReadNoPermission { return .notReadable }
        }
        return switch underlyingErrno(error) {
        case ENOENT, ENOTDIR: .changed
        case .some: .notReadable
        // Our own decoder's.
        case nil: .damaged
        }
    }
}
