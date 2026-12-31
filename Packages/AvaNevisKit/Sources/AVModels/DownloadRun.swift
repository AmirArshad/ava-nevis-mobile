import AVCore
import Foundation

/// One piece of one file, as `run.json` names it, a task carries it and the folder `parts` files it.
struct PartID: Hashable, Codable, Sendable {
    /// Of the run that asked for it. What belongs to another one is thrown away.
    var generation: UUID
    var model: ModelID
    /// `ModelFiles.partialName`.
    var file: String
    var offset: Int64

    var fileName: String { "\(generation.uuidString)-\(file)-\(offset)" }
}

/// `run.json`: the only record that a download is wanted, and of what was agreed to for it.
/// Whatever ends a download is written here before anything is done about it, so a kill in
/// between leaves a file that says what is still to be done.
struct DownloadRun: Codable, Hashable, Sendable {
    static let currentVersion = 1

    enum State: String, Codable, Sendable { case wanted, cancelled, finished, failed }

    /// What the person agreed to. Anything else has to be asked again.
    struct Consent: Codable, Hashable, Sendable {
        var revision: String
        var manifestDigest: String
        var totalBytes: Int64
        var allowsCellular: Bool
    }

    struct Part: Codable, Hashable, Sendable {
        var offset: Int64
        var length: Int64
        var source: ModelSource
        /// A task was made for it that outlives the app. `nil` until all of a hand-over have one.
        var isHandedOver: Bool?
        var end: Int64 { offset + length }
    }

    struct File: Codable, Hashable, Sendable {
        /// Bytes that are safely in the partial file. Whatever is behind them is cut off.
        var committed: Int64
        /// Set while a part is copied behind `committed`: a longer partial file is then our own work.
        var isAppending = false
        /// Asked for and not in the partial file yet, by offset.
        var parts: [Part] = []

        /// The first piece that nobody has asked for, no longer than `partSize`.
        func nextGap(size: Int64, partSize: Int64) -> (offset: Int64, length: Int64)? {
            var position = committed
            for part in parts {
                if part.offset > position { return (position, min(partSize, part.offset - position)) }
                position = max(position, part.end)
            }
            return position < size ? (position, min(partSize, size - position)) : nil
        }

        mutating func add(_ part: Part) {
            parts.append(part)
            parts.sort { $0.offset < $1.offset }
        }
    }

    var version = DownloadRun.currentVersion
    var state: State = .wanted
    var generation = UUID()
    var consent: Consent
    /// The files that arrive in parts, by `ModelFiles.partialName`.
    var files: [String: File] = [:]
    /// The files that arrive whole and are verified, by the same names. It shows what another build
    /// did in between; what is on disk decides about everything else.
    var staged: Set<String>?
    /// The sources that passed the last check in the foreground. In the background only they are asked.
    var checked: [ModelSource]?
    /// Parts of older generations that had a task, when the choice about cellular data changed before
    /// anybody had looked whether the person swiped the app away. `nil` once that is settled.
    var unsettled: Set<PartID>?

    fileprivate var isSound: Bool {
        version == Self.currentVersion && files.values.allSatisfy { file in
            file.committed >= 0 && file.parts.allSatisfy { $0.offset >= 0 && $0.length > 0 && $0.offset <= .max - $0.length }
        }
    }
}

enum RunRecord {
    case absent
    /// Read in full, and no sense in it.
    case damaged
    /// Every other failed read, for example before the first unlock. It decides nothing.
    case noAccess
    case run(DownloadRun)
}

extension ModelFiles {
    func runFile(_ model: PinnedModel) -> URL { stagingFolder(model).appendingPathComponent("run.json", isDirectory: false) }
    func partsFolder(_ model: PinnedModel) -> URL { stagingFolder(model).appendingPathComponent("parts", isDirectory: true) }

    /// Where a whole part lies until it is appended.
    func part(_ id: PartID, of model: PinnedModel) -> URL {
        partsFolder(model).appendingPathComponent(id.fileName, isDirectory: false)
    }

    /// Where the system's delivery of a part belongs. `nil` when no run is there that it could belong
    /// to: the folder goes with the run.
    func placeOfDelivery(_ id: PartID, in catalogue: ModelCatalogue) -> URL? {
        guard let model = catalogue[id.model], model.files.contains(where: { partialName($0) == id.file }), id.offset >= 0 else { return nil }
        let place = part(id, of: model)
        guard FileState.of(partsFolder(model)).kind == .folder, (try? requireInside(place)) != nil else { return nil }
        return place
    }

    /// Where the app itself writes a part that is still arriving.
    static func arriving(_ part: URL) -> URL { part.appendingPathExtension("arriving") }

    func run(of model: PinnedModel) -> RunRecord {
        let url = runFile(model)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .noAccess }
        guard info.st_mode & S_IFMT == S_IFREG else { return .damaged }
        guard let data = try? Data(contentsOf: url) else { return .noAccess }
        guard let run = try? JSONDecoder().decode(DownloadRun.self, from: data), run.isSound else { return .damaged }
        return .run(run)
    }

    func write(_ run: DownloadRun, of model: PinnedModel) throws {
        let url = runFile(model)
        try createFolder(stagingFolder(model))
        try requireInside(url)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try DurableFile.writeAtomically(try encoder.encode(run), to: url)
    }

    /// Call only when no task of the run is left and every partial file ends where the run says.
    func deleteRun(of model: PinnedModel) throws {
        let url = runFile(model)
        guard FileState.of(url).kind != .nothing else { return }
        try requireInside(url)
        guard unlink(url.path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try DurableFile.syncDirectory(url.deletingLastPathComponent())
    }

    /// Deletes every part that is not one of `wanted`.
    func discardParts(of model: PinnedModel, except wanted: Set<PartID> = []) {
        guard FileState.of(partsFolder(model)).kind != .nothing else { return }
        guard !wanted.isEmpty else { return (try? discard(partsFolder(model))) ?? () }
        let names = Set(wanted.flatMap { [$0.fileName, Self.arriving(part($0, of: model)).lastPathComponent] })
        for item in contents(partsFolder(model)) where !names.contains(item.lastPathComponent) { try? discard(item) }
    }

    /// The bytes of each file that lie in `parts`, by `partialName`: the place of a piece and its length.
    func partsHere(_ model: PinnedModel) -> [String: [(offset: Int64, length: Int64)]] {
        var found: [String: [(offset: Int64, length: Int64)]] = [:]
        for item in contents(partsFolder(model)) {
            let words = item.lastPathComponent.split(separator: ".")[0].split(separator: "-")
            guard words.count > 2, let offset = Int64(words[words.count - 1]), let size = FileState.of(item).size else { continue }
            found[String(words[words.count - 2]), default: []].append((offset, size))
        }
        return found
    }

    /// Makes a partial file end at `length`, for good.
    func cutPartial(_ file: PinnedFile, of model: PinnedModel, to length: Int64) throws {
        let url = partial(file, of: model)
        guard FileState.of(url).kind != .unknown else { throw POSIXError(.EIO) }
        guard let size = FileState.of(url).size, size > length else { return }
        try requireInside(url)
        let descriptor = open(url.path, O_WRONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard ftruncate(descriptor, length) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try DurableFile.sync(fileDescriptor: descriptor)
    }

    /// Makes a whole first part the partial file. A large part is on disk already, and copying it would
    /// write it a second time.
    @concurrent
    func begin(_ file: PinnedFile, of model: PinnedModel, with source: URL) async throws {
        let target = partial(file, of: model)
        try requireInside(target)
        try requireInside(source)
        try createFolder(target.deletingLastPathComponent())
        #if os(iOS)
        // The system made the file, and a moved one keeps its own protection. This is the folder's.
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: source.path)
        #endif
        try DurableFile.sync(source)
        guard rename(source.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try DurableFile.syncDirectory(target.deletingLastPathComponent())
        try DurableFile.syncDirectory(source.deletingLastPathComponent())
    }

    /// Copies the first `length` bytes of `source` behind the first `offset` bytes of a partial file
    /// and forces them to disk. Not stopped by a cancel: it takes a moment, and the bytes are there.
    @concurrent
    func append(_ source: URL, length: Int64, to file: PinnedFile, of model: PinnedModel, at offset: Int64) async throws {
        let target = partial(file, of: model)
        try requireInside(target)
        try requireInside(source)
        try createFolder(target.deletingLastPathComponent())
        let input = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        let isNew = FileState.of(target).kind == .nothing
        let output = open(target.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        do {
            // A shorter file would get a hole. The caller has lowered `offset` in that case.
            guard lseek(output, 0, SEEK_END) >= offset, ftruncate(output, offset) == 0, lseek(output, offset, SEEK_SET) == offset
            else { throw POSIXError(.EIO) }
            var left = length
            var room = [UInt8](repeating: 0, count: 1 << 20)
            while left > 0 {
                let count = read(input, &room, Int(min(left, Int64(room.count))))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(count < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO) }
                var written = 0
                while written < count {
                    let step = room.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + written, count - written) }
                    if step < 0, errno == EINTR { continue }
                    guard step > 0 else { throw POSIXError(step < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO) }
                    written += step
                }
                left -= Int64(count)
            }
            try DurableFile.sync(fileDescriptor: output)
            if isNew { try DurableFile.syncDirectory(target.deletingLastPathComponent()) }
        } catch {
            // Room for the next try, above all when the disk is full.
            ftruncate(output, offset)
            throw error
        }
    }
}
