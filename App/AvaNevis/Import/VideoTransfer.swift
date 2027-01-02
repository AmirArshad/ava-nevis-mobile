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
            defer { HandedOverVideo.stopTaking(into: inbox) }
            let video = try await CancellableAnswer<HandedOverVideo>.wait { answer in
                let transfer = item.loadTransferable(type: HandedOverVideo.self) { result in
                    HandedOverVideo.hand(result, to: answer)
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
            return try video.claim(in: inbox)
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

    static func stopTaking(into folder: URL) {
        inbox.withLock { if $0 == folder { $0 = nil } }
    }

    /// Passes on what Photos answered. A video for a transfer that was given up can have gone
    /// into the folder of the next one, and is removed at once.
    static func hand(_ result: Result<HandedOverVideo?, any Error>, to answer: CancellableAnswer<HandedOverVideo>) {
        let isTaken = answer.finish(result.flatMap { video in
            video.map { .success($0) }
                ?? .failure(ImportFailure.notFetched(.photos, reason: ImportWording.nothingHandedOver))
        })
        // The folder that `take` made for this video alone.
        if !isTaken, case .success(let video?) = result, case .success(let file) = video.file {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    /// The transfer that is awaited has its video: no further one is taken into the inbox, and
    /// whatever else arrived there goes.
    func claim(in inbox: URL) throws -> URL {
        let file = try file.get()
        Self.stopTaking(into: inbox)
        let own = file.deletingLastPathComponent()
        // Only when the video is where `take` puts one, so that it is never removed itself.
        guard own.deletingLastPathComponent().lastPathComponent == inbox.lastPathComponent else { return file }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path(percentEncoded: false))) ?? []
        for name in names where name != own.lastPathComponent {
            try? FileManager.default.removeItem(at: inbox.appending(path: name))
        }
        return file
    }

    static var transferRepresentation: some TransferRepresentation {
        // Not in place: every video failed on an iPhone that way, probably because the original
        // may not be copied with all that belongs to it. The system's own copy is moved.
        FileRepresentation(importedContentType: .movie) { received in
            guard let inbox = inbox.withLock({ $0 }) else { return HandedOverVideo(file: .failure(.cancelled)) }
            return HandedOverVideo(file: Result { () throws(ImportError) in
                try take(received.file, isOriginal: received.isOriginalFile, into: inbox) {
                    Self.inbox.withLock { $0 == inbox }
                }
            })
        }
    }

    /// Any other would lead out of the folder that the video goes into.
    static func isOwnName(_ name: String) -> Bool { !["", ".", ".."].contains(name) && !name.contains("/") }

    /// Keeps the file's name. A copy is moved. An original is never moved but cloned, which
    /// takes no room on the same volume. Where the system allows neither, the content is read.
    /// - Parameter isWanted: asked while the content is read, which can take long, and once
    ///   the video is in place. A video that is not wanted does not stay.
    static func take(
        _ file: URL, isOriginal: Bool, into inbox: URL, isWanted: () -> Bool = { true }
    ) throws(ImportError) -> URL {
        let name = file.lastPathComponent
        guard isOwnName(name) else { throw refusal("name", EINVAL) }
        // A folder of its own, because a transfer that was given up can still arrive.
        let folder = inbox.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let copy = folder.appending(path: name, directoryHint: .notDirectory)
        let source = file.path(percentEncoded: false), target = copy.path(percentEncoded: false)
        guard mkdir(folder.path(percentEncoded: false), 0o700) == 0 else { throw refusal("folder", errno) }
        do { try bring(file, isOriginal: isOriginal, from: source, to: target, isWanted) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        guard isWanted() else {
            try? FileManager.default.removeItem(at: folder)
            throw .cancelled
        }
        return copy
    }

    private static func bring(
        _ file: URL, isOriginal: Bool, from source: String, to target: String, _ isWanted: () -> Bool
    ) throws(ImportError) {
        let hasAccess = file.startAccessingSecurityScopedResource()
        defer { if hasAccess { file.stopAccessingSecurityScopedResource() } }
        var facts = stat()
        // A link would be taken instead of the video it leads to.
        if lstat(source, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG {
            if !isOriginal {
                if rename(source, target) == 0 { unlock(target); return }
                let code = errno
                VideoTransfer.log.notice("Video from Photos could not be moved: errno \(code)")
            }
            // It also copies what the system keeps about the file, and fails when it may not read that.
            if copyfile(source, target, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 { unlock(target); return }
            let code = errno
            if code == ENOSPC || code == EDQUOT { throw refusal("clone", code) }
            VideoTransfer.log.notice("Video from Photos could not be cloned: errno \(code)")
            unlock(target)
            unlink(target)
        }
        try copyContent(of: source, to: target, isWanted)
    }

    /// A locked video would stay locked in the inbox, and could never be removed from there.
    private static func unlock(_ path: String) {
        var facts = stat()
        if lstat(path, &facts) == 0, facts.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
            chflags(path, facts.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
        }
    }

    /// Needs nothing but the right to read the file.
    private static func copyContent(of source: String, to target: String, _ isWanted: () -> Bool) throws(ImportError) {
        // Without O_NONBLOCK the open of a pipe would wait for a writer.
        let input = open(source, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw refusal("open", errno) }
        defer { close(input) }
        // Only a file has an end and a size to go by.
        var facts = stat()
        guard fstat(input, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG else { throw refusal("kind", EINVAL) }
        let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw refusal("create", errno) }
        defer { close(output) }
        var volume = statfs()
        // As for shared files: 200 MB stay free. What cannot be told refuses nothing. The reserve
        // is taken from the free space: added to a file's size it could overflow.
        if fstatfs(output, &volume) == 0,
           Int64(clamping: volume.f_bavail) * Int64(volume.f_bsize) - 200_000_000 < Int64(facts.st_size) {
            throw refusal("space", ENOSPC)
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            guard isWanted() else { throw .cancelled }
            let count = read(input, buffer.baseAddress, buffer.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                throw refusal("read", errno)
            }
            var written = 0
            while written < count {
                let part = write(output, buffer.baseAddress! + written, count - written)
                if part < 0 {
                    if errno == EINTR { continue }
                    throw refusal("write", errno)
                }
                written += part
            }
        }
    }

    private static func refusal(_ step: StaticString, _ code: Int32) -> ImportError {
        VideoTransfer.log.error("Video from Photos could not be taken over: \(String(describing: step), privacy: .public), errno \(code)")
        return code == ENOSPC || code == EDQUOT ? .notEnoughSpace(needed: nil) : .notReadable
    }
}
