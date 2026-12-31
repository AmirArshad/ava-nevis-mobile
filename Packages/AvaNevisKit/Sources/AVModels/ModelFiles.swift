import AVCore
import CryptoKit
import Foundation
import zlib

/// What is at a path, without following a link.
struct FileState: Hashable {
    enum Kind {
        case nothing, file, folder, other
        /// The system could not say, for example after a disk error. Never the same as `nothing`.
        case unknown
    }
    var kind: Kind
    /// Only for a regular file.
    var size: Int64?

    static func of(_ url: URL) -> FileState {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return FileState(kind: errno == ENOENT || errno == ENOTDIR ? .nothing : .unknown, size: nil)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return FileState(kind: .file, size: Int64(info.st_size))
        case S_IFDIR: return FileState(kind: .folder, size: nil)
        default: return FileState(kind: .other, size: nil)
        }
    }
}

/// Which file it is and when it or anything about it last changed. Another one as soon as anybody
/// writes to the file, moves it, sets its dates or puts another in its place. A move of the folder
/// around it changes nothing.
struct FileStamp: Hashable {
    private var volume: dev_t, number: ino_t, size: off_t, seconds: Int, nanoseconds: Int, changedSeconds: Int, changedNanoseconds: Int

    /// `nil` also when the file cannot be read now.
    static func of(_ url: URL) -> FileStamp? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileStamp(
            volume: info.st_dev, number: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
            changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec
        )
    }
}

/// Written into a model's folder once every file in it has been hashed where it
/// lies. Without it the folder does not count as installed.
struct InstallReceipt: Codable, Hashable, Sendable {
    static let currentSchema = 1

    var schemaVersion: Int
    var modelID: String
    var revision: String
    var variant: String
    var manifestDigest: String
    var installedAt: Date
    /// The set as it was installed. It tells whether an older set is whole
    /// after the catalogue has moved on.
    var files: [PinnedFile]
    /// Which source each file came from, by its path. More than one when a file
    /// was begun from one and finished from another. A file is left out when it is
    /// not known, such as one that arrived before this was recorded. It is a
    /// record and decides nothing.
    var sources: [String: [ModelSource]]?
}

enum FileCheck: Hashable, Sendable {
    case good
    case missing
    case wrong
    /// The file is there and could not be read, for example before the first
    /// unlock after a restart. That says nothing about its contents.
    case unreadable
}

enum ReceiptState {
    case missing
    case unreadable
    case invalid
    case valid(InstallReceipt)
}

struct InstalledSet: Sendable {
    var folder: URL
    var receipt: InstallReceipt
}

/// The layout on disk and the only code that moves or deletes model files.
///
///     models/<model>/<revision>/<files>, installed.json
///     model-staging/<model>/<revision>/files/<files>      verified, complete
///     model-staging/<model>/<revision>/partial/<key>      still arriving
///     model-staging/<model>/<revision>/parts/<part>       pieces of large files, to be appended
///     model-staging/<model>/<revision>/run.json           what is wanted: `DownloadRun`
///     model-staging/<model>/<revision>/sources.json       where those came from
///     model-staging/<model>/<revision>/replaced/          the variant that was
///         installed, kept until the one that takes its place has a receipt.
///         Never used meanwhile, only put back if the new one fails
///     model-staging/.trash/<uuid>                         being deleted
///
/// Deleting starts with a rename into `.trash`, so a model is either whole or
/// gone, whatever moment the app is killed.
struct ModelFiles: Sendable {
    struct OutsideModelFolders: Error {}

    let models: URL
    let staging: URL

    init(directories: AppDirectories) {
        models = directories.models
        staging = directories.modelStaging
    }

    private var trashFolder: URL { staging.appendingPathComponent(".trash", isDirectory: true) }

    func modelFolder(_ id: ModelID) -> URL { models.appendingPathComponent(id.rawValue, isDirectory: true) }
    func installFolder(_ model: PinnedModel) -> URL { folder(modelFolder(model.id), model.revision) }
    func stagingFolder(_ id: ModelID) -> URL { folder(staging, id.rawValue) }
    func stagingFolder(_ model: PinnedModel) -> URL { folder(stagingFolder(model.id), model.revision) }
    func stagedFiles(_ model: PinnedModel) -> URL { folder(stagingFolder(model), "files") }
    func partialFolder(_ model: PinnedModel) -> URL { folder(stagingFolder(model), "partial") }
    func partial(_ file: PinnedFile, of model: PinnedModel) -> URL {
        partialFolder(model).appendingPathComponent(partialName(file), isDirectory: false)
    }
    /// From the path, because two files may have the same contents, and from the
    /// hash, because another variant may have other contents at the same path.
    func partialName(_ file: PinnedFile) -> String {
        let file = file.download
        return SHA256.hash(data: Data("\(file.path)\n\(file.sha256)".utf8)).hexString
    }
    private func replacedFolder(_ model: PinnedModel) -> URL { folder(stagingFolder(model), "replaced") }

    private func folder(_ parent: URL, _ name: String) -> URL {
        parent.appendingPathComponent(name, isDirectory: true)
    }

    // MARK: Reading

    func contents(_ folder: URL) -> [URL] {
        guard FileState.of(folder).kind == .folder else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().map { folder.appendingPathComponent($0) }
    }

    /// Every file is there with its pinned size. Reads no contents.
    func hasAllSizes(_ files: [PinnedFile], in folder: URL) -> Bool {
        files.allSatisfy { FileState.of(folder.appendingPathComponent($0.path)).size == $0.sizeBytes }
    }

    /// Whether the system cannot say what is there for one of the files. Nothing may be decided then.
    func cannotTell(_ files: [PinnedFile], in folder: URL) -> Bool {
        files.contains { FileState.of(folder.appendingPathComponent($0.path)).kind == .unknown }
    }

    func receipt(in folder: URL) -> ReceiptState {
        let url = folder.appendingPathComponent(SafePath.receiptName)
        switch FileState.of(url).kind {
        case .file: break
        case .unknown: return .unreadable
        case .nothing, .folder, .other: return .missing
        }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let receipt = try? decoder.decode(InstallReceipt.self, from: data),
              receipt.schemaVersion == InstallReceipt.currentSchema,
              receipt.revision == folder.lastPathComponent,
              receipt.modelID == folder.deletingLastPathComponent().lastPathComponent,
              !receipt.files.isEmpty, (try? SafePath.checkSet(receipt.files)) != nil
        else { return .invalid }
        return .valid(receipt)
    }

    /// The set in `folder` if it has a valid receipt and every file is there.
    /// Files are checked against the receipt, so one that claims to be the
    /// catalogue's set must also list the catalogue's files.
    func installedSet(in folder: URL, of model: PinnedModel) -> InstalledSet? {
        guard (try? requireInside(folder)) != nil, FileState.of(folder).kind == .folder,
              case .valid(let receipt) = receipt(in: folder),
              receipt.manifestDigest != model.manifestDigest || Set(receipt.files) == Set(model.files),
              hasAllSizes(receipt.files, in: folder)
        else { return nil }
        return InstalledSet(folder: folder, receipt: receipt)
    }

    /// The set the catalogue asks for, and the only one that may be used.
    func currentSet(_ model: PinnedModel) -> InstalledSet? {
        installedSet(in: installFolder(model), of: model).flatMap { $0.receipt.manifestDigest == model.manifestDigest ? $0 : nil }
    }

    /// The newest whole set that is not the one the catalogue asks for: another
    /// variant or an older revision. It is never used. It stays until the
    /// current set is installed.
    func olderSet(_ model: PinnedModel) -> InstalledSet? {
        contents(modelFolder(model.id))
            .compactMap { installedSet(in: $0, of: model) }
            .filter { $0.receipt.manifestDigest != model.manifestDigest }
            .max { $0.receipt.installedAt < $1.receipt.installedAt }
    }

    /// Bytes of the download that are already here from an unfinished one, each counted once
    /// wherever it lies: verified, in a partial file, in `parts` or, as in `receiving`, with a task.
    func stagedBytes(_ model: PinnedModel, receiving: [PartID: Int64] = [:]) -> Int64 {
        staged(model).bytes(receiving: receiving)
    }

    /// What of a download lies on disk at this moment. It holds until a part arrives, is appended or
    /// is thrown away, so that counting what the tasks receive meanwhile reads nothing.
    struct Staged {
        fileprivate var files: [(name: String, size: Int64, end: Int64)] = []
        fileprivate var parts: [String: [(offset: Int64, length: Int64)]] = [:]

        func bytes(receiving: [PartID: Int64]) -> Int64 {
            var parts = parts
            for (id, count) in receiving { parts[id.file, default: []].append((id.offset, count)) }
            return files.reduce(0) { sum, file in
                var end = file.end
                var bytes = end
                for part in (parts[file.name] ?? []).sorted(by: { $0.offset < $1.offset }) {
                    let last = min(part.offset + part.length, file.size)
                    bytes += max(0, last - max(part.offset, end))
                    end = max(end, last)
                }
                return sum + bytes
            }
        }
    }

    func staged(_ model: PinnedModel) -> Staged {
        Staged(files: model.files.map { file in
            let size = file.download.sizeBytes
            let isWhole = FileState.of(stagedFiles(model).appendingPathComponent(file.path)).size == file.sizeBytes
            return (partialName(file), size, isWhole ? size : min(FileState.of(partial(file, of: model)).size ?? 0, size))
        }, parts: partsHere(model))
    }

    /// Hashes in one-megabyte steps, off the caller's actor.
    @concurrent
    func check(_ file: PinnedFile, at url: URL) async throws(CancellationError) -> FileCheck {
        let state = FileState.of(url)
        if state.kind == .nothing { return .missing }
        if state.kind == .unknown { return .unreadable }
        guard state.size == file.sizeBytes else { return .wrong }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unreadable }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if Task.isCancelled { throw CancellationError() }
            let step: Bool? = autoreleasepool {
                do {
                    guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                    hasher.update(data: data)
                    return true
                } catch {
                    return nil
                }
            }
            guard let step else { return .unreadable }
            if !step { break }
        }
        return hasher.finalize().hexString == file.sha256 ? .good : .wrong
    }

    // MARK: Where files came from

    private func sourcesRecord(_ model: PinnedModel) -> URL {
        stagingFolder(model).appendingPathComponent("sources.json", isDirectory: false)
    }

    /// By `partialName`. Empty when there is no record, or none that can be read.
    private func recordedSources(_ model: PinnedModel) -> [String: [ModelSource]] {
        let url = sourcesRecord(model)
        guard FileState.of(url).kind == .file, let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: [ModelSource]].self, from: data)) ?? [:]
    }

    private func recordSources(_ sources: [String: [ModelSource]], of model: PinnedModel) throws {
        let url = sourcesRecord(model)
        try requireInside(url)
        try DurableFile.writeAtomically(try JSONEncoder().encode(sources), to: url)
    }

    /// Call before bytes from `source` are written at `start` of the file's
    /// partial. The record is then never behind what is on disk.
    func note(_ source: ModelSource, for file: PinnedFile, of model: PinnedModel, from start: Int64) throws {
        var all = recordedSources(model)
        let name = partialName(file)
        if start == 0 {
            all[name] = [source]
        } else {
            // Bytes of unknown origin stay unknown.
            guard let known = all[name], !known.contains(source) else { return }
            all[name] = known + [source]
        }
        try recordSources(all, of: model)
    }

    /// An installed set that goes back to staging takes along what its receipt
    /// says about the files that are still in it.
    private func keepSources(from folder: URL, of model: PinnedModel) throws {
        guard case .valid(let receipt) = receipt(in: folder), receipt.manifestDigest == model.manifestDigest else { return }
        var all = recordedSources(model)
        for file in model.files where FileState.of(folder.appendingPathComponent(file.path)).kind == .file {
            all[partialName(file)] = receipt.sources?[file.path]
        }
        try recordSources(all, of: model)
    }

    // MARK: Changing

    /// Creates the two roots, keeps them out of device backups and lets the
    /// files be read while the device is locked, after the first unlock.
    /// Folders and files made inside inherit the protection class.
    func prepareRoots() throws {
        for root in [models, staging] {
            guard FileState.of(root).kind != .other else { throw OutsideModelFolders() }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try applyAttributes(to: root)
        }
    }

    /// Leaving a folder out of the backup leaves out everything in it. Apple
    /// documents that some file operations reset the flag, so it is set again
    /// after every move.
    func applyAttributes(to folder: URL) throws {
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: folder.path
        )
        #endif
    }

    func createFolder(_ url: URL) throws {
        try requireInside(url)
        guard FileState.of(url).kind != .other else { throw OutsideModelFolders() }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Where `unpack` puts a file. No name of a download, so one that was cut off never
    /// counts as something that arrived.
    func unpacked(_ file: PinnedFile, of model: PinnedModel) -> URL {
        partial(file, of: model).appendingPathExtension("unpacked")
    }

    /// Writes the file that is packed in a verified download in `partial`. `false` when it is
    /// no whole gzip file or holds more than the pinned size: nothing that arrived decides how
    /// much is written.
    @concurrent
    private func unpack(_ file: PinnedFile, of model: PinnedModel) async throws -> Bool {
        let source = partial(file, of: model), target = unpacked(file, of: model)
        try requireInside(target)
        try discard(target)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: target)
        defer {
            try? input.close()
            try? output.close()
        }
        var stream = z_stream()
        // 15 bits is the largest window, and 16 more ask for a gzip header and its checksum.
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { inflateEnd(&stream) }
        var room = [UInt8](repeating: 0, count: 1 << 18)
        var written: Int64 = 0
        var status = Z_OK
        while status != Z_STREAM_END {
            try Task.checkCancellation()
            guard var packed = try input.read(upToCount: 1 << 18), !packed.isEmpty else { break }
            let count = packed.count
            let isGood = try packed.withUnsafeMutableBytes { bytes in
                stream.next_in = bytes.bindMemory(to: UInt8.self).baseAddress
                stream.avail_in = UInt32(count)
                repeat {
                    let made = room.withUnsafeMutableBufferPointer { buffer in
                        stream.next_out = buffer.baseAddress
                        stream.avail_out = UInt32(buffer.count)
                        status = inflate(&stream, Z_NO_FLUSH)
                        return buffer.count - Int(stream.avail_out)
                    }
                    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { return false }
                    written += Int64(made)
                    guard written <= file.sizeBytes else { return false }
                    try output.write(contentsOf: room[..<made])
                } while stream.avail_out == 0 && status != Z_STREAM_END
                return true
            }
            guard isGood else { break }
        }
        guard status == Z_STREAM_END, written == file.sizeBytes else { return false }
        try output.synchronize()
        return true
    }

    /// `false` when the verified download does not hold the pinned file. Whatever goes wrong,
    /// also when it is stopped, nothing half made stays beside the download.
    func unpackChecked(_ file: PinnedFile, of model: PinnedModel) async throws -> Bool {
        let target = unpacked(file, of: model)
        do {
            guard try await unpack(file, of: model) else {
                try discard(target)
                return false
            }
            switch try await check(file, at: target) {
            case .good: return true
            case .wrong, .missing:
                try discard(target)
                return false
            case .unreadable: throw SetupFailure.storageProblem
            }
        } catch {
            try? discard(target)
            throw error
        }
    }

    /// The room that the files still to be unpacked take beside their downloads.
    func bytesToUnpack(_ model: PinnedModel) -> Int64 {
        model.files.reduce(0) { sum, file in
            let isDone = FileState.of(stagedFiles(model).appendingPathComponent(file.path)).size == file.sizeBytes
            return sum + (file.packed == nil || isDone ? 0 : file.sizeBytes)
        }
    }

    /// Moves a verified file from `partial` into the staged set.
    /// When that fails, what was unpacked goes and the verified download stays for the next try.
    func keep(_ file: PinnedFile, of model: PinnedModel) throws {
        defer { if file.packed != nil { try? discard(unpacked(file, of: model)) } }
        let target = stagedFiles(model).appendingPathComponent(file.path)
        try requireInside(target)
        try createFolder(target.deletingLastPathComponent())
        try move(file.packed == nil ? partial(file, of: model) : unpacked(file, of: model), to: target)
        try DurableFile.syncDirectory(target.deletingLastPathComponent())
        if file.packed != nil { try discard(partial(file, of: model)) }
    }

    /// Deletes what is in the staged set and not in the manifest, such as files
    /// of another variant.
    func pruneStaged(_ model: PinnedModel) {
        let root = stagedFiles(model)
        let wanted = Set(model.files.map(\.path))
        func visit(_ folder: URL, _ prefix: String) {
            for item in contents(folder) {
                let path = prefix + item.lastPathComponent
                if FileState.of(item).kind == .folder, wanted.contains(where: { $0.hasPrefix(path + "/") }) {
                    visit(item, path + "/")
                } else if !wanted.contains(path) {
                    try? discard(item)
                }
            }
        }
        switch FileState.of(root).kind {
        case .folder: visit(root, "")
        case .unknown: break
        case .nothing, .file, .other: try? discard(root)
        }
        let names = Set(model.files.map(partialName))
        for item in contents(partialFolder(model))
        where !names.contains(item.lastPathComponent) || ![.file, .unknown].contains(FileState.of(item).kind) {
            try? discard(item)
        }
    }

    /// Puts the whole staged set in place with one rename. A different set of the
    /// same revision is moved aside first and not deleted: it goes only when the
    /// new one has its receipt, and `demote` brings it back if that never comes.
    func promote(_ model: PinnedModel) throws {
        let source = stagedFiles(model)
        let target = installFolder(model)
        try requireInside(source)
        try requireInside(target)
        // Every folder's entries must be on disk before the rename is.
        for folder in Set(model.files.map { source.appendingPathComponent($0.path).deletingLastPathComponent().path }) {
            var url = URL(fileURLWithPath: folder, isDirectory: true)
            while url.path.count >= source.path.count {
                try DurableFile.syncDirectory(url)
                url.deleteLastPathComponent()
            }
        }
        try createFolder(target.deletingLastPathComponent())
        try DurableFile.syncDirectory(models)
        if hasReplaced(model), installedSet(in: target, of: model) == nil {
            // An earlier attempt was not taken back. What it had moved aside is
            // still the set to return to, and this folder is not.
            try discard(target)
        } else if FileState.of(target).kind != .nothing {
            try discard(replacedFolder(model))
            try move(target, to: replacedFolder(model))
        }
        do {
            try move(source, to: target)
            try applyAttributes(to: target)
            try DurableFile.syncDirectory(target.deletingLastPathComponent())
            try DurableFile.syncDirectory(source.deletingLastPathComponent())
        } catch {
            try? demote(model)
            throw error
        }
    }

    func writeReceipt(for model: PinnedModel, date: Date) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let recorded = recordedSources(model)
        let sources = Dictionary(uniqueKeysWithValues: model.files.compactMap { file in
            recorded[partialName(file)].map { (file.path, $0) }
        })
        let receipt = InstallReceipt(
            schemaVersion: InstallReceipt.currentSchema,
            modelID: model.id.rawValue,
            revision: model.revision,
            variant: model.variant,
            manifestDigest: model.manifestDigest,
            installedAt: date,
            files: model.files,
            sources: sources.isEmpty ? nil : sources
        )
        let url = installFolder(model).appendingPathComponent(SafePath.receiptName)
        try DurableFile.writeAtomically(try encoder.encode(receipt), to: url)
        try DurableFile.syncDirectory(models)
    }

    /// What was downloaded for this revision and not installed. A set that was moved aside
    /// for an update stays, also that of another revision.
    func discardDownloaded(_ model: PinnedModel) throws {
        for item in [stagedFiles(model), partialFolder(model), partsFolder(model), runFile(model), sourcesRecord(model)] where FileState.of(item).kind != .nothing {
            try discard(item)
        }
    }

    func hasReplaced(_ model: PinnedModel) -> Bool { FileState.of(replacedFolder(model)).kind == .folder }

    /// Puts the variant that was installed before back in its place, if that is
    /// free. Its receipt is still in it.
    func restoreReplaced(_ model: PinnedModel) throws {
        let target = installFolder(model)
        guard hasReplaced(model), FileState.of(target).kind == .nothing else { return }
        try requireInside(replacedFolder(model))
        try createFolder(target.deletingLastPathComponent())
        try move(replacedFolder(model), to: target)
        try applyAttributes(to: target)
        try DurableFile.syncDirectory(target.deletingLastPathComponent())
        try DurableFile.syncDirectory(stagingFolder(model))
    }

    /// Deletes what is staged for a revision the catalogue no longer names. An
    /// update to that revision may have been cut off while the set it was to
    /// replace was moved aside. That set is then put back first, unless the new
    /// one is whole.
    func discardStaging(of model: PinnedModel, revision: String) throws {
        let staged = folder(stagingFolder(model.id), revision)
        let replaced = folder(staged, "replaced")
        let target = folder(modelFolder(model.id), revision)
        if FileState.of(replaced).kind == .folder, installedSet(in: target, of: model) == nil {
            // Which of the two is whole cannot be told now, so both stay.
            if case .unreadable = receipt(in: target) { return }
            try requireInside(replaced)
            try discard(target)
            try createFolder(target.deletingLastPathComponent())
            try move(replaced, to: target)
            try applyAttributes(to: target)
            try DurableFile.syncDirectory(target.deletingLastPathComponent())
            try DurableFile.syncDirectory(staged)
        }
        try discard(staged)
    }

    /// Takes a folder that is not a whole model out of `models`. Its files go
    /// back to staging, where the next install checks each one and fetches only
    /// what is missing or wrong. The variant it was to replace returns.
    func demote(_ model: PinnedModel) throws {
        let source = installFolder(model)
        guard FileState.of(source).kind != .nothing else { return try restoreReplaced(model) }
        try requireInside(source)
        let target = stagedFiles(model)
        guard FileState.of(target).kind != .unknown else { throw Self.posixError(EIO) }
        if FileState.of(source).kind == .folder, FileState.of(target).kind == .nothing {
            try createFolder(target.deletingLastPathComponent())
            // Only a record: it must not keep a damaged set in place.
            try? keepSources(from: source, of: model)
            try move(source, to: target)
            try DurableFile.syncDirectory(source.deletingLastPathComponent())
        } else {
            try discard(source)
        }
        try restoreReplaced(model)
    }

    /// Deletes a file or folder of ours: first out of sight in one step, then for
    /// good. A failure after the rename is finished at the next launch.
    func discard(_ url: URL) throws {
        try requireInside(url)
        guard FileState.of(url).kind != .nothing else { return }
        try createFolder(trashFolder)
        let target = trashFolder.appendingPathComponent(UUID().uuidString)
        try move(url, to: target)
        try DurableFile.syncDirectory(url.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: target)
    }

    func emptyTrash() {
        for item in contents(trashFolder) { try? FileManager.default.removeItem(at: item) }
    }

    private func move(_ source: URL, to target: URL) throws {
        guard rename(source.path, target.path) == 0 else { throw Self.posixError(errno) }
    }

    private static func posixError(_ code: Int32) -> any Error {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Refuses a path that is not strictly below one of the two model folders,
    /// also when a link on the way leads elsewhere. The names come from checked
    /// manifests already; this is the second lock on the same door.
    func requireInside(_ url: URL) throws {
        guard !url.pathComponents.contains("..") else { throw OutsideModelFolders() }
        for root in [models, staging] {
            // Compared as written: every path here is built from its root, and
            // resolving would treat a path that does not exist yet differently.
            let rootPath = root.pathComponents
            let path = url.pathComponents
            guard path.count > rootPath.count, Array(path.prefix(rootPath.count)) == rootPath else { continue }
            guard FileState.of(root).kind != .other else { throw OutsideModelFolders() }
            var parent = root
            for name in path[rootPath.count..<(path.count - 1)] {
                parent.appendPathComponent(name)
                if FileState.of(parent).kind == .other { throw OutsideModelFolders() }
            }
            return
        }
        throw OutsideModelFolders()
    }
}
