import AVCore
import Foundation

/// The part of the store that keeps `run.json` and fetches large files in parts. Everything that
/// touches a model's staged files runs inside its one operation, so a check, a removal or a
/// reservation excludes it.
extension PinnedModelStore {
    /// Parts of one model that may be asked for and not appended yet: 2 GB. A change of mind loses
    /// no more than that, and nothing that is committed. All small files together count as one.
    static let mostParts = 8
    static let preflightBytes: Int64 = 16
    /// Tries for one part at one source.
    static let triesPerPart = 5

    /// The others arrive whole, through the app itself. Only when the app is left are they handed
    /// over too, each as one part: then `run.json` has an entry for them.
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
                try files.cutPartial(file, of: model, to: isMoved(entry, of: file, model, run.generation) ? entry.parts[0].end : entry.committed)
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
    public func continueWanted() async {
        await performHousekeeping()
        await withTaskGroup(of: Void.self) { group in
            for model in catalogue.models {
                while true {
                    await afterTakingIn(model.id)
                    guard operations[model.id] == nil, case .run(let run) = files.run(of: model), isWanted(run, model) else { break }
                    let isSwipedAway = await wasSwipedAway(run, model)
                    // While the system still owed news, the person may have chosen anew about cellular
                    // data, or deliveries were taken in. Then it is looked at again.
                    guard operations[model.id]?.kind != .takeIn, case .run(let now) = files.run(of: model), now.generation == run.generation
                    else { continue }
                    // Or the person tapped: then this is theirs.
                    if isSwipedAway, operations[model.id] == nil {
                        try? await runAlone(model) { await self.endRun(model, as: .cancelled, takingIn: true) }
                    }
                    break
                }
                guard operations[model.id] == nil, case .run(let run) = files.run(of: model), isWanted(run, model) else { continue }
                // What cannot be read now is left alone.
                if cannotTell(model) { continue }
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

    /// Swiping the app away cancels its tasks for good. The system says so of each, or nothing is
    /// known any more of a part that had a task. Nothing goes on then before a tap.
    private func wasSwipedAway(_ run: DownloadRun, _ model: PinnedModel) async -> Bool {
        guard transfer.outlivesApp else { return false }
        let owed = handedOver(run, of: model).union(run.unsettled ?? [])
        let parts = ids(run, of: model).union(owed)
        guard !parts.isEmpty else { return false }
        let fates = await transfer.fates(of: parts, owed: owed)
        // What is no longer in the record was dealt with meanwhile, or ended by the app itself.
        guard case .run(let now) = files.run(of: model) else { return false }
        return fates.values.contains(.failed(.userQuit))
            || owed.intersection(handedOver(now, of: model).union(now.unsettled ?? [])).contains { fates[$0] == nil }
    }

    /// Before tasks of older generations are ended: what is known of them now was not swiped away,
    /// and afterwards nothing would be known.
    func settleKnown(_ model: PinnedModel) async {
        guard case .run(let run) = files.run(of: model), let parts = run.unsettled else { return }
        let known = await transfer.fates(of: parts, owed: []).filter { $0.value != .failed(.userQuit) }.keys
        _ = try? change(model) { $0.unsettled?.subtract(known) }
    }

    /// Those with a task that outlives the app.
    private func handedOver(_ run: DownloadRun, of model: PinnedModel) -> Set<PartID> {
        // One that was moved has no task and no file of its own any more, whether or not that could be written.
        let moved = Set(model.files.compactMap { file in
            run.files[files.partialName(file)].flatMap { isMoved($0, of: file, model, run.generation) ? files.partialName(file) : nil }
        })
        return ids(run, of: model).filter { id in
            run.files[id.file]?.parts.first { $0.offset == id.offset }?.isHandedOver == true && !(id.offset == 0 && moved.contains(id.file))
        }
    }

    private func cannotTell(_ model: PinnedModel) -> Bool {
        files.cannotTell(model.files, in: files.stagedFiles(model))
            || model.files.contains { FileState.of(files.partial($0, of: model)).kind == .unknown }
    }

    /// Whether the files on disk are not as this build left them.
    ///
    /// One thing leaves no trace: another build that went on with the very small file at which this
    /// one was killed, and was stopped in it. A kill of this build looks the same.
    private func wasChangedElsewhere(_ run: DownloadRun, _ model: PinnedModel) -> Bool {
        let whole = model.files.filter { !arrivesInParts($0) && run.files[files.partialName($0)] == nil }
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
            let entry = run.files[files.partialName(file)]
            guard arrivesInParts(file) || entry != nil else { return false }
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
        do {
            try noteMoved(model)
        } catch where SetupFailure.meansFullStorage(error) {
            throw storageLow(for: model)
        }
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
        for file in model.files where !isStaged(file, of: model) {
            let name = files.partialName(file)
            guard arrivesInParts(file) || old?.files[name] != nil else { continue }
            var entry = try settle(file, of: model, old?.files[name])
            if !goesOn { entry.parts = [] }
            // A new run begins small files the usual way.
            if arrivesInParts(file) || goesOn { run.files[name] = entry }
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
        // Only what is there now. A download can begin while this waits, and its tasks are wanted.
        let seen = Set(await transfer.tasks().keys)
        for model in catalogue.models { await settleKnown(model) }
        // No more waiting from here to the end.
        var wanted: [ModelID: UUID] = [:]
        var unknown: Set<ModelID> = []
        for model in catalogue.models {
            switch files.run(of: model) {
            case .run(let run) where isWanted(run, model): wanted[model.id] = run.generation
            case .noAccess: unknown.insert(model.id)
            case .run, .absent, .damaged: break
            }
        }
        await transfer.end { [wanted, unknown] in seen.contains($0) && !unknown.contains($0.model) && wanted[$0.model] != $0.generation }
    }

    private func isWanted(_ run: DownloadRun, _ model: PinnedModel) -> Bool {
        run.state == .wanted && run.consent.manifestDigest == model.manifestDigest
    }

    /// At launch: finishes the end of a run that was cut off, and deletes parts nobody wants.
    func settleRun(_ model: PinnedModel) async {
        switch files.run(of: model) {
        case .noAccess: break
        case .absent: files.discardParts(of: model)
        case .run(let run) where isWanted(run, model):
            // On a full disk nothing is decided yet, and the parts behind it stay.
            guard (try? noteMoved(model)) != nil else { break }
            files.discardParts(of: model, except: ids(run, of: model).union(run.unsettled ?? []))
        case .run, .damaged: await endRun(model, as: .cancelled)
        }
    }

    /// Writes the present choice about cellular data into a wanted run. A new choice is a new
    /// generation, so everything asked for under the old one is no longer wanted. Where nobody is at
    /// the download, the choice is no tap for it: what a swipe away left stays to be looked at.
    /// The parts that are here already go along: the choice is about what is still to be fetched.
    @discardableResult
    func renew(_ model: PinnedModel) throws -> DownloadRun {
        try noteMoved(model)
        var here: [(old: PartID, new: PartID)] = []
        let renewed = try change(model) { run in
            guard run.state == .wanted, run.consent.allowsCellular != allowsCellular else { return }
            let whole = ids(run, of: model).filter { id in
                run.files[id.file]?.parts.first { $0.offset == id.offset }.map { FileState.of(files.part(id, of: model)).size == $0.length } == true
            }
            if operations[model.id]?.kind != .install {
                let parts = handedOver(run, of: model).subtracting(whole).union(run.unsettled ?? [])
                run.unsettled = parts.isEmpty ? nil : parts
            }
            run.consent.allowsCellular = allowsCellular
            let old = run.generation
            run.generation = UUID()
            for (name, file) in run.files {
                run.files[name]?.parts = file.parts.compactMap { part in
                    let id = PartID(generation: old, model: model.id, file: name, offset: part.offset)
                    // It is on its way into the partial file, which needs its record and has its address.
                    let isAppended = file.isAppending && part.offset == file.committed
                    guard isAppended || whole.contains(id) else { return nil }
                    var part = part
                    part.isHandedOver = nil
                    if !isAppended {
                        var new = id
                        new.generation = run.generation
                        here.append((id, new))
                    }
                    return part
                }
            }
        }
        // Killed before this, or without success, they are asked for again.
        for (old, new) in here { _ = rename(files.part(old, of: model).path, files.part(new, of: model).path) }
        return renewed
    }

    // MARK: Preflight

    /// The file to ask each source about. `nil`: nothing has to be asked for in parts.
    func firstToAskFor(of model: PinnedModel) -> PinnedFile? {
        guard case .run(let run) = files.run(of: model) else { return nil }
        // A large one if there is any: those are sent on to another address.
        return (model.files.filter(arrivesInParts) + model.files.filter { !arrivesInParts($0) }).first { file in
            guard !isStaged(file, of: model) else { return false }
            let name = files.partialName(file)
            // It may have to be handed over when the app is left.
            guard arrivesInParts(file) || run.files[name] != nil else { return transfer.outlivesApp }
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
    /// Asked twice. The first time it stops at the first source that serves, which gets the usual
    /// attempts. Every one after it is only there in case, so it gets one, and whatever is wrong with
    /// it only leaves it out. Nor is it waited for when the app is left: what passed until then is
    /// handed over. The first answer is waited for, as nothing goes to the system unchecked.
    /// - Parameter found: What the first time returned.
    /// - Parameter isNeeded: None of `found` can serve any more, so the others are asked like the first.
    /// - Returns: Those that passed, and whether one was not waited for because the app was left.
    func preflight(
        _ file: PinnedFile, of model: PinnedModel, after found: [ModelSource] = [], isNeeded: Bool = false, with connection: inout Connection
    ) async throws -> (sources: [ModelSource], isGivenUp: Bool) {
        let isFirst = found.isEmpty
        let sources = found.last.flatMap { model.sources.firstIndex(of: $0) }.map { model.sources[($0 + 1)...] } ?? model.sources[...]
        guard !sources.isEmpty else { return (found, false) }
        try files.createFolder(files.partsFolder(model))
        let place = files.partsFolder(model).appendingPathComponent("preflight", isDirectory: false)
        let total = file.download.sizeBytes
        var good = found
        var last: SetupFailure?
        var isGivenUp = false
        for source in sources {
            do {
                let url = try address(of: file, at: source)
                let isOnlyInCase = !good.isEmpty && !isNeeded
                let delays = !isOnlyInCase ? Array(environment.retryDelays.prefix(Self.triesPerPart - 1)) : []
                if isOnlyInCase { smallFetches.insert(model.id) }
                defer { smallFetches.remove(model.id) }
                try await keepTrying(file, of: model, delays: delays, with: &connection) { downloader throws(TransferFailure) in
                    unlink(place.path)
                    defer { unlink(place.path) }
                    try await downloader.fetchPart(url, offset: 0, length: min(Self.preflightBytes, total), total: total, into: place) { _ in }
                }
                good.append(source)
                if isFirst { break }
            } catch is AppWasLeft {
                isGivenUp = true
                break
            } catch let unavailable as SourceUnavailable {
                last = unavailable.failure
            } catch let failure as SetupFailure where !good.isEmpty {
                last = failure
            }
        }
        if good.isEmpty, let last { throw last }
        try change(model) { $0.checked = good }
        return (good, isGivenUp)
    }

    // MARK: Parts

    /// Appends the parts that have arrived, each file's in order: note the source, append, sync,
    /// write `committed`, delete the part. A kill at any of these loses nothing that is committed.
    private func takeIn(_ model: PinnedModel, alsoUnfinished: Bool = false) async throws {
        for file in model.files {
            let name = files.partialName(file)
            while case .run(let run) = files.run(of: model), let entry = run.files[name],
                  let part = entry.parts.first, part.offset == entry.committed {
                // At the end of a run everything that is here is kept, also after a cancel.
                if !alsoUnfinished { try Task.checkCancellation() }
                let whole = files.part(PartID(generation: run.generation, model: model.id, file: name, offset: part.offset), of: model)
                if let size = FileState.of(whole).size {
                    guard size == part.length else { try files.discard(whole); break }
                    try await append(whole, part.length, part, isWhole: true, to: file, of: model)
                } else if isMoved(entry, of: file, model, run.generation) {
                    try note(part.end, of: file, model)
                } else {
                    let arriving = ModelFiles.arriving(whole)
                    guard alsoUnfinished, let size = FileState.of(arriving).size, size > 0 else { break }
                    try await append(arriving, min(size, part.length), part, to: file, of: model)
                }
            }
        }
    }

    /// Whether the app ended between the move of a whole first part and the note about it. Then the part
    /// is gone from its place, and the partial file has exactly its length. A part that is copied stays
    /// in its place until the note is written.
    private func isMoved(_ entry: DownloadRun.File, of file: PinnedFile, _ model: PinnedModel, _ generation: UUID) -> Bool {
        guard entry.isAppending, entry.committed == 0, let part = entry.parts.first, part.offset == 0,
              FileState.of(files.partial(file, of: model)).size == part.length else { return false }
        let place = files.part(PartID(generation: generation, model: model.id, file: files.partialName(file), offset: 0), of: model)
        return FileState.of(place).kind == .nothing
    }

    /// Before anything is decided by `committed`, or a first part that is here would be fetched again.
    private func noteMoved(_ model: PinnedModel) throws {
        guard case .run(let run) = files.run(of: model) else { return }
        for file in model.files {
            guard let entry = run.files[files.partialName(file)], isMoved(entry, of: file, model, run.generation) else { continue }
            try note(entry.parts[0].end, of: file, model)
        }
    }

    /// Up to `end` everything is in the partial file.
    private func note(_ end: Int64, of file: PinnedFile, _ model: PinnedModel) throws {
        let name = files.partialName(file)
        try change(model) { run in
            run.files[name]?.committed = end
            run.files[name]?.isAppending = false
            run.files[name]?.parts.removeAll { $0.offset < end }
        }
    }

    /// - Parameter isWhole: Nobody writes to `url` any more, so the first part can become the partial file.
    private func append(
        _ url: URL, _ length: Int64, _ part: DownloadRun.Part, isWhole: Bool = false, to file: PinnedFile, of model: PinnedModel
    ) async throws {
        let name = files.partialName(file)
        do {
            try files.note(part.source, for: file, of: model, from: part.offset)
            try change(model) { $0.files[name]?.isAppending = true }
            if isWhole, part.offset == 0 {
                try await files.begin(file, of: model, with: url)
            } else {
                try await files.append(url, length: length, to: file, of: model, at: part.offset)
            }
            try environment.checkpoint(.partAppended(part.offset))
            try note(part.offset + length, of: file, model)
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
        try change(model) { $0.files[name]?.parts.removeAll { $0.offset == part.offset } }
        for left in [url, arriving] { try files.discard(left) }
    }

    enum Signal: Sendable {
        case part(PartEvent)
        case rested(PartID)
        case newChoice
        /// Somebody waits until everything before this was dealt with.
        case flush
    }

    /// Which source is asked next: our copy first, and none again that could not serve.
    private struct SourceChoice {
        /// Only those that passed the check.
        var sources: [ModelSource]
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

    /// Writes down what is asked for next, then starts it. Nothing else can run in this actor
    /// meanwhile. Call it only while the run is wanted.
    private func handOver(
        _ model: PinnedModel, from choice: SourceChoice, active: inout [PartID: Int64], resting: Set<PartID> = []
    ) throws -> DownloadRun {
        let limit = min(Self.mostParts, transfer.limit)
        let missing = model.files.filter { !isStaged($0, of: model) }
        let large = Set(missing.filter(arrivesInParts).map { files.partialName($0) })
        /// All small files together count as one.
        func count(_ names: [String]) -> Int {
            let ofLarge = names.count { large.contains($0) }
            return ofLarge + (ofLarge < names.count ? 1 : 0)
        }
        var run = try change(model) { run in
            for file in missing {
                let name = files.partialName(file)
                while let entry = run.files[name],
                      let gap = entry.nextGap(size: file.download.sizeBytes, partSize: environment.partSize),
                      // The next piece to append is always asked for: the others wait for it.
                      !large.contains(name) || gap.offset == entry.committed
                        || count(run.files.flatMap { name, file in file.parts.map { _ in name } }) < limit,
                      let source = choice.usable(for: name).first {
                    run.files[name]?.add(.init(offset: gap.offset, length: gap.length, source: source))
                }
            }
        }
        try environment.checkpoint(.partsWritten)
        var started: Set<PartID> = []
        for file in missing {
            let name = files.partialName(file)
            for part in run.files[name]?.parts ?? [] where !large.contains(name) || count(active.keys.map(\.file)) < limit {
                let id = PartID(generation: run.generation, model: model.id, file: name, offset: part.offset)
                guard active[id] == nil, !resting.contains(id) else { continue }
                let place = files.part(id, of: model)
                if let size = FileState.of(place).size {
                    if size == part.length { continue }
                    try files.discard(place)
                }
                guard choice.usable(for: name).contains(part.source) else { continue }
                transfer.start(PartRequest(
                    id: id, url: try address(of: file, at: part.source), length: part.length,
                    total: file.download.sizeBytes, allowsCellular: run.consent.allowsCellular, place: place
                ))
                active[id] = 0
                started.insert(id)
                try environment.checkpoint(.partStarted(part.offset))
            }
        }
        if transfer.outlivesApp, !started.isEmpty {
            run = try change(model) { run in
                for id in started {
                    guard let index = run.files[id.file]?.parts.firstIndex(where: { $0.offset == id.offset }) else { continue }
                    run.files[id.file]?.parts[index].isHandedOver = true
                }
            }
            try environment.checkpoint(.handedOver)
        }
        return run
    }

    /// Before the small files are fetched, so that the system is at work whenever the app is left.
    /// Returns the parts that are with the system then.
    func handOverAhead(_ model: PinnedModel, from sources: [ModelSource]) async throws -> Set<PartID> {
        try files.createFolder(files.partsFolder(model))
        var active = await transfer.tasks().filter { $0.key.model == model.id }
        try Task.checkCancellation()
        guard try renew(model).state == .wanted else { throw CancellationError() }
        _ = try handOver(model, from: SourceChoice(sources: sources), active: &active)
        return Set(active.keys)
    }

    /// The app was left: what is still missing of the small files becomes parts too.
    func handOverSmallFiles(_ model: PinnedModel) throws {
        try change(model) { run in
            for file in model.files where !arrivesInParts(file) && !isStaged(file, of: model) {
                let name = files.partialName(file)
                if run.files[name] == nil { run.files[name] = try settle(file, of: model, nil) }
            }
        }
    }

    // MARK: Without the app on screen

    /// The app was started or woken because the system has something for `session`. Takes in what
    /// has arrived, asks for what comes next and hashes what is whole, as far as the time allows.
    /// What is left waits for the next opening of the app. It checks no installed model, and reads
    /// nothing but the files of downloads.
    ///
    /// Cancel it when the time is over. Before the first unlock after a restart nothing can be read,
    /// and then nothing is done.
    public func takeDeliveries(of session: String) async {
        let wait = Task { await transfer.delivered(session) }
        deliveryWaits.insert(wait)
        if isOnScreen { wait.cancel() }
        _ = await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        deliveryWaits.remove(wait)
        guard !Task.isCancelled else { return }
        if operations.isEmpty { await endUnwantedTasks() }
        for model in catalogue.models {
            guard !Task.isCancelled else { return }
            if operations[model.id] != nil {
                // The app was only suspended, and the download itself deals with it.
                await waitUntilIdle(model.id)
            } else if case .run(let run) = files.run(of: model), isWanted(run, model),
                      let task = try? begin(.takeIn, model.id, { try await self.takeDelivered(model) }) {
                await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() }
            }
        }
    }

    private func takeDelivered(_ model: PinnedModel) async throws {
        guard case .run(let run) = files.run(of: model), isWanted(run, model), !cannotTell(model) else { return }
        // Before anything is appended: that would cover up what another build did, and the person may
        // have ended the download there. Another choice about cellular data stays in the record.
        if wasChangedElsewhere(run, model) { return await endRun(model, as: .cancelled) }
        try await takeIn(model)
        try await refill(model)
        for file in model.files where file.packed == nil && !isStaged(file, of: model) {
            guard case .run(let run) = files.run(of: model),
                  run.files[files.partialName(file)]?.committed == file.download.sizeBytes else { continue }
            do {
                try await finish(file, of: model)
            } catch let failure as SetupFailure {
                guard case .verificationFailed = failure.error else { throw failure }
                await endRun(model, as: .failed, takingIn: true)
                throw failure
            }
        }
    }

    private func forgetTask(of id: PartID, in run: inout DownloadRun) {
        guard let index = run.files[id.file]?.parts.firstIndex(where: { $0.offset == id.offset }) else { return }
        run.files[id.file]?.parts[index].isHandedOver = nil
    }

    /// Asks for the next parts without the app on screen: only when everything that was asked for is
    /// accounted for, only from sources that passed the check in the foreground, and only under the
    /// choice that holds now. Any doubt is left to the next opening.
    private func refill(_ model: PinnedModel) async throws {
        guard transfer.outlivesApp, case .run(let before) = files.run(of: model) else { return }
        let owed = handedOver(before, of: model)
        var fates: [PartID: PartFate], active: [PartID: Int64]
        // What ended between the two questions is not lost: it would be fetched twice.
        repeat {
            try Task.checkCancellation()
            fates = await transfer.fates(of: ids(before, of: model), owed: owed)
            active = await transfer.tasks().filter { $0.key.model == model.id }
        } while fates.contains { $0.value == .underWay && active[$0.key] == nil }
        try Task.checkCancellation()
        guard case .run(let run) = files.run(of: model), run == before, isWanted(run, model) else { return }
        let failed = fates.compactMap { id, fate in
            switch fate {
            case .underWay, .arrived, .failed(.userQuit): nil as PartID?
            case .failed: id
            }
        }
        if !failed.isEmpty {
            // Told only once, so it is written down: this part has no task any more, and that was
            // not the person's doing.
            try change(model) { run in for id in failed { forgetTask(of: id, in: &run) } }
            return
        }
        guard run.unsettled?.isEmpty != false, run.consent.allowsCellular == allowsCellular, let checked = run.checked, !checked.isEmpty,
              !fates.values.contains(.failed(.userQuit)), owed.allSatisfy({ fates[$0] != nil })
        else { return }
        if let free = environment.freeBytes(files.staging), free < neededBytes(for: model, staged: files.stagedBytes(model, receiving: active)) { return }
        try files.createFolder(files.partsFolder(model))
        _ = try handOver(model, from: SourceChoice(sources: checked), active: &active)
    }

    /// Whether the app is on screen. Without it nothing is fetched that needs it, so what is missing
    /// is handed over to the system. Returns when that is done.
    ///
    /// - Parameter order: Grows with each change, so that one that comes late changes nothing.
    public func setAppLeft(_ left: Bool, order: Int) async {
        guard order > lastAppChange else { return }
        (lastAppChange, isLeft) = (order, left)
        // Nobody suspends the app now, so what the system has not told yet can come later.
        // For the same reason nobody has to wait until a download is idle.
        if !left {
            for wait in deliveryWaits { wait.cancel() }
            for id in Array(idleWaiters.keys) { tellIdle(id) }
        }
        guard isHandingOver else { return }
        for id in smallFetches { attempts[id]?.cancel() }
        for (id, operation) in operations where operation.kind == .install { await waitUntilIdle(id) }
    }

    var isHandingOver: Bool { isLeft && transfer.outlivesApp }
    /// Known only once the app has said so: after a start in the background nobody has.
    private var isOnScreen: Bool { lastAppChange > 0 && !isLeft }

    /// Until the operation waits for news or has ended, or the caller is cancelled.
    private func waitUntilIdle(_ model: ModelID) async {
        _ = await Self.result(of: Task { await self.idle(model) })
    }

    private func idle(_ model: ModelID) async {
        await withCheckedContinuation { continuation in
            guard operations[model] != nil, !isOnScreen else { return continuation.resume() }
            idleWaiters[model, default: []].append(continuation)
            followers[model]?(.flush)
        }
    }

    func tellIdle(_ model: ModelID) {
        for waiter in idleWaiters.removeValue(forKey: model) ?? [] { waiter.resume() }
    }

    /// What takes in deliveries is short, and nobody asked for it: whoever comes meanwhile waits.
    func afterTakingIn(_ model: ModelID) async {
        while let operation = operations[model], operation.kind == .takeIn { _ = await operation.task.value }
    }

    /// Fetches every file that `run.json` has an entry for. `sources`: those that may be asked, in order.
    /// - Parameter isAnyUnchecked: The check of another one was given up when the app was left.
    func fetchParts(of model: PinnedModel, from sources: [ModelSource], isAnyUnchecked: Bool, ahead: Set<PartID>) async throws {
        let (signals, continuation) = AsyncStream<Signal>.makeStream()
        transfer.follow(model.id) { continuation.yield(.part($0)) }
        followers[model.id] = { continuation.yield($0) }
        var resting: [PartID: Task<Void, Never>] = [:]
        defer {
            transfer.unfollow(model.id)
            followers[model.id] = nil
            for rest in resting.values { rest.cancel() }
        }
        try files.createFolder(files.partsFolder(model))

        /// The parts that have a task, with what each has received.
        var active = await transfer.tasks().filter { $0.key.model == model.id }
        // What failed while the small files were fetched was told to nobody.
        for case (let id, .failed(let failure)) in await transfer.fates(of: ahead.subtracting(active.keys), owed: []) {
            active[id] = 0
            continuation.yield(.part(.failed(id, failure)))
        }
        var tries: [PartID: Int] = [:]
        var choice = SourceChoice(sources: sources)
        var isAnyUnchecked = isAnyUnchecked
        var known = try renew(model)
        // Whoever began to wait before this was heard has no `flush` in the stream.
        var mayTellIdle = true
        var iterator = signals.makeAsyncIterator()

        while true {
            try Task.checkCancellation()
            var run = try renew(model)
            guard run.state == .wanted else { throw CancellationError() }
            if run.generation != known.generation {
                let generation = run.generation
                await transfer.end { [id = model.id] in $0.model == id && $0.generation != generation }
                for file in model.files {
                    let name = files.partialName(file)
                    guard let part = known.files[name]?.parts.first else { continue }
                    // It was here already and went along.
                    let place = files.part(PartID(generation: generation, model: model.id, file: name, offset: part.offset), of: model)
                    if FileState.of(place).size == part.length { continue }
                    try await giveUp(part, generation: known.generation, of: file, model)
                }
                files.discardParts(of: model, except: ids(run, of: model))
                try files.createFolder(files.partsFolder(model))
                for rest in resting.values { rest.cancel() }
                (active, resting, tries, known) = ([:], [:], [:], run)
                continue
            }

            try await takeIn(model)
            guard case .run(let now) = files.run(of: model) else { throw SetupFailure.storageProblem }
            let missing = model.files.filter { !isStaged($0, of: model) && (arrivesInParts($0) || now.files[files.partialName($0)] != nil) }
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

            run = try renew(model)
            guard run.state == .wanted, run.generation == known.generation, !Task.isCancelled else { continue }
            known = try handOver(model, from: choice, active: &active, resting: Set(resting.keys))
            // Nothing would ever wake this up again.
            guard !active.isEmpty || !resting.isEmpty else { throw SetupFailure.storageProblem }

            if mayTellIdle { tellIdle(model.id) }
            mayTellIdle = false
            // Whatever changes the files ends the loop below. Progress comes many times a second.
            let staged = files.staged(model)
            var isNews = false
            while !isNews {
                guard let signal = await iterator.next() else { throw CancellationError() }
                switch signal {
                case .part(.progress(let id, let received)):
                    guard active[id] != nil else { continue }
                    active[id] = received
                    board.progress(staged.bytes(receiving: active), of: model.totalSizeBytes, for: model.id)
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
                    if part.isHandedOver == true, failure != .userQuit { try change(model) { forgetTask(of: id, in: &$0) } }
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
                        if choice.usable(for: id.file).isEmpty, isAnyUnchecked {
                            isAnyUnchecked = false
                            var connection = connect(for: model.id)
                            defer { connection.downloader.shutDown() }
                            choice.sources = try await preflight(file, of: model, after: choice.sources, isNeeded: true, with: &connection).sources
                        }
                        guard !choice.usable(for: id.file).isEmpty else { throw unavailable.failure }
                        tries[id] = nil
                    }
                case .rested(let id):
                    isNews = resting.removeValue(forKey: id) != nil
                case .newChoice:
                    isNews = true
                case .flush:
                    (isNews, mayTellIdle) = (true, true)
                    // The app may be suspended before the pause is over.
                    if isLeft {
                        for rest in resting.values { rest.cancel() }
                        resting = [:]
                    }
                }
            }
        }
    }

    /// After a verified file has left the partial folder, or a wrong one was deleted.
    func forgetParts(of file: PinnedFile, _ model: PinnedModel) throws {
        let name = files.partialName(file)
        try change(model) { run in
            run.files[name] = nil
            if !arrivesInParts(file), isStaged(file, of: model) { run.staged?.insert(name) }
        }
    }
}
