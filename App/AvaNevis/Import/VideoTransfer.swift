import AVCore
import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import Synchronization
import os

/// Brings a video from Photos into a folder of the app's own.
struct VideoTransfer: Sendable {
    /// Returns where the video is, inside the given folder. Reports how far it is, when the
    /// system says so. Cancel the task to give up.
    var load: @Sendable (_ inbox: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> URL

    fileprivate static let log = Logger(subsystem: "AvaNevis", category: "import")

    /// Photos brings a video from iCloud by itself and is waited for. It can still refuse one,
    /// and hand over the same video a moment later. So what can pass is tried once more.
    func triedTwice(pause: Duration) -> VideoTransfer {
        VideoTransfer { inbox, progress in
            do {
                return try await load(inbox, progress)
            } catch {
                let codes = FailureCodes.text(error)
                guard !Task.isCancelled, ImportFailure(fetching: error, from: .photos).canPass else {
                    Self.log.error("Video from Photos: \(codes, privacy: .public)")
                    throw error
                }
                Self.log.error("Video from Photos, trying again: \(codes, privacy: .public)")
            }
            try await Task.sleep(for: pause)
            do {
                let file = try await load(inbox, progress)
                Self.log.notice("Video from Photos: the second try worked")
                return file
            } catch {
                Self.log.error("Video from Photos, second try: \(FailureCodes.text(error), privacy: .public)")
                throw error
            }
        }
    }
}

extension VideoTransfer {
    /// The picker runs outside the app and hands over only what was chosen, so nothing asks
    /// for access to the photo library ("Delivering an Enhanced Privacy Experience in Your
    /// Photos App", Apple's PhotoKit documentation).
    init(_ item: PhotosPickerItem) {
        load = { inbox, progress in
            HandedOverVideo.inbox.withLock { $0 = inbox }
            defer { HandedOverVideo.inbox.withLock { if $0 == inbox { $0 = nil } } }
            let video = try await CancellableAnswer<HandedOverVideo>.wait { answer in
                let transfer = item.loadTransferable(type: HandedOverVideo.self) { result in
                    answer.finish(result.flatMap { video in
                        video.map { .success($0) }
                            ?? .failure(ImportFailure.notFetched(.photos, reason: ImportWording.nothingHandedOver))
                    })
                }
                let watch = transfer.observe(\.fractionCompleted) { transfer, _ in
                    if !transfer.isIndeterminate, transfer.fractionCompleted > 0 { progress(transfer.fractionCompleted) }
                }
                // Kept with the answer, and the watch with it.
                answer.onCancel {
                    watch.invalidate()
                    transfer.cancel()
                }
            }
            return try video.file.get()
        }
    }
}

/// A video as Photos hands it over. The file is only there until the closure below returns,
/// so it goes into the inbox before that.
struct HandedOverVideo: Transferable, Sendable {
    /// Not thrown: the system would wrap the error in one of its own.
    let file: Result<URL, ImportError>

    /// The folder of the transfer that is running. The closure cannot be given anything, and
    /// there is one import at a time. `nil` when nobody waits for a video any more.
    static let inbox = Mutex<URL?>(nil)

    static var transferRepresentation: some TransferRepresentation {
        // In place, where the system can: a long screen recording is not copied twice then.
        FileRepresentation(importedContentType: .movie, shouldAttemptToOpenInPlace: true) { received in
            guard let inbox = inbox.withLock({ $0 }) else { return HandedOverVideo(file: .failure(.cancelled)) }
            return HandedOverVideo(file: Result { () throws(ImportError) in
                try take(received.file, isOriginal: received.isOriginalFile, into: inbox)
            })
        }
    }

    /// Keeps the file's name. A copy is moved. An original is never moved but cloned, which
    /// takes no room on the same volume.
    static func take(_ file: URL, isOriginal: Bool, into inbox: URL) throws(ImportError) -> URL {
        // A folder of its own, because a transfer that was given up can still arrive.
        let folder = inbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let copy = folder.appending(path: file.lastPathComponent, directoryHint: .notDirectory)
        let source = file.path(percentEncoded: false), target = copy.path(percentEncoded: false)
        guard mkdir(folder.path(percentEncoded: false), 0o700) == 0 else { throw refusal(errno) }
        if !isOriginal, rename(source, target) == 0 { return copy }
        let hasAccess = file.startAccessingSecurityScopedResource()
        defer { if hasAccess { file.stopAccessingSecurityScopedResource() } }
        guard copyfile(source, target, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else { throw refusal(errno) }
        return copy
    }

    private static func refusal(_ code: Int32) -> ImportError {
        VideoTransfer.log.error("Video from Photos could not be taken over: errno \(code)")
        return code == ENOSPC || code == EDQUOT ? .notEnoughSpace(needed: nil) : .notReadable
    }
}
