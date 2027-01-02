import AVCore
import Foundation

/// What a setup screen needs beyond the state.
public struct ModelSetupDetails: Hashable, Sendable {
    /// Bytes of an unfinished download that are already on the device. Above
    /// zero with state `notInstalled` or `updateRequired` means "partly
    /// downloaded"; going on is the user's tap on the same button, which calls
    /// `install`.
    public var stagedBytes: Int64
    public var totalBytes: Int64
    /// Free space `install` asks for right now.
    public var neededBytes: Int64
    /// The part of it that is kept for other downloads under way. For two models set up
    /// together it counts once.
    public var reservedBytes: Int64
    /// The revision that is on the device, also when it is an older set that is
    /// not used. `nil`: none.
    public var installedRevision: String?
    /// Only an older set is installed. It is not used: see `updateRequired`.
    public var updateAvailable: Bool
}

/// Downloads, verifies, installs and removes the catalogue's models.
///
/// It is the only place in the app that opens a network connection, and only
/// inside `install`. Making the store, listing models, reading states and
/// tidying up after a crash never do.
public actor PinnedModelStore: ModelSetupService {
    let catalogue: ModelCatalogue
    let files: ModelFiles
    let environment: Environment
    let transfer: any PartTransfer
    let board = ModelStateBoard()
    private(set) var allowsCellular: Bool
    /// How often `allowsCellular` has changed. A download that began with an older count connects anew.
    private(set) var cellularChanges = 0
    /// The attempts at a file that are under way.
    private(set) var attempts: [ModelID: Task<TransferFailure?, Never>] = [:]
    /// The downloads that fetch parts, with a way to tell them something.
    var followers: [ModelID: (Signal) -> Void] = [:]
    /// Who waits until a download has dealt with all news.
    var idleWaiters: [ModelID: [CheckedContinuation<Void, Never>]] = [:]
    /// The downloads at a small fetch that is given up when the app is left: a small file, or the
    /// few bytes asked of a source that is only there in case.
    var smallFetches: Set<ModelID> = []
    /// See `setAppLeft`.
    var isLeft = false
    var lastAppChange = 0
    /// Who waits until the system has told everything.
    var deliveryWaits: Set<Task<Bool, Never>> = []
    private(set) var operations: [ModelID: Operation] = [:]
    /// Models whose last check or removal failed. Counts while that failure is
    /// the state shown.
    private var doubted: Set<ModelID> = []
    /// The last install of these failed.
    private var failedInstalls: Set<ModelID> = []
    /// What was hashed in this run of the app, by the receipt it was hashed against.
    private var verified: [ModelID: InstallReceipt] = [:]
    /// The staged files that the running install has hashed and found right, by path.
    private var hashed: [ModelID: [String: FileStamp]] = [:]
    private var useChecks: [ModelID: Task<UseCheck, Never>] = [:]
    /// Who uses a model's files now, and whether they are still loading it.
    private var reservations: [ModelID: [ModelReservation: Bool]] = [:]
    private var housekeeping: Task<Void, Never>?

    struct Operation {
        /// An install works beside what is installed. A check or a removal is
        /// about the installed files themselves. `takeIn` is what happens to a download
        /// without the app on screen, and works beside what is installed too.
        enum Kind { case install, takeIn, check, remove }
        var kind: Kind
        var task: Task<Result<Void, ModelSetupError>, Never>
        var isBesideInstalled: Bool { kind == .install || kind == .takeIn }
    }

    private enum UseCheck { case good, failed, goneMeanwhile }

    /// The parts tests replace. The app always uses `.live`.
    struct Environment: Sendable {
        var policy = DownloadPolicy.production
        /// Where a source is. Tests lead it to their own servers.
        var origin: @Sendable (ModelSource) -> URL? = { URL(string: "https://\($0.host)") }
        var configuration: @Sendable (_ allowsCellular: Bool) -> URLSessionConfiguration = DownloadRules.configuration
        var freeBytes: @Sendable (URL) -> Int64? = PinnedModelStore.freeBytes
        /// Pauses before the second, third… attempt at a file after a lost
        /// connection. Their number bounds the attempts.
        var retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
        /// Files up to this size are fetched whole, the others in parts.
        var smallFileLimit: Int64 = 16_000_000
        var partSize: Int64 = 256_000_000
        /// What fetches the parts. `nil`: this app, while it is open.
        var transfer: (any PartTransfer)?
        /// How long one attempt may wait for a connection before a new one is made.
        var waitLimit: Duration = .seconds(10)
        var now: @Sendable () -> Date = { Date() }
        /// Called between steps. Tests throw here to stop as a crash would.
        var checkpoint: @Sendable (Step) throws -> Void = { _ in }
        /// Called before installed files are hashed, for their first use or a check. Tests make it take long.
        var beforeUseCheck: @Sendable () async -> Void = {}

        static let live = Environment()
    }

    enum Step: Hashable, Sendable {
        /// `run.json` says that the download is wanted. Nothing has connected.
        case runWritten
        /// Before a change of `run.json` is written, with the state it will say.
        case writingRun(DownloadRun.State)
        /// A download goes on without a tap, and its operation has begun.
        case continuing
        /// The parts to ask for next are in `run.json`, and not all of them have a task.
        case partsWritten
        case partStarted(Int64)
        /// `run.json` says which parts have a task that outlives the app.
        case handedOver
        /// These name the part by its place in the file.
        case partArrived(Int64)
        case partAppended(Int64)
        case partCommitted(Int64)
        /// `run.json` says that it is over, and the tasks may still run.
        case runEnding
        case staged(String)
        case allVerified
        case moved
        /// Before a file that was moved into place is hashed there.
        case hashingMoved(String)
        case receiptWritten
        case removedStaging
    }

    /// Room kept free beyond the model itself, so a download never fills the
    /// device while a recording may need space.
    static let storageMargin: Int64 = 200_000_000

    /// - Parameter allowsCellular: Off, a download waits for Wi-Fi that is
    ///   neither a personal hotspot nor in Low Data Mode.
    /// - Parameter backgroundSession: The name of the system's sessions that fetch large files, also
    ///   while the app is suspended: `sessions(_:)` has the names it uses. Only one store may have
    ///   it. `nil`: downloads stop when the app does. Making the store opens no connection either way.
    public init(directories: AppDirectories, catalogue: ModelCatalogue, allowsCellular: Bool = false, backgroundSession: String? = nil) {
        var environment = Environment.live
        if let backgroundSession {
            let files = ModelFiles(directories: directories)
            environment.transfer = BackgroundTransfer(identifier: backgroundSession, policy: environment.policy) { id in
                files.placeOfDelivery(id, in: catalogue)
            }
        }
        self.init(directories: directories, catalogue: catalogue, allowsCellular: allowsCellular, environment: environment)
    }

    /// The names under which the system reports about `backgroundSession`.
    public static func sessions(_ backgroundSession: String) -> [String] {
        let names = BackgroundTransfer.identifiers(backgroundSession)
        return [names.wifiOnly, names.cellular]
    }

    init(directories: AppDirectories, catalogue: ModelCatalogue, allowsCellular: Bool = false, environment: Environment) {
        self.catalogue = catalogue
        self.allowsCellular = allowsCellular
        self.environment = environment
        files = ModelFiles(directories: directories)
        transfer = environment.transfer ?? OpenAppTransfer { allowsCellular, onWaiting in
            FileDownloader(
                configuration: environment.configuration(allowsCellular),
                policy: environment.policy,
                allowsCellular: allowsCellular,
                waitLimit: environment.waitLimit,
                onWaiting: onWaiting
            )
        }
    }

    /// Also for every download that runs or waits: it connects anew and goes on from what
    /// has arrived. Starts none, and a `cancel` still ends them.
    public func setAllowsCellular(_ allowed: Bool) {
        guard allowed != allowsCellular else { return }
        allowsCellular = allowed
        cellularChanges += 1
        // Written first. Where that fails, the download tries again before it fetches anything more.
        // Also for a download nobody is at: the tasks of the system run without anyone.
        for model in catalogue.models {
            guard case .run(let old) = files.run(of: model), old.state == .wanted, old.consent.allowsCellular != allowed else { continue }
            // Cellular data stops also when that could not be written, for example on a full disk.
            // Nothing is asked for under a choice that is not the present one.
            guard (try? renew(model)) != nil || !allowed else { continue }
            Task {
                await settleKnown(model)
                await transfer.end { $0.model == model.id && $0.generation == old.generation }
            }
        }
        for tell in followers.values { tell(.newChoice) }
        for attempt in attempts.values { attempt.cancel() }
    }

    // MARK: Reading

    public func models() -> [ModelDescriptor] { catalogue.models.map(\.descriptor) }

    /// What the user must see before `install`. `nil` for an unknown model.
    public func consentFacts(for model: ModelID, deviceName: String) -> ModelConsentFacts? {
        catalogue[model]?.consentFacts(deviceName: deviceName)
    }

    public func details(of model: ModelID) async -> ModelSetupDetails? {
        guard let pinned = catalogue[model] else { return nil }
        await performHousekeeping()
        let current = files.currentSet(pinned)
        let older = current == nil ? files.olderSet(pinned) : nil
        let staged = files.stagedBytes(pinned, receiving: await transfer.tasks().filter { $0.key.model == model })
        let reserved = promisedToOthers(than: model)
        return ModelSetupDetails(
            stagedBytes: staged,
            totalBytes: pinned.totalSizeBytes,
            neededBytes: Self.sum(neededBytes(for: pinned, staged: staged), reserved),
            reservedBytes: reserved,
            installedRevision: (current ?? older)?.receipt.revision,
            updateAvailable: older != nil
        )
    }

    public func state(of model: ModelID) async -> ModelSetupState {
        await performHousekeeping()
        return board.live(model) ?? stateOnDisk(model)
    }

    public func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> {
        await performHousekeeping()
        return board.stream(model, onDisk: stateOnDisk(model))
    }

    /// Only ever the catalogue's set. `nil` while an older one is installed, also
    /// while its update downloads.
    public func installedLocation(of model: ModelID) async -> URL? {
        guard let pinned = catalogue[model] else { return nil }
        await performHousekeeping()
        return availableSet(pinned)?.folder
    }

    /// Files can change on disk after an install, so the first use in each run of
    /// the app hashes them again. An install or a check in this run counts. A
    /// damaged set stops being installed and the state says so; files that cannot
    /// be read are left alone and not used. Until the check ends, a removal and
    /// `verifyInstalled` answer `busy`.
    ///
    /// A caller that is cancelled gets `nil` at once, and the check goes on.
    ///
    /// A change made after the check, while the app runs, is not noticed.
    public func verifiedLocation(of model: ModelID) async -> URL? {
        guard let pinned = catalogue[model] else { return nil }
        await performHousekeeping()
        while let installed = availableSet(pinned) {
            if verified[model] == installed.receipt { return installed.folder }
            // One check serves everyone who asks. It is not bound to a caller:
            // a stopped transcription would only make the next one start again.
            let check = useChecks[model] ?? Task { await self.checkBeforeUse(installed, of: pinned) }
            useChecks[model] = check
            guard let result = await Self.result(of: check), result != .failed else { return nil }
        }
        return nil
    }

    /// What the task ends with, or `nil` as soon as the caller is cancelled. The task itself goes on.
    static func result<Value: Sendable>(of task: Task<Value, Never>) async -> Value? {
        let (results, continuation) = AsyncStream<Value>.makeStream()
        Task {
            continuation.yield(await task.value)
            continuation.finish()
        }
        for await result in results { return result }
        return nil
    }

    private func availableSet(_ model: PinnedModel) -> InstalledSet? {
        if let operation = operations[model.id], !operation.isBesideInstalled { return nil }
        if doubted.contains(model.id), case .failed = board.live(model.id) { return nil }
        return files.currentSet(model)
    }

    private func checkBeforeUse(_ installed: InstalledSet, of model: PinnedModel) async -> UseCheck {
        defer { useChecks[model.id] = nil }
        var failure: SetupFailure?
        await environment.beforeUseCheck()
        do {
            try await hash(installed)
        } catch {
            failure = SetupFailure(error)
        }
        // A file may have disappeared. The set is then no longer installed.
        guard files.currentSet(model)?.receipt == installed.receipt else { return .goneMeanwhile }
        guard let failure else {
            verified[model.id] = installed.receipt
            return .good
        }
        if case .verificationFailed(let file) = failure.error { try? takeOut(model, damaged: file) }
        fail(model.id, failure, isDoubted: true)
        return .failed
    }

    private func stateOnDisk(_ model: ModelID) -> ModelSetupState {
        guard let pinned = catalogue[model] else { return .notInstalled }
        if files.currentSet(pinned) != nil { return .ready }
        return files.olderSet(pinned) == nil ? .notInstalled : .updateRequired
    }

    // MARK: Use

    /// Shows `preparing` while the model loads. The store does not load models and
    /// cannot know when that ends, so whoever loads tells it. A check or a removal
    /// that is under way is waited for; none can begin while a reservation is held.
    /// An older set is never handed out, and a failed check stays in sight.
    /// Whoever is cancelled meanwhile waits no longer, for they may hold what a recording needs.
    /// Nothing of this is stored: after a restart the state is `ready` again.
    public func reserve(_ model: ModelID) async -> ModelReservation? {
        guard let pinned = catalogue[model], await Self.result(of: startHousekeeping()) != nil else { return nil }
        // Not an install beside an older set: that can take hours, and nothing is loaded meanwhile.
        while let operation = operations[model], !operation.isBesideInstalled || files.currentSet(pinned) != nil {
            guard await Self.result(of: operation.task) != nil else { return nil }
        }
        guard operations[model] == nil, let installed = availableSet(pinned) else { return nil }
        let reservation = ModelReservation(model: model, folder: installed.folder)
        reservations[model, default: [:]][reservation] = true
        board.set(.preparing, for: model)
        // Whoever stopped waiting needs neither the hashing nor the load.
        guard !Task.isCancelled, await verifiedLocation(of: model) == installed.folder, !Task.isCancelled else {
            await release(reservation)
            return nil
        }
        return reservation
    }

    public func finishedLoading(_ reservation: ModelReservation) async {
        guard reservations[reservation.model]?[reservation] != nil else { return }
        reservations[reservation.model]?[reservation] = false
        endPreparing(reservation.model)
    }

    public func release(_ reservation: ModelReservation) async {
        guard reservations[reservation.model]?.removeValue(forKey: reservation) != nil else { return }
        endPreparing(reservation.model)
    }

    /// When nobody is loading the model any more. A check that failed stays the state.
    private func endPreparing(_ model: ModelID) {
        guard board.live(model) == .preparing, reservations[model]?.values.contains(true) != true else { return }
        board.clear(model, onDisk: stateOnDisk(model))
    }

    // MARK: Install

    /// Returns when the model is installed. At once, without a connection, if the
    /// catalogue's set is there already.
    public func install(_ model: ModelID) async throws(ModelSetupError) {
        guard let pinned = catalogue[model] else { throw .unknownModel(model) }
        await performHousekeeping()
        await afterTakingIn(model)
        if operations[model] == nil, files.currentSet(pinned) != nil {
            if board.live(model) != .preparing { board.clear(model, onDisk: .ready) }
            return
        }
        try await run(.install, model) { try await self.performInstall(pinned) }
    }

    /// Returns once the transfer has stopped. Files already verified are kept.
    /// From the moment the whole set is verified and being moved into place it is
    /// too late to cancel: the install then finishes, without the network.
    public func cancel(_ model: ModelID) async {
        if let operation = operations[model], operation.kind == .takeIn {
            operation.task.cancel()
            _ = await operation.task.value
        }
        guard let operation = operations[model] else {
            // Still wanted since an earlier run of the app, and nobody is at it.
            guard let pinned = catalogue[model], case .run = files.run(of: pinned) else { return }
            try? await runAlone(pinned) { await self.endRun(pinned, as: .cancelled) }
            await makeSureItEnded(pinned)
            return
        }
        if operation.kind == .install, let pinned = catalogue[model] { mark(pinned, .cancelled) }
        operation.task.cancel()
        _ = await operation.task.value
        if let pinned = catalogue[model] { await makeSureItEnded(pinned) }
    }

    /// A cancel must not look settled while a record would go on at the next opening. Where it can be
    /// neither changed nor deleted, that is said.
    private func makeSureItEnded(_ model: PinnedModel) async {
        for attempt in 1...3 {
            guard operations[model.id] == nil, wouldGoOn(model) else { return }
            guard attempt < 3 else { break }
            try? await runAlone(model) { await self.endRun(model, as: .cancelled) }
        }
        fail(model.id, .storageProblem, isDoubted: false)
    }

    /// Works on staged files while no other operation on the model can begin. Beside an installed
    /// set, like an install, and without a state of its own.
    func runAlone(_ model: PinnedModel, _ body: @escaping @Sendable () async throws -> Void) async throws(ModelSetupError) {
        let task = Task { () -> Result<Void, ModelSetupError> in
            defer {
                self.operations[model.id] = nil
                self.tellIdle(model.id)
            }
            do { try await body() } catch { return .failure(SetupFailure(error).error) }
            return .success(())
        }
        operations[model.id] = Operation(kind: .install, task: task)
        try await task.value.get()
    }

    /// Runs one operation on a model at a time and turns its outcome into a state.
    private func run(
        _ kind: Operation.Kind,
        _ model: ModelID,
        _ body: @escaping @Sendable () async throws -> Void
    ) async throws(ModelSetupError) {
        let task = try begin(kind, model, body)
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        try result.get()
    }

    /// Begins it at once: from here on nothing else can, and a cancel finds it.
    func begin(
        _ kind: Operation.Kind, _ model: ModelID, _ body: @escaping @Sendable () async throws -> Void
    ) throws(ModelSetupError) -> Task<Result<Void, ModelSetupError>, Never> {
        // An engine that uses the files must not have them moved or deleted.
        guard operations[model] == nil, useChecks[model] == nil, reservations[model]?.isEmpty != false else { throw .busy }
        let task = Task { () -> Result<Void, ModelSetupError> in
            var failure: SetupFailure?
            do { try await body() } catch { failure = SetupFailure(error) }
            return self.finish(kind, model, failure)
        }
        operations[model] = Operation(kind: kind, task: task)
        if kind == .install { failedInstalls.remove(model) }
        return task
    }

    private func finish(
        _ kind: Operation.Kind, _ model: ModelID, _ failure: SetupFailure?
    ) -> Result<Void, ModelSetupError> {
        operations[model] = nil
        hashed[model] = nil
        tellIdle(model)
        // Nobody asked for it, and nobody is told of it but for a file that was wrong.
        if kind == .takeIn {
            guard case .verificationFailed = failure?.error else { return .success(()) }
        }
        guard let failure else {
            board.clear(model, onDisk: stateOnDisk(model))
            return .success(())
        }
        let onDisk = stateOnDisk(model)
        // Before the state is told, so that whoever hears it can ask.
        if kind == .install || kind == .takeIn, failure.error != .cancelled { failedInstalls.insert(model) }
        // A failed update leaves the older set, and that is the state; one that failed after
        // the new set was in place leaves that. Why it failed is in the error `install` throws.
        if failure.error == .cancelled || ((kind == .install || kind == .takeIn) && (onDisk == .updateRequired || onDisk == .ready)) {
            board.clear(model, onDisk: onDisk)
        } else {
            fail(model, failure, isDoubted: kind == .check || kind == .remove)
        }
        return .failure(failure.error)
    }

    public func lastInstallFailed(_ model: ModelID) async -> Bool { failedInstalls.contains(model) }

    private func fail(_ model: ModelID, _ failure: SetupFailure, isDoubted: Bool) {
        if isDoubted {
            doubted.insert(model)
            verified[model] = nil
        } else {
            doubted.remove(model)
        }
        board.set(.failed(code: failure.code, message: failure.message), for: model)
    }

    /// - Parameter continuing: The generation of a run that goes on without a new tap.
    func performInstall(_ model: PinnedModel, continuing: UUID? = nil) async throws {
        if continuing != nil { try environment.checkpoint(.continuing) }
        try files.prepareRoots()
        // A folder that lost files since launch goes back to staging first.
        if await settle(model) { return }
        do {
            try await fetchAndInstall(model, continuing: continuing)
        } catch {
            // A cancel that had to delete the record ends in whatever misses it first.
            let error = Task.isCancelled ? CancellationError() : error
            // Too late for that once the set is installed: then nothing is left of the run.
            await endRun(model, as: SetupFailure(error).error == .cancelled ? .cancelled : .failed, takingIn: true)
            throw error
        }
    }

    private func fetchAndInstall(_ model: PinnedModel, continuing: UUID?) async throws {
        try await beginRun(model, continuing: continuing)
        let total = model.totalSizeBytes
        try await recheckStaged(model)
        try noteMissing(model)
        let staged = files.stagedBytes(model)
        let needed = neededBytes(for: model, staged: staged)
        if let free = environment.freeBytes(files.staging), free < needed {
            throw SetupFailure.storage(needed: needed, free: free)
        }
        board.progress(staged, of: total, for: model.id)

        try await download(model)
        try environment.checkpoint(.allVerified)
        try Task.checkCancellation()

        board.set(.verifying, for: model.id)
        try files.promote(model)
        try environment.checkpoint(.moved)
        // Not bound to this task's cancellation: the set is in place, and only
        // the last check and the receipt are missing.
        try await Task { try await self.complete(model) }.value
    }

    /// Hashes what an earlier attempt left as finished, so damage is found
    /// before the download and not after it.
    private func recheckStaged(_ model: PinnedModel) async throws {
        let folder = files.stagedFiles(model)
        let present = model.files.filter { FileState.of(folder.appendingPathComponent($0.path)).kind != .nothing }
        guard !present.isEmpty else { return }
        board.set(.verifying, for: model.id)
        for file in present {
            let url = folder.appendingPathComponent(file.path)
            let stamp = FileStamp.of(url)
            switch try await files.check(file, at: url) {
            case .good: hashed[model.id, default: [:]][file.path] = stamp
            case .missing: break
            case .wrong: try files.discard(url)
            case .unreadable: throw SetupFailure.storageProblem
            }
        }
    }

    private func download(_ model: PinnedModel) async throws {
        let folder = files.stagedFiles(model)
        let missing = model.files.filter { FileState.of(folder.appendingPathComponent($0.path)).kind == .nothing }
        guard !missing.isEmpty else { return }
        try files.createFolder(files.partialFolder(model))

        var sources = model.sources
        // Before anything large is asked for, and also before the small files: a source that cannot
        // serve is then known at once.
        var checked: [ModelSource] = []
        var isAnyUnchecked = false
        var ahead: Set<PartID> = []
        var isAnyInParts = false
        do {
            var connection = connect(for: model.id)
            defer { connection.downloader.shutDown() }
            if let file = firstToAskFor(of: model) {
                checked = try await preflight(file, of: model, with: &connection).sources
                if transfer.outlivesApp { ahead = try await handOverAhead(model, from: checked) }
                // Only there in case, so nothing large waits for its answer, which can take long.
                (checked, isAnyUnchecked) = try await preflight(file, of: model, after: checked, with: &connection)
            }
            guard case .run(let run) = files.run(of: model) else { throw SetupFailure.storageProblem }
            let small = missing.filter { !arrivesInParts($0) && run.files[files.partialName($0)] == nil }
            isAnyInParts = small.count < missing.count
            defer { smallFetches.remove(model.id) }
            for file in small {
                try Task.checkCancellation()
                do {
                    smallFetches.insert(model.id)
                    guard !isHandingOver else { throw AppWasLeft() }
                    try await fetch(file, of: model, from: &sources, with: &connection)
                } catch is AppWasLeft {
                    try handOverSmallFiles(model)
                    isAnyInParts = true
                    break
                }
                try await finish(file, of: model)
            }
        }
        if isAnyInParts { try await fetchParts(of: model, from: checked, isAnyUnchecked: isAnyUnchecked, ahead: ahead) }
    }

    /// Checks a file that has arrived as a whole and moves it to the staged set.
    func finish(_ file: PinnedFile, of model: PinnedModel) async throws {
        let partial = files.partial(file, of: model)
        var stamp = FileStamp.of(partial)
        switch try await files.check(file.download, at: partial) {
        case .good:
            if file.packed != nil {
                guard try await files.unpackChecked(file, of: model) else {
                    try files.discard(partial)
                    try forgetParts(of: file, model)
                    throw SetupFailure.verification(file.path)
                }
                stamp = FileStamp.of(files.unpacked(file, of: model))
            }
            // The move changes the stamp, so the new one counts only if the old one still held.
            let isSame = stamp != nil && FileStamp.of(file.packed == nil ? partial : files.unpacked(file, of: model)) == stamp
            try files.keep(file, of: model)
            hashed[model.id, default: [:]][file.path] = isSame ? FileStamp.of(files.stagedFiles(model).appendingPathComponent(file.path)) : nil
            try forgetParts(of: file, model)
        case .wrong, .missing:
            try files.discard(partial)
            try forgetParts(of: file, model)
            throw SetupFailure.verification(file.path)
        case .unreadable:
            throw SetupFailure.storageProblem
        }
        try environment.checkpoint(.staged(file.path))
    }

    /// A small fetch is given up: the system fetches the files now.
    struct AppWasLeft: Error {}

    struct Connection {
        let downloader: FileDownloader
        /// Of `cellularChanges`, when it was made.
        let changes: Int
    }

    func connect(for model: ModelID) -> Connection {
        let board = board
        return Connection(
            downloader: FileDownloader(
                configuration: environment.configuration(allowsCellular),
                policy: environment.policy,
                allowsCellular: allowsCellular,
                waitLimit: environment.waitLimit,
                onWaiting: { board.set(.waiting($0), for: model) }
            ),
            changes: cellularChanges
        )
    }

    /// One source cannot serve a file, and another may be asked. Nothing else
    /// leads there: a file with the wrong size or hash, an address that is not
    /// approved and a cancel end the install, whichever source it was.
    struct SourceUnavailable: Error {
        var failure: SetupFailure
        /// The source failed as a whole and not for this file. Finding that out
        /// takes a while, so it is not asked again during this install.
        var isForAllFiles: Bool
    }

    /// Fetches one file from the first of `sources` that has it. What one source
    /// began, the next continues: the hash of the whole file decides.
    private func fetch(
        _ file: PinnedFile, of model: PinnedModel, from sources: inout [ModelSource], with connection: inout Connection
    ) async throws {
        for source in sources {
            do {
                return try await fetch(file, of: model, from: source, with: &connection)
            } catch let unavailable as SourceUnavailable {
                guard source != sources.last else { throw unavailable.failure }
                if unavailable.isForAllFiles { sources.removeAll { $0 == source } }
            }
        }
    }

    /// Fetches one file from one source, trying again after a lost connection.
    /// Each attempt goes on from what is on disk.
    private func fetch(
        _ file: PinnedFile, of model: PinnedModel, from source: ModelSource, with connection: inout Connection
    ) async throws {
        let partial = files.partial(file, of: model)
        let total = model.totalSizeBytes
        let size = file.download.sizeBytes
        let others = files.stagedBytes(model) - min(FileState.of(partial).size ?? 0, size)
        let board = board
        let files = files
        let url = try address(of: file, at: source)
        try await keepTrying(file, of: model, delays: environment.retryDelays, with: &connection) { downloader throws(TransferFailure) in
            try await downloader.fetch(url, into: partial, size: size, onFirstBytes: { start in
                do {
                    try files.note(source, for: file, of: model, from: start)
                    return nil
                } catch {
                    return SetupFailure.meansFullStorage(error) ? .storageFull : .write(EIO)
                }
            }, onProgress: { received in
                board.progress(others + received, of: total, for: model.id)
            })
        }
    }

    /// Attempts at one address, each on a connection with the present choice about cellular data.
    /// - Parameter delays: Pauses before the second, third… attempt.
    func keepTrying(
        _ file: PinnedFile, of model: PinnedModel, delays: [Duration], with connection: inout Connection,
        _ body: @escaping @Sendable (FileDownloader) async throws(TransferFailure) -> Void
    ) async throws {
        var delays = delays[...]
        while true {
            try Task.checkCancellation()
            if isHandingOver, smallFetches.contains(model.id) { throw AppWasLeft() }
            if connection.changes != cellularChanges {
                connection.downloader.shutDown()
                connection = connect(for: model.id)
            }
            // A task of its own, so that the other setting can end it and not the download.
            let attempt = Task { [downloader = connection.downloader] () -> TransferFailure? in
                do throws(TransferFailure) {
                    try await body(downloader)
                    return nil
                } catch {
                    return error
                }
            }
            attempts[model.id] = attempt
            let failure = await withTaskCancellationHandler { await attempt.value } onCancel: { attempt.cancel() }
            attempts[model.id] = nil
            guard let failure else { return }
            if failure == .cancelled {
                try Task.checkCancellation()
                // Ended for another choice about cellular data or because the app was left, which may be
                // over again. Not a failed attempt: what holds now decides how it goes on.
                guard attempt.isCancelled else { throw CancellationError() }
                continue
            }
            guard try step(after: failure, file, of: model, mayTryAgain: !delays.isEmpty) == .tryAgain else { continue }
            try await Task.sleep(for: delays.removeFirst())
        }
    }

    enum NextStep { case tryAgain, waitOn }

    /// What follows a failed attempt. Throws when it was the last one: `SourceUnavailable` if
    /// another source may be asked, and otherwise why the download ends.
    func step(after failure: TransferFailure, _ file: PinnedFile, of model: PinnedModel, mayTryAgain: Bool) throws -> NextStep {
        switch failure {
        case .cancelled, .userQuit:
            throw CancellationError()
        case .wrongSize:
            throw SetupFailure.verification(file.path)
        case .refusedAddress:
            throw SetupFailure.refusedSource
        case .tooManyRedirects:
            throw SetupFailure.download("the source sent the download from address to address without end")
        case .storageFull:
            throw storageLow(for: model)
        case .write:
            throw SetupFailure.storageProblem
        case .other(let reason):
            throw SetupFailure.download(reason)
        case .server(let status):
            guard DownloadRules.isTransient(httpStatus: status), mayTryAgain else {
                let failure = SetupFailure.download("the server returned an error (\(status))")
                guard DownloadRules.meansUnavailable(httpStatus: status) else { throw failure }
                throw SourceUnavailable(failure: failure, isForAllFiles: status >= 500)
            }
        case .unexpectedAnswer:
            // For example a cache on the way that has an older file. Another source goes on with
            // what is there, and the hash of the whole decides.
            guard mayTryAgain else {
                throw SourceUnavailable(failure: .download("the source answered with something other than the file"), isForAllFiles: false)
            }
        case .wholeFile:
            throw SourceUnavailable(failure: .download("the source answered with something other than the file"), isForAllFiles: true)
        case .startOver:
            guard mayTryAgain else { throw SetupFailure.download("the download could not be continued") }
        case .stillWaiting(networkIsUsable: false):
            // No network this download may use. That is not a failed attempt:
            // wait on, for as long as the user lets it.
            return .waitOn
        case .stillWaiting:
            guard mayTryAgain else { throw Self.unreachable }
        case .unreachable:
            guard mayTryAgain else { throw Self.unreachable }
            board.set(.waiting(.waitingForConnection), for: model.id)
        case .connection(let reason):
            guard mayTryAgain else { throw SetupFailure.download(reason) }
            board.set(.waiting(.waitingForConnection), for: model.id)
        }
        return .tryAgain
    }

    func storageLow(for model: PinnedModel) -> SetupFailure {
        SetupFailure.storage(needed: neededBytes(for: model, staged: files.stagedBytes(model)), free: environment.freeBytes(files.staging) ?? 0)
    }

    private static let unreachable = SourceUnavailable(
        failure: .download("the source could not be reached"), isForAllFiles: true
    )

    func address(of file: PinnedFile, at source: ModelSource) throws -> URL {
        guard let origin = environment.origin(source),
              let url = URL(string: source.urlPath(of: file), relativeTo: origin)?.absoluteURL
        else { throw SetupFailure.refusedSource }
        return url
    }

    /// The last steps of an install, also after a crash between the move and the
    /// receipt: hash every file that this install has not hashed yet or that is not
    /// the same any more, write the receipt, then drop the staging folder and older revisions. Whatever goes wrong, a variant that
    /// was moved aside for this one is put back.
    private func complete(_ model: PinnedModel) async throws {
        do {
            try await checkAndWriteReceipt(model)
        } catch {
            if files.currentSet(model) == nil, files.hasReplaced(model) { try? files.demote(model) }
            throw error
        }
    }

    private func checkAndWriteReceipt(_ model: PinnedModel) async throws {
        let folder = files.installFolder(model)
        for file in model.files {
            let url = folder.appendingPathComponent(file.path)
            // The move of their folder changes nothing in the files. One that cannot be opened has no stamp and is not let through.
            if let stamp = FileStamp.of(url), stamp == hashed[model.id]?[file.path] { continue }
            try environment.checkpoint(.hashingMoved(file.path))
            switch try await files.check(file, at: url) {
            case .good:
                break
            case .unreadable:
                throw SetupFailure.storageProblem
            case .wrong, .missing:
                try? files.discard(url)
                try files.demote(model)
                throw SetupFailure.verification(file.path)
            }
        }
        try files.writeReceipt(for: model, date: environment.now())
        verified[model.id] = files.currentSet(model)?.receipt
        try environment.checkpoint(.receiptWritten)
        await endRun(model, as: .finished)
        removeLeftovers(of: model)
    }

    /// The model is installed: staging and other revisions are not needed.
    private func removeLeftovers(of model: PinnedModel) {
        try? files.discard(files.stagingFolder(model.id))
        for folder in files.contents(files.modelFolder(model.id)) where folder.lastPathComponent != model.revision {
            try? files.discard(folder)
        }
        for item in files.contents(files.installFolder(model)) where item.lastPathComponent.hasPrefix(".\(SafePath.receiptName).tmp-") {
            try? files.discard(item)
        }
    }

    /// Brings the folder of the current revision into one of two shapes:
    /// installed, or not there. Returns whether it is the current set.
    private func settle(_ model: PinnedModel) async -> Bool {
        let folder = files.installFolder(model)
        // Killed between moving one variant out and the other one in.
        try? files.restoreReplaced(model)
        if files.currentSet(model) != nil {
            await endRun(model, as: .finished)
            removeLeftovers(of: model)
            return true
        }
        // An older set of the same revision that is whole stays until replaced.
        guard FileState.of(folder).kind != .nothing, files.installedSet(in: folder, of: model) == nil else { return false }
        let receipt = files.receipt(in: folder)
        switch receipt {
        case _ where files.cannotTell(model.files, in: folder), .unreadable:
            // Cannot be judged now, for example before the first unlock.
            return false
        case .missing where files.hasAllSizes(model.files, in: folder),
             .invalid where files.hasAllSizes(model.files, in: folder):
            // Killed after the move, or installed when the lock file had no SHA-256
            // for one file, so that its receipt no longer counts. The files may be
            // the pinned ones all the same: finish it if every hash is right.
            // `complete` takes the folder back out if one is wrong.
            return (try? await complete(model)) != nil
        case .valid(let receipt) where receipt.manifestDigest != model.manifestDigest:
            // An older set that lost files. They are not carried over: an update
            // downloads the whole new set.
            try? files.discard(folder)
            try? files.restoreReplaced(model)
            return files.currentSet(model) != nil
        case .missing, .invalid, .valid:
            try? files.demote(model)
            // What came back may be the set the catalogue asks for now.
            return files.currentSet(model) != nil
        }
    }

    // MARK: Check, remove

    public func isCheckingInstalled(_ model: ModelID) async -> Bool { operations[model]?.kind == .check }

    /// Hashes every installed file again. Returns `false` if the catalogue's set
    /// is not installed. An older set is left as it is and not hashed: it is not
    /// used, and the update replaces it whatever the answer. If a file is damaged
    /// the model stops being installed; the good files are kept, so installing
    /// again fetches only the damaged ones.
    public func verifyInstalled(_ model: ModelID) async throws(ModelSetupError) -> Bool {
        guard let pinned = catalogue[model] else { throw .unknownModel(model) }
        await performHousekeeping()
        await afterTakingIn(model)
        guard operations[model] == nil else { throw .busy }
        guard let installed = files.currentSet(pinned) else { return false }
        try await run(.check, model) { try await self.performVerify(installed, of: pinned) }
        return true
    }

    private func performVerify(_ installed: InstalledSet, of model: PinnedModel) async throws {
        board.set(.verifying, for: model.id)
        await environment.beforeUseCheck()
        do {
            try await hash(installed)
        } catch let failure as SetupFailure {
            if case .verificationFailed(let file) = failure.error { try takeOut(model, damaged: file) }
            throw failure
        }
        verified[model.id] = installed.receipt
    }

    private func hash(_ installed: InstalledSet) async throws {
        for file in installed.receipt.files {
            switch try await files.check(file, at: installed.folder.appendingPathComponent(file.path)) {
            case .good: break
            case .unreadable: throw SetupFailure.storageProblem
            case .wrong, .missing: throw SetupFailure.verification(file.path)
            }
        }
    }

    /// Ends the installation of a set with a damaged file. It goes back to
    /// staging, so that only the damaged file is fetched again.
    private func takeOut(_ model: PinnedModel, damaged file: String) throws {
        try? files.discard(files.installFolder(model).appendingPathComponent(file))
        try files.demote(model)
    }

    /// Deletes what an unfinished download left, and nothing that is installed. Refused as
    /// `busy` while the model is downloaded, checked or removed.
    public func discardPartial(_ model: ModelID) async throws(ModelSetupError) {
        guard let pinned = catalogue[model] else { throw .unknownModel(model) }
        await performHousekeeping()
        await afterTakingIn(model)
        guard operations[model] == nil else { throw .busy }
        try await runAlone(pinned) {
            await self.endRun(pinned, as: .cancelled)
            // An installed set that was moved aside for an update lies there too.
            try self.files.restoreReplaced(pinned)
            try self.files.discardDownloaded(pinned)
        }
        clearFailure(of: pinned)
    }

    /// Takes a failure off the list. What had arrived stays, and nothing connects.
    public func dismissFailure(of model: ModelID) async {
        guard let pinned = catalogue[model] else { return }
        await performHousekeeping()
        guard operations[model] == nil else { return }
        clearFailure(of: pinned)
    }

    private func clearFailure(of model: PinnedModel) {
        // A failed check of files that are still installed stays in sight.
        guard case .failed = board.live(model.id), !doubted.contains(model.id) || files.currentSet(model) == nil else { return }
        board.clear(model.id, onDisk: stateOnDisk(model.id))
    }

    /// Deletes the installed model, older sets included, and anything staged for
    /// it. Refused as `busy` while an engine uses the files.
    public func remove(_ model: ModelID) async throws(ModelSetupError) {
        guard let pinned = catalogue[model] else { throw .unknownModel(model) }
        await performHousekeeping()
        await afterTakingIn(model)
        try await run(.remove, model) { try await self.performRemove(pinned) }
    }

    private func performRemove(_ pinned: PinnedModel) async throws {
        let model = pinned.id
        board.set(.removing, for: model)
        await endRun(pinned, as: .cancelled)
        do {
            // Staging first: killed in between, the model is still whole.
            try files.discard(files.stagingFolder(model))
            try environment.checkpoint(.removedStaging)
            try files.discard(files.modelFolder(model))
        } catch let error as SetupFailure {
            throw error
        } catch {
            throw SetupFailure.removal
        }
    }

    // MARK: After a crash

    /// Finishes or takes back what an earlier run left half done. It runs once,
    /// before the first answer about any model; call it at launch to have it out
    /// of the way. It never downloads: an unfinished download stays where it is
    /// until the user asks for it again.
    public func performHousekeeping() async { await startHousekeeping().value }

    private func startHousekeeping() -> Task<Void, Never> {
        if let housekeeping { return housekeeping }
        let task = Task { await self.tidyUp() }
        housekeeping = task
        return task
    }

    private func tidyUp() async {
        // Nothing to tidy on a first launch, so nothing is created either.
        for root in [files.models, files.staging] where FileState.of(root).kind == .folder {
            try? files.applyAttributes(to: root)
        }
        files.emptyTrash()
        await endUnwantedTasks()
        for folder in files.contents(files.staging) where folder.lastPathComponent != ".trash" {
            guard let model = catalogue.models.first(where: { $0.id.rawValue == folder.lastPathComponent }) else {
                try? files.discard(folder)
                continue
            }
            for revision in files.contents(folder) where revision.lastPathComponent != model.revision {
                try? files.discardStaging(of: model, revision: revision.lastPathComponent)
            }
        }
        for model in catalogue.models {
            for file in model.files where file.packed != nil { try? files.discard(files.unpacked(file, of: model)) }
            if await settle(model) { continue }
            await settleRun(model)
            for folder in files.contents(files.modelFolder(model.id))
            where folder.lastPathComponent != model.revision && files.installedSet(in: folder, of: model) == nil {
                switch files.receipt(in: folder) {
                case .unreadable: continue
                case .valid(let receipt) where files.cannotTell(receipt.files, in: folder): continue
                case .valid, .invalid, .missing: break
                }
                try? files.discard(folder)
            }
        }
    }

    // MARK: Storage

    func neededBytes(for model: PinnedModel, staged: Int64) -> Int64 {
        // A part and its copy in the partial file are both there while it is appended.
        let part = model.files.filter { arrivesInParts($0) && FileState.of(files.stagedFiles(model).appendingPathComponent($0.path)).kind == .nothing }
            .map { min($0.download.sizeBytes, environment.partSize) }.max() ?? 0
        return Self.neededBytes(
            total: model.totalSizeBytes, staged: staged, isCopied: model.isCopiedAtLoad, unpacked: files.bytesToUnpack(model), part: part
        )
    }

    /// What is left to download, the same size again as the installed set where Core
    /// ML writes its own prepared copy at the first load, room to append a part, and a margin. An older
    /// set is still on the device then, so its room does not count as free.
    static func neededBytes(total: Int64, staged: Int64, isCopied: Bool = true, unpacked: Int64 = 0, part: Int64 = 0) -> Int64 {
        [isCopied ? total : 0, unpacked, part, storageMargin].reduce(max(0, total - staged)) { sum, bytes in
            let (result, overflow) = sum.addingReportingOverflow(bytes)
            return overflow ? .max : result
        }
    }

    /// What other downloads that were agreed to will still take. Only for the question before a new one:
    /// a download that is going on is measured by itself, or two could stop each other.
    private func promisedToOthers(than model: ModelID) -> Int64 {
        catalogue.models.filter { $0.id != model }.reduce(0) { sum, other in
            Self.sum(sum, Self.stillToCome(
                board.live(other.id), total: other.totalSizeBytes, staged: files.stagedBytes(other), isCopied: other.isCopiedAtLoad
            ))
        }
    }

    /// - Parameter staged: Read from disk, so it is asked for only where it counts: for one that waits.
    static func stillToCome(_ state: ModelSetupState?, total: Int64, staged: @autoclosure () -> Int64, isCopied: Bool) -> Int64 {
        let copy = isCopied ? total : 0
        return switch state {
        case .downloading(let received, _, _): sum(max(0, total - received), copy)
        case .waiting: sum(max(0, total - staged()), copy)
        case .verifying, .preparing: copy
        default: 0
        }
    }

    private static func sum(_ one: Int64, _ other: Int64) -> Int64 {
        let (result, overflow) = one.addingReportingOverflow(other)
        return overflow ? .max : result
    }

    /// `nil` when the system does not say. The download then goes ahead, and a
    /// full disk is reported when a write fails.
    static func freeBytes(at url: URL) -> Int64? {
        // A fresh URL value: resource values are cached per URL, and room may have been made since.
        let values = try? URL(fileURLWithPath: url.path, isDirectory: true).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Zero is also what volumes without this figure report.
        return values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
    }
}

/// An outcome in its three forms: the thrown error, the stable code and the
/// sentence for the user.
struct SetupFailure: Error, Hashable {
    var error: ModelSetupError
    var code: String
    var message: String

    static func verification(_ file: String) -> SetupFailure {
        SetupFailure(
            error: .verificationFailed(file: file),
            code: "MODEL_VERIFICATION_FAILED",
            message: "A downloaded file was damaged and deleted. Nothing was installed. Try again."
        )
    }

    static func storage(needed: Int64, free: Int64) -> SetupFailure {
        SetupFailure(
            error: .notEnoughStorage(neededBytes: needed, freeBytes: free),
            code: "MODEL_STORAGE_LOW",
            message: "Not enough storage: \(needed.formatted(.byteCount(style: .file))) needed, \(free.formatted(.byteCount(style: .file))) free."
        )
    }

    static func download(_ reason: String) -> SetupFailure {
        SetupFailure(
            error: .downloadFailed(reason),
            code: "MODEL_DOWNLOAD_FAILED",
            message: "Download stopped: \(reason). Progress is kept. Try again to continue."
        )
    }

    static let refusedSource = SetupFailure(
        error: .downloadFailed("the source sent the download to an address that is not approved"),
        code: "MODEL_SOURCE_REFUSED",
        message: "Download stopped. It was redirected to an unapproved address."
    )

    static let storageProblem = SetupFailure(
        error: .downloadFailed("a model file could not be read or written"),
        code: "MODEL_FILE_ERROR",
        message: "A model file could not be read or written. Try again."
    )

    static let removal = SetupFailure(
        error: .downloadFailed("the model could not be removed"),
        code: "MODEL_REMOVE_FAILED",
        message: "The model could not be removed. Try again."
    )
}

extension SetupFailure {
    init(_ error: any Error) {
        switch error {
        case let failure as SetupFailure: self = failure
        case is CancellationError:
            self.init(error: .cancelled, code: "MODEL_CANCELLED", message: "The download was cancelled.")
        case _ where Self.meansFullStorage(error):
            self = .storage(needed: PinnedModelStore.storageMargin, free: 0)
        default: self = .storageProblem
        }
    }

    /// Foundation and `DurableFile` each wrap the system's error in their own way.
    static func meansFullStorage(_ error: any Error) -> Bool {
        switch error {
        case DurableFile.Failure.open(_, let code), DurableFile.Failure.sync(_, let code),
             DurableFile.Failure.makeDirectory(_, let code):
            return code == ENOSPC || code == EDQUOT
        case CocoaError.fileWriteOutOfSpace:
            return true
        default:
            let error = error as NSError
            if error.domain == NSPOSIXErrorDomain { return error.code == Int(ENOSPC) || error.code == Int(EDQUOT) }
            return (error.userInfo[NSUnderlyingErrorKey] as? any Error).map(meansFullStorage) ?? false
        }
    }
}
