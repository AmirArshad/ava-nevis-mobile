import AVCore
import Foundation

/// The part of the store that keeps `run.json` and fetches large files in parts. Everything that
/// touches a model's staged files runs inside its one operation, so a check, a removal or a
/// reservation excludes it.
extension PinnedModelStore {
    /// Parts of one model that may be asked for and not appended yet: 2 GB. A change of mind loses
    /// no more than that, and nothing that is committed.
    static let mostParts = 8
    static let preflightBytes: Int64 = 16
    /// Tries for one part at one source.
    static let triesPerPart = 5

    func arrivesInParts(_ file: PinnedFile) -> Bool { file.download.sizeBytes > environment.smallFileLimit }

    private func isStaged(_ file: PinnedFile, of model: PinnedModel) -> Bool {
        FileState.of(files.stagedFiles(model).appendingPathComponent(file.path)).kind != .nothing
    }

    private func ids(_ run: DownloadRun, of model: PinnedModel) -> Set<PartID> {
        Set(run.files.flatMap { name, file in
            file.parts.map { PartID(generation: run.generation, model: model.id, file: name, offset: $0.offset) }
        })
    }

    // MARK: The record

    /// Reads, changes and writes `run.json` in one go. Nothing about a run is kept in memory only.
    @discardableResult
    private func change(_ model: PinnedModel, _ edit: (inout DownloadRun) throws -> Void) throws -> DownloadRun {
        guard case .run(let old) = files.run(of: model) else { throw SetupFailure.storageProblem }
        var new = old
        try edit(&new)
        if new != old {
            try environment.checkpoint(.writingRun(new.state))
            try files.write(new, of: model)
        }
        return new
    }

    /// Makes it durable that a run is over. What to do about it comes afterwards: `endRun`.
    func mark(_ model: PinnedModel, _ state: DownloadRun.State) {
        do {
            try change(model) { if $0.state == .wanted { $0.state = state } }
        } catch {
            // On a full disk nothing can be written, but the record can be deleted, and without one
            // nothing goes on. What is still arriving is lost then.
            try? deleteRecord(of: model)
        }
    }

    /// Whether a record is there that would go on by itself, or one that cannot be read.
    func wouldGoOn(_ model: PinnedModel) -> Bool {
        switch files.run(of: model) {
        case .run(let run): run.state == .wanted
        case .noAccess: true
        case .absent, .damaged: false
        }
    }

    private func deleteRecord(of model: PinnedModel) throws {
        switch files.run(of: model) {
        case .noAccess: throw SetupFailure.storageProblem
        case .absent: break
        case .damaged: try files.discard(files.runFile(model))
        case .run(let run):
            // Without the record the length of a partial file is all there is to go by.
            for file in model.files {
                guard let entry = run.files[files.partialName(file)] else { continue }
                try files.cutPartial(file, of: model, to: entry.committed)
            }
            try files.deleteRun(of: model)
        }
    }

    private func consent(for model: PinnedModel) -> DownloadRun.Consent {
        .init(
            revision: model.revision, manifestDigest: model.manifestDigest,
            totalBytes: model.totalSizeBytes, allowsCellular: allowsCellular
        )
    }

    /// Goes on with every download that is still wanted since an earlier run of the app, and returns
    /// when they have ended. For the opening of the visible app, after it has told the store the
    /// choice about cellular data. A run that no longer fits what was agreed to, or that a build
    /// without `run.json` had its hands in, is cancelled instead: the person may have ended it there,
    /// and going on is their tap.
    func continueWanted() async {
        await performHousekeeping()
        await withTaskGroup(of: Void.self) { group in
            for model in catalogue.models {
                guard operations[model.id] == nil, case .run(let run) = files.run(of: model), isWanted(run, model) else { continue }
                // What cannot be read now is left alone.
                if files.cannotTell(model.files, in: files.stagedFiles(model))
                    || model.files.contains(where: { FileState.of(files.partial($0, of: model)).kind == .unknown }) { continue }
                if run.consent == consent(for: model), !wasChangedElsewhere(run, model) {
                    // Begun before anything else can run here, so that a cancel finds it.
                    guard let task = try? begin(.install, model.id, { try await self.performInstall(model, continuing: run.generation) })
                    else { continue }
                    group.addTask { await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() } }
                } else {
                    try? await runAlone(model) { await self.endRun(model, as: .cancelled) }
                }
            }
        }
    }

    /// Whether the files on disk are not as this build left them.
    ///
    /// One thing leaves no trace: another build that went on with the very small file at which this
    /// one was killed, and was stopped in it. A kill of this build looks the same.
    private func wasChangedElsewhere(_ run: DownloadRun, _ model: PinnedModel) -> Bool {
        let whole = model.files.filter { !arrivesInParts($0) }
        if let known = run.staged {
            let here = whole.filter { isStaged($0, of: model) }.map { files.partialName($0) }
            let missing = whole.filter { !known.contains(files.partialName($0)) }
            // Killed after a file was moved and before that was written: the next in order.
            let next = missing.first.map { files.partialName($0) }
            if !known.isSubset(of: here) || here.contains(where: { !known.contains($0) && $0 != next }) { return true }
            // One after the other, so only the first that is missing can have begun.
            let begun = whole.filter { !isStaged($0, of: model) }.dropFirst()
            if begun.contains(where: { FileState.of(files.partial($0, of: model)).kind != .nothing }) { return true }
        }
        return model.files.contains { file in
            guard arrivesInParts(file) else { return false }
            let entry = run.files[files.partialName(file)]
            // Killed between the move of a finished file and the note about it.
            if isStaged(file, of: model) { return entry.map { $0.committed != file.download.sizeBytes } ?? false }
            let here = FileState.of(files.partial(file, of: model)).size ?? 0
            guard let entry else { return here > 0 }
            // Killed while a part was copied: as much of it as had been written is there.
            if entry.isAppending, let part = entry.parts.first, part.offset == entry.committed {
                return here < entry.committed || here > part.end
            }
            return here != entry.committed
        }
    }

    /// The person agreed: writes that before anything connects. What is on disk counts as begun,
    /// also what a build without `run.json` left.
    ///
    /// - Parameter continuing: Without a new tap. Then nothing is agreed to here: the run on disk has
    ///   to be this one still, and wanted under the present choice.
    func beginRun(_ model: PinnedModel, continuing: UUID? = nil) async throws {
        files.pruneStaged(model)
        var run = DownloadRun(consent: consent(for: model))
        var old: DownloadRun?
        switch files.run(of: model) {
        case .absent: break
        case .damaged: try files.discard(files.runFile(model))
        case .noAccess: throw SetupFailure.storageProblem
        case .run(let found): old = found
        }
        let goesOn = old?.state == .wanted && old?.consent == run.consent
        if goesOn, let old { run.generation = old.generation }
        if let continuing, !goesOn || run.generation != continuing { throw CancellationError() }
        for file in model.files where arrivesInParts(file) && !isStaged(file, of: model) {
            let name = files.partialName(file)
            var entry = old?.files[name]
            entry = try settle(file, of: model, entry)
            if !goesOn { entry?.parts = [] }
            run.files[name] = entry
        }
        run.staged = stagedWhole(model)
        try Task.checkCancellation()
        do {
            try files.write(run, of: model)
        } catch where SetupFailure.meansFullStorage(error) {
            throw storageLow(for: model)
        }
        try environment.checkpoint(.runWritten)
        let generation = run.generation
        await transfer.end { [id = model.id] in $0.model == id && $0.generation != generation }
        files.discardParts(of: model, except: ids(run, of: model))
    }

    private func stagedWhole(_ model: PinnedModel) -> Set<String> {
        Set(model.files.filter { !arrivesInParts($0) && isStaged($0, of: model) }.map { files.partialName($0) })
    }

    /// After staged files were hashed: one that was wrong is gone and has to arrive again.
    func noteMissing(_ model: PinnedModel) throws {
        try change(model) { run in
            run.staged = stagedWhole(model)
            for file in model.files where arrivesInParts(file) && !isStaged(file, of: model) {
                let name = files.partialName(file)
                if run.files[name] == nil { run.files[name] = try settle(file, of: model, nil) }
            }
        }
    }

    /// Makes the partial file and what is known about it agree. The shorter one is right: what is
    /// behind `committed` may be half a part, and what is missing cannot be continued.
    private func settle(_ file: PinnedFile, of model: PinnedModel, _ known: DownloadRun.File?) throws -> DownloadRun.File {
        let partial = files.partial(file, of: model)
        // Not the same as an empty one, which would lose all that is committed.
        guard FileState.of(partial).kind != .unknown else { throw SetupFailure.storageProblem }
        if let size = FileState.of(partial).size, size > file.download.sizeBytes { try files.discard(partial) }
        let here = FileState.of(partial).size ?? 0
        if known == nil, here > 0 { try DurableFile.sync(partial) }
        var entry = known ?? DownloadRun.File(committed: here)
        if here > entry.committed { try files.cutPartial(file, of: model, to: entry.committed) }
        entry.committed = min(entry.committed, here)
        entry.isAppending = false
        entry.parts.removeAll { $0.offset < entry.committed || $0.end > file.download.sizeBytes }
        return entry
    }

    /// The one way a run ends: write it, cancel its tasks and wait until none exists, then delete
    /// the record. Killed on the way, the next launch does the rest.
    ///
    /// - Parameter takingIn: Whether what has arrived up to now is kept. Not at a launch: then nobody
    ///   can say whether it came before or after the end was written.
    func endRun(_ model: PinnedModel, as state: DownloadRun.State, takingIn: Bool = false) async {
        mark(model, state)
        try? environment.checkpoint(.runEnding)
        await transfer.end { [id = model.id] in $0.model == id }
        if takingIn { try? await takeIn(model, alsoUnfinished: true) }
        guard (try? deleteRecord(of: model)) != nil else { return }
        files.discardParts(of: model)
    }

    /// At launch: ends every task that no run on disk wants.
    func endUnwantedTasks() async {
        var wanted: [ModelID: UUID] = [:]
        var unknown: Set<ModelID> = []
        for model in catalogue.models {
            switch files.run(of: model) {
            case .run(let run) where isWanted(run, model): wanted[model.id] = run.generation
            case .noAccess: unknown.insert(model.id)
            case .run, .absent, .damaged: break
            }
        }
        await transfer.end { [wanted, unknown] in !unknown.contains($0.model) && wanted[$0.model] != $0.generation }
    }

    private func isWanted(_ run: DownloadRun, _ model: PinnedModel) -> Bool {
        run.state == .wanted && run.consent.manifestDigest == model.manifestDigest
    }

    /// At launch: finishes the end of a run that was cut off, and deletes parts nobody wants.
    func settleRun(_ model: PinnedModel) async {
        switch files.run(of: model) {
        case .noAccess: break
        case .absent: files.discardParts(of: model)
        case .run(let run) where isWanted(run, model): files.discardParts(of: model, except: ids(run, of: model))
        case .run, .damaged: await endRun(model, as: .cancelled)
        }
    }

    /// Writes the present choice about cellular data into a wanted run. A new choice is a new
    /// generation, so everything asked for under the old one is no longer wanted.
    @discardableResult
    func renew(_ model: PinnedModel) throws -> DownloadRun {
        try change(model) { run in
            guard run.state == .wanted, run.consent.allowsCellular != allowsCellular else { return }
            run.consent.allowsCellular = allowsCellular
            run.generation = UUID()
            for name in run.files.keys { run.files[name]?.parts = [] }
        }
    }

    // MARK: Preflight

    /// The first large file that is not here as a whole. `nil`: no part has to be asked for.
    func firstToAskFor(of model: PinnedModel) -> PinnedFile? {
        guard case .run(let run) = files.run(of: model) else { return nil }
        return model.files.first { file in
            guard arrivesInParts(file), !isStaged(file, of: model) else { return false }
            let name = files.partialName(file)
            guard let entry = run.files[name], entry.nextGap(size: file.download.sizeBytes, partSize: environment.partSize) == nil else { return true }
            return entry.parts.contains { part in
                FileState.of(files.part(PartID(generation: run.generation, model: model.id, file: name, offset: part.offset), of: model)).size != part.length
            }
        }
    }

    /// Asks each source for a few bytes of a large file, with every redirect checked before it is
    /// followed. Returns those that lead to an allowed address and answer with exactly these bytes of
    /// a file of the pinned size: only they are asked for parts.
    ///
    /// The first that serves gets the usual attempts. Every one after it is only there in case, so it
    /// gets one, and whatever is wrong with it only leaves it out.
    func preflight(_ file: PinnedFile, of model: PinnedModel, with connection: inout Connection) async throws -> [ModelSource] {
        try files.createFolder(files.partsFolder(model))
        let place = files.partsFolder(model).appendingPathComponent("preflight", isDirectory: false)
        let total = file.download.sizeBytes
        var good: [ModelSource] = []
        var last: SetupFailure?
        for source in model.sources {
            do {
                let url = try address(of: file, at: source)
                let delays = good.isEmpty ? Array(environment.retryDelays.prefix(Self.triesPerPart - 1)) : []
                try await keepTrying(file, of: model, delays: delays, with: &connection) { downloader throws(TransferFailure) in
                    unlink(place.path)
                    defer { unlink(place.path) }
                    try await downloader.fetchPart(url, offset: 0, length: min(Self.preflightBytes, total), total: total, into: place) { _ in }
                }
                good.append(source)
            } catch let unavailable as SourceUnavailable {
                last = unavailable.failure
            } catch let failure as SetupFailure where !good.isEmpty {
                last = failure
            }
        }
        guard let last, good.isEmpty else { return good }
        throw last
    }

    // MARK: Parts

    /// Appends the parts that have arrived, each file's in order: note the source, append, sync,
    /// write `committed`, delete the part. A kill at any of these loses nothing that is committed.
    private func takeIn(_ model: PinnedModel, alsoUnfinished: Bool = false) async throws {
        for file in model.files {
            let name = files.partialName(file)
            while case .run(let run) = files.run(of: model), let entry = run.files[name],
                  let part = entry.parts.first, part.offset == entry.committed {
                let whole = files.part(PartID(generation: run.generation, model: model.id, file: name, offset: part.offset), of: model)
                if let size = FileState.of(whole).size {
                    guard size == part.length else { try files.discard(whole); break }
                    try await append(whole, part.length, part, to: file, of: model)
                } else {
                    let arriving = ModelFiles.arriving(whole)
                    guard alsoUnfinished, let size = FileState.of(arriving).size, size > 0 else { break }
                    try await append(arriving, min(size, part.length), part, to: file, of: model)
                }
            }
        }
    }

    private func append(_ url: URL, _ length: Int64, _ part: DownloadRun.Part, to file: PinnedFile, of model: PinnedModel) async throws {
        let name = files.partialName(file)
        do {
            try files.note(part.source, for: file, of: model, from: part.offset)
            try change(model) { $0.files[name]?.isAppending = true }
            try await files.append(url, length: length, to: file, of: model, at: part.offset)
            try environment.checkpoint(.partAppended(part.offset))
            try change(model) { run in
                let end = part.offset + length
                run.files[name]?.committed = end
                run.files[name]?.isAppending = false
                run.files[name]?.parts.removeAll { $0.offset < end }
            }
            try environment.checkpoint(.partCommitted(part.offset))
            try files.discard(url)
        } catch where SetupFailure.meansFullStorage(error) {
            throw storageLow(for: model)
        }
    }

    /// Gives up a part that has no task: its beginning is kept if it can be, and the rest of it is
    /// a gap that is asked for anew.
    private func giveUp(_ part: DownloadRun.Part, generation: UUID, of file: PinnedFile, _ model: PinnedModel) async throws {
        let name = files.partialName(file)
        let url = files.part(PartID(generation: generation, model: model.id, file: name, offset: part.offset), of: model)
        let arriving = ModelFiles.arriving(url)
        if let size = FileState.of(arriving).size, size > 0, case .run(let run) = files.run(of: model),
           run.files[name]?.committed == part.offset {
            try await append(arriving, min(size, part.length), part, to: file, of: model)
        }
        try change(model) { $0.files[name]?.parts.removeAll { $0 == part } }
        for left in [url, arriving] { try files.discard(left) }
    }

    private enum Signal: Sendable {
        case part(PartEvent)
        case rested(PartID)
        case newChoice
    }

    /// Which source is asked next: our copy first, and none again that could not serve.
    private struct SourceChoice {
        let sources: [ModelSource]
        private var gone: Set<ModelSource> = []
        private var refused: [String: Set<ModelSource>] = [:]

        init(sources: [ModelSource]) { self.sources = sources }

        func usable(for file: String) -> [ModelSource] {
            sources.filter { !gone.contains($0) && refused[file]?.contains($0) != true }
        }

        /// - Parameter file: `nil` for all of them.
        mutating func leaveOut(_ source: ModelSource, for file: String?) {
            if let file { refused[file, default: []].insert(source) } else { gone.insert(source) }
        }
    }

    /// Fetches every large file that is missing. `sources`: those that may be asked, in order.
    func fetchParts(of model: PinnedModel, from sources: [ModelSource]) async throws {
        let (signals, continuation) = AsyncStream<Signal>.makeStream()
        transfer.follow(model.id) { continuation.yield(.part($0)) }
        choiceFollowers[model.id] = { continuation.yield(.newChoice) }
        var resting: [PartID: Task<Void, Never>] = [:]
        defer {
            transfer.unfollow(model.id)
            choiceFollowers[model.id] = nil
            for rest in resting.values { rest.cancel() }
        }
        try files.createFolder(files.partsFolder(model))

        /// The parts that have a task, with what each has received.
        var active = await transfer.tasks().filter { $0.key.model == model.id }
        var tries: [PartID: Int] = [:]
        var choice = SourceChoice(sources: sources)
        let limit = min(Self.mostParts, transfer.limit)
        var known = try renew(model)
        var iterator = signals.makeAsyncIterator()

        while true {
            try Task.checkCancellation()
            var run = try renew(model)
            guard run.state == .wanted else { throw CancellationError() }
            if run.generation != known.generation {
                let generation = run.generation
                await transfer.end { [id = model.id] in $0.model == id && $0.generation != generation }
                for file in model.files {
                    guard let part = known.files[files.partialName(file)]?.parts.first else { continue }
                    try await giveUp(part, generation: known.generation, of: file, model)
                }
                files.discardParts(of: model, except: ids(run, of: model))
                try files.createFolder(files.partsFolder(model))
                for rest in resting.values { rest.cancel() }
                (active, resting, tries, known) = ([:], [:], [:], run)
                continue
            }

            try await takeIn(model)
            let missing = model.files.filter { arrivesInParts($0) && !isStaged($0, of: model) }
            guard !missing.isEmpty else { return }
            var isAnyFinished = false
            for file in missing {
                guard case .run(let run) = files.run(of: model) else { throw SetupFailure.storageProblem }
                guard run.files[files.partialName(file)]?.committed == file.download.sizeBytes else { continue }
                try await finish(file, of: model)
                isAnyFinished = true
            }
            // It took a while, and the choice may be another one now.
            if isAnyFinished { continue }

            guard case .run(let latest) = files.run(of: model) else { throw SetupFailure.storageProblem }
            for file in missing {
                let name = files.partialName(file)
                for part in latest.files[name]?.parts ?? [] where !choice.usable(for: name).contains(part.source) {
                    let id = PartID(generation: latest.generation, model: model.id, file: name, offset: part.offset)
                    let isHere = FileState.of(files.part(id, of: model)).size == part.length
                    guard active[id] == nil, !isHere else { continue }
                    try await giveUp(part, generation: latest.generation, of: file, model)
                }
            }

            // From here to the last `start` nothing else can run in this actor.
            run = try renew(model)
            guard run.state == .wanted, run.generation == known.generation, !Task.isCancelled else { continue }
            run = try change(model) { run in
                for file in missing {
                    let name = files.partialName(file)
                    while let entry = run.files[name],
                          let gap = entry.nextGap(size: file.download.sizeBytes, partSize: environment.partSize),
                          // The next piece to append is always asked for: the others wait for it.
                          run.outstanding < limit || gap.offset == entry.committed,
                          let source = choice.usable(for: name).first {
                        run.files[name]?.add(.init(offset: gap.offset, length: gap.length, source: source))
                    }
                }
            }
            known = run
            try environment.checkpoint(.partsWritten)
            for file in missing {
                let name = files.partialName(file)
                for part in run.files[name]?.parts ?? [] where active.count < limit {
                    let id = PartID(generation: run.generation, model: model.id, file: name, offset: part.offset)
                    guard active[id] == nil, resting[id] == nil else { continue }
                    let place = files.part(id, of: model)
                    if let size = FileState.of(place).size {
                        if size == part.length { continue }
                        try files.discard(place)
                    }
                    transfer.start(PartRequest(
                        id: id, url: try address(of: file, at: part.source), length: part.length,
                        total: file.download.sizeBytes, allowsCellular: run.consent.allowsCellular, place: place
                    ))
                    active[id] = 0
                    try environment.checkpoint(.partStarted(part.offset))
                }
            }
            // Nothing would ever wake this up again.
            guard !active.isEmpty || !resting.isEmpty else { throw SetupFailure.storageProblem }

            var isNews = false
            while !isNews {
                guard let signal = await iterator.next() else { throw CancellationError() }
                switch signal {
                case .part(.progress(let id, let received)):
                    guard active[id] != nil else { continue }
                    active[id] = received
                    board.progress(files.stagedBytes(model, receiving: active), of: model.totalSizeBytes, for: model.id)
                case .part(.waiting(let id, let reason)):
                    if active[id] != nil { board.set(.waiting(reason), for: model.id) }
                case .part(.arrived(let id)):
                    guard active.removeValue(forKey: id) != nil else { continue }
                    board.progress(files.stagedBytes(model, receiving: active), of: model.totalSizeBytes, for: model.id)
                    try environment.checkpoint(.partArrived(id.offset))
                    isNews = true
                case .part(.failed(let id, let failure)):
                    guard active.removeValue(forKey: id) != nil else { continue }
                    isNews = true
                    // An older generation is dealt with above, whatever became of it.
                    guard case .run(let run) = files.run(of: model), run.generation == id.generation,
                          let file = missing.first(where: { files.partialName($0) == id.file }),
                          let part = run.files[id.file]?.parts.first(where: { $0.offset == id.offset })
                    else { continue }
                    let count = tries[id, default: 0] + 1
                    let mayTryAgain = count < Self.triesPerPart && count <= environment.retryDelays.count
                    do {
                        // Cancelled by the system and not by us: a connection like any other that was lost.
                        let reason = failure == .cancelled ? TransferFailure.connection("the connection was lost") : failure
                        guard try step(after: reason, file, of: model, mayTryAgain: mayTryAgain) == .tryAgain else { continue }
                        tries[id] = count
                        let delay = environment.retryDelays[count - 1]
                        resting[id] = Task {
                            try? await Task.sleep(for: delay)
                            continuation.yield(.rested(id))
                        }
                    } catch let unavailable as SourceUnavailable {
                        choice.leaveOut(part.source, for: unavailable.isForAllFiles ? nil : id.file)
                        guard !choice.usable(for: id.file).isEmpty else { throw unavailable.failure }
                        tries[id] = nil
                    }
                case .rested(let id):
                    isNews = resting.removeValue(forKey: id) != nil
                case .newChoice:
                    isNews = true
                }
            }
        }
    }

    /// After a verified file has left the partial folder, or a wrong one was deleted.
    func forgetParts(of file: PinnedFile, _ model: PinnedModel) throws {
        let name = files.partialName(file)
        try change(model) { run in
            if arrivesInParts(file) { run.files[name] = nil } else if isStaged(file, of: model) { run.staged?.insert(name) }
        }
    }
}
