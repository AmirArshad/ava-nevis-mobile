import AVCore
import Foundation
import Network
import Synchronization

/// Parts through the system, which goes on when the app is suspended or was ended by the system.
///
/// It follows redirects without asking. So an address is checked before a part is handed over (the
/// store's preflight, over the app's own strict session) and again here, before what arrived gets
/// its place. Nothing that arrived counts before the whole file was hashed.
///
/// A session for each choice about cellular data. Apple says that a request may be stricter than its
/// session, but nothing shows on a Mac that the system keeps to that after a redirect or a restart.
/// So a part that must not use cellular data is in a session that cannot.
///
/// Making it opens no connection: the sessions only learn from the system what became of their tasks.
final class BackgroundTransfer: NSObject, PartTransfer, URLSessionDownloadDelegate, @unchecked Sendable {
    /// What a task carries through a restart of the app.
    private struct Note: Codable {
        var id: PartID
        var length: Int64
        var total: Int64
    }

    private struct TaskKey: Hashable {
        var session: String
        var task: Int
    }

    /// The system's word that it has told everything about a session. It does not say about which
    /// batch, and it can come long before anybody waits for it: a launch can be slow.
    private struct Telling {
        var isTold = false
        /// A wait ended without it. So the next one may still be about that batch.
        var isOverdue = false
        /// How long nothing more has come after a word that may be about an earlier batch. It counts for
        /// the next one too if no other one follows while somebody waits for it.
        var late: AwakeTime?
    }

    private struct State {
        var followers: [ModelID: @Sendable (PartEvent) -> Void] = [:]
        /// The task that was started last for a part, in this run of the app. News of an older one is old.
        var newest: [PartID: TaskKey] = [:]
        /// What went wrong with a task that has not ended yet.
        var problems: [TaskKey: TransferFailure] = [:]
        var placed: Set<TaskKey> = []
        /// Failures that nobody followed.
        var past: [PartID: TransferFailure] = [:]
        var lastTold: [PartID: ContinuousClock.Instant] = [:]
        var tellings: [String: Telling] = [:]
        /// How often a task has ended, the system has said that it told everything, or a wait was cancelled.
        var news = 0
        /// Who waits for the next of these.
        var pauses: [UUID: CheckedContinuation<Void, Never>] = [:]
        var network: NetworkFacts?
        var monitor: NWPathMonitor?
    }

    static func identifiers(_ base: String) -> (wifiOnly: String, cellular: String) { (base, base + ".cellular") }

    let limit = PinnedModelStore.mostParts
    let outlivesApp = true

    private let policy: DownloadPolicy
    private let place: @Sendable (PartID) -> URL?
    private let patience: Duration
    private let state = Mutex(State())
    private let queue = OperationQueue()
    // Set once at the end of `init`: a session needs its delegate.
    nonisolated(unsafe) private var wifiOnly: URLSession!
    nonisolated(unsafe) private var cellular: URLSession!

    /// - Parameters:
    ///   - place: Where a part belongs, or `nil` when there is no run it could belong to.
    ///   - patience: How long to wait for news that the system owes.
    init(
        identifier: String, policy: DownloadPolicy, patience: Duration = .seconds(5),
        place: @escaping @Sendable (PartID) -> URL?
    ) {
        self.policy = policy
        self.place = place
        self.patience = patience
        super.init()
        queue.maxConcurrentOperationCount = 1
        let names = Self.identifiers(identifier)
        wifiOnly = URLSession(
            configuration: DownloadRules.backgroundConfiguration(names.wifiOnly, allowsCellular: false), delegate: self, delegateQueue: queue
        )
        cellular = URLSession(
            configuration: DownloadRules.backgroundConfiguration(names.cellular, allowsCellular: true), delegate: self, delegateQueue: queue
        )
    }

    /// Only for tests: the app keeps its sessions.
    func shutDown() {
        for session in [wifiOnly!, cellular!] { session.invalidateAndCancel() }
    }

    // MARK: PartTransfer

    func tasks() async -> [PartID: Int64] {
        var found: [PartID: Int64] = [:]
        for task in await allTasks() where task.state == .running || task.state == .suspended {
            if let note = Self.note(task) { found[note.id] = min(task.countOfBytesReceived, note.length) }
        }
        return found
    }

    private func allTasks() async -> [URLSessionTask] { await wifiOnly.allTasks + cellular.allTasks }

    func follow(_ model: ModelID, _ report: @escaping @Sendable (PartEvent) -> Void) {
        state.withLock { state in
            state.followers[model] = report
            guard state.monitor == nil else { return }
            // Reads the state of the device's interfaces. It opens no connection.
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in self?.networkChanged(NetworkFacts(path)) }
            state.monitor = monitor
            monitor.start(queue: DispatchQueue(label: "AVModels.background-network-path"))
        }
    }

    func unfollow(_ model: ModelID) {
        state.withLock { state in
            state.followers[model] = nil
            guard state.followers.isEmpty else { return }
            state.monitor?.cancel()
            (state.monitor, state.network) = (nil, nil)
        }
    }

    /// The system tells nobody that a background task waits. What the app can see of the network
    /// says why nothing arrives.
    private func networkChanged(_ facts: NetworkFacts) {
        state.withLock { $0.network = facts }
        Task {
            for task in await allTasks() where task.state == .running {
                guard let note = Self.note(task) else { continue }
                tellIfWaiting(note.id, allowsCellular: task.originalRequest?.allowsCellularAccess ?? false)
            }
        }
    }

    private func tellIfWaiting(_ id: PartID, allowsCellular: Bool) {
        guard let facts = state.withLock({ $0.network }), !DownloadRules.isUsable(facts, allowsCellular: allowsCellular) else { return }
        report(.waiting(id, DownloadRules.waitReason(network: facts, allowsCellular: allowsCellular)))
    }

    func start(_ part: PartRequest) {
        let failure: TransferFailure? = policy.allows(part.url) ? nil : .refusedAddress
        guard failure == nil, let note = try? JSONEncoder().encode(Note(id: part.id, length: part.length, total: part.total)) else {
            return report(.failed(part.id, failure ?? .other("the part could not be asked for")))
        }
        var request = URLRequest(url: part.url)
        request.setValue("bytes=\(part.id.offset)-\(part.id.offset + part.length - 1)", forHTTPHeaderField: "Range")
        request.allowsCellularAccess = part.allowsCellular
        request.allowsExpensiveNetworkAccess = part.allowsCellular
        request.allowsConstrainedNetworkAccess = part.allowsCellular
        let session: URLSession = part.allowsCellular ? cellular : wifiOnly
        let task = session.downloadTask(with: request)
        task.taskDescription = String(decoding: note, as: UTF8.self)
        task.countOfBytesClientExpectsToReceive = part.length
        state.withLock { state in
            state.newest[part.id] = Self.key(session, task)
            state.past[part.id] = nil
        }
        task.resume()
        tellIfWaiting(part.id, allowsCellular: part.allowsCellular)
    }

    func end(_ matches: @escaping @Sendable (PartID) -> Bool) async -> Bool {
        var waited = AwakeTime(gap: Self.gap)
        while true {
            let seen = state.withLock { $0.news }
            let left = await allTasks().filter { task in
                // One without a readable note belongs to nobody.
                task.state != .completed && (Self.note(task).map { matches($0.id) } ?? true)
            }
            for task in left where task.state != .canceling { task.cancel() }
            guard !left.isEmpty else { break }
            waited.look()
            guard waited.passed < max(patience, .seconds(1)) * 2 else { return false }
            await pause(after: seen)
        }
        // What was already on its way to the delegate has passed it then.
        await withCheckedContinuation { continuation in queue.addBarrierBlock { continuation.resume() } }
        state.withLock { state in state.past = state.past.filter { !matches($0.key) } }
        return true
    }

    func fates(of parts: Set<PartID>, owed: Set<PartID>) async -> [PartID: PartFate] {
        var waited = AwakeTime(gap: Self.gap)
        while true {
            let seen = state.withLock { $0.news }
            let running = await tasks()
            var fates: [PartID: PartFate] = [:]
            for id in parts {
                if running[id] != nil {
                    fates[id] = .underWay
                } else if let place = place(id), FileState.of(place).kind == .file {
                    fates[id] = .arrived
                } else if let failure = state.withLock({ $0.past[id] }) {
                    fates[id] = .failed(failure)
                }
            }
            waited.look()
            if owed.allSatisfy({ fates[$0] != nil }) || waited.passed >= patience { return fates }
            await pause(after: seen)
        }
    }

    func delivered(_ session: String) async -> Bool {
        await withTaskCancellationHandler {
            while true {
                let (isTold, seen, isLate): (Bool?, Int, Bool) = state.withLock { state in
                    state.tellings[session]?.late?.look()
                    let telling = state.tellings[session]
                    if telling?.isTold == true || telling?.late.map({ $0.passed > patience }) == true {
                        state.tellings[session] = nil
                        return (true, state.news, false)
                    }
                    guard Task.isCancelled else { return (nil, state.news, telling?.late != nil) }
                    state.tellings[session] = Telling(isOverdue: true)
                    return (false, state.news, false)
                }
                if let isTold { return isTold }
                // Before a word of the system there is no time to measure: only news can end this.
                await pause(after: seen, looksAgain: isLate)
            }
        } onCancel: { tellNews() }
    }

    /// The most that lies between two looks while waiting for the system, when no news come.
    private static let betweenLooks = DispatchTimeInterval.milliseconds(200)
    /// How much of that counts. A freeze of the app must not use up the wait: the news come only after it.
    /// Longer than `betweenLooks`, as a busy device can be late.
    private static let gap = Duration.milliseconds(500)

    /// Until there are more news than `seen`, or until it is time for another look. Also in a task that was
    /// cancelled, where `Task.sleep` would return at once.
    private func pause(after seen: Int, looksAgain: Bool = true) async {
        let id = UUID()
        await withCheckedContinuation { continuation in
            let isWaiting = state.withLock { state in
                guard state.news == seen else { return false }
                state.pauses[id] = continuation
                return true
            }
            guard isWaiting else { return continuation.resume() }
            guard looksAgain else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.betweenLooks) { [weak self] in
                self?.state.withLock { $0.pauses.removeValue(forKey: id) }?.resume()
            }
        }
    }

    private func tellNews() {
        let pauses = state.withLock { state in
            state.news += 1
            defer { state.pauses = [:] }
            return Array(state.pauses.values)
        }
        for pause in pauses { pause.resume() }
    }

    // MARK: What the system tells. On the serial queue, and done before each of these returns.

    func urlSession(
        _ session: URLSession, downloadTask task: URLSessionDownloadTask,
        didWriteData count: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard let note = Self.note(task) else { return task.cancel() }
        let key = Self.key(session, task)
        // While the app is awake a wrong answer ends here, before it fills the storage.
        if let problem = refusal(of: task, note) ?? (totalBytesWritten > note.length ? .unexpectedAnswer : nil) {
            state.withLock { $0.problems[key] = problem }
            return task.cancel()
        }
        let now = ContinuousClock.now
        let isDue = state.withLock { state in
            guard state.newest[note.id] ?? key == key else { return false }
            if let last = state.lastTold[note.id], now - last < .milliseconds(100) { return false }
            state.lastTold[note.id] = now
            return true
        }
        if isDue { report(.progress(note.id, totalBytesWritten)) }
    }

    /// The file at `location` is gone when this returns.
    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let note = Self.note(task) else { return }
        let key = Self.key(session, task)
        let problem = takeIn(location, of: task, note)
        state.withLock { state in
            if let problem { state.problems[key] = problem } else { state.placed.insert(key) }
        }
    }

    private func takeIn(_ location: URL, of task: URLSessionTask, _ note: Note) -> TransferFailure? {
        if let refusal = refusal(of: task, note) { return refusal }
        guard FileState.of(location).size == note.length else { return .unexpectedAnswer }
        // No run, no place: thrown away.
        guard let place = place(note.id) else { return .cancelled }
        #if os(iOS)
        // As in `ModelFiles.begin`: the system made the file, and a moved one keeps its own protection.
        // Appending must work while the device is locked.
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: location.path)
        } catch {
            return SetupFailure.meansFullStorage(error) ? .storageFull : .write(EIO)
        }
        #endif
        if rename(location.path, place.path) == 0 { return nil }
        guard errno == EXDEV else { return errno == ENOSPC || errno == EDQUOT ? .storageFull : .write(errno) }
        // Another volume, as in the tests: a copy under the name of a part that still arrives.
        let copy = ModelFiles.arriving(place)
        do {
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: location, to: copy)
        } catch {
            return SetupFailure.meansFullStorage(error) ? .storageFull : .write(EIO)
        }
        return rename(copy.path, place.path) == 0 ? nil : .write(errno)
    }

    private func refusal(of task: URLSessionTask, _ note: Note) -> TransferFailure? {
        guard let response = task.response else { return nil }
        guard let response = response as? HTTPURLResponse else { return .other("not an HTTP response") }
        return DownloadRules.refusal(of: response, for: note.id.offset..<note.id.offset + note.length, of: note.total, policy: policy)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer { tellNews() }
        if let name = session.configuration.identifier { hasNews(name) }
        guard let note = Self.note(task) else { return }
        let key = Self.key(session, task)
        let event: PartEvent? = state.withLock { state in
            let problem = state.problems.removeValue(forKey: key)
            let isPlaced = state.placed.remove(key) != nil
            state.lastTold[note.id] = nil
            guard state.newest[note.id] ?? key == key else { return nil }
            state.newest[note.id] = nil
            if isPlaced { return .arrived(note.id) }
            let failure = problem ?? error.map(Self.failure) ?? .connection("the connection was lost")
            if state.followers[note.id.model] == nil { state.past[note.id] = failure }
            return .failed(note.id, failure)
        }
        if let event { report(event) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let name = session.configuration.identifier { toldAll(name) }
    }

    /// A task has ended. A word from before may not be about that.
    func hasNews(_ session: String) {
        state.withLock { state in
            guard var telling = state.tellings[session], telling.isTold || telling.late != nil else { return }
            (telling.isTold, telling.late) = (false, AwakeTime(gap: Self.gap))
            state.tellings[session] = telling
        }
    }

    func toldAll(_ session: String) {
        defer { tellNews() }
        state.withLock { state in
            var telling = state.tellings[session] ?? Telling()
            if telling.isOverdue { telling.late = AwakeTime(gap: Self.gap) } else { (telling.isTold, telling.late) = (true, nil) }
            telling.isOverdue = false
            state.tellings[session] = telling
        }
    }

    static func failure(_ error: any Error) -> TransferFailure {
        let reason = (error as NSError).userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int
        if reason == NSURLErrorCancelledReasonUserForceQuitApplication { return .userQuit }
        // The system's own reasons to stop a task say nothing about what the person wants.
        if reason != nil { return .connection("the connection was lost") }
        if let code = (error as? URLError)?.code, [.cannotCreateFile, .cannotWriteToFile, .cannotMoveFile, .cannotOpenFile].contains(code) {
            return .write(EIO)
        }
        return DownloadRules.failure(error)
    }

    private func report(_ event: PartEvent) { state.withLock { $0.followers[event.part.model] }?(event) }

    private static func note(_ task: URLSessionTask) -> Note? {
        task.taskDescription.flatMap { try? JSONDecoder().decode(Note.self, from: Data($0.utf8)) }
    }

    private static func key(_ session: URLSession, _ task: URLSessionTask) -> TaskKey {
        TaskKey(session: session.configuration.identifier ?? "", task: task.taskIdentifier)
    }
}
