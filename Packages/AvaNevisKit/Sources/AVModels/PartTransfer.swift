import AVCore
import Foundation
import Synchronization

/// What it takes to fetch one part.
struct PartRequest: Hashable, Sendable {
    var id: PartID
    /// The source's own address. Each part follows its redirect anew, as such a link ends after an hour.
    var url: URL
    var length: Int64
    /// The pinned size of the whole file.
    var total: Int64
    var allowsCellular: Bool
    /// Where the whole part has to lie before `arrived` is reported.
    var place: URL
}

enum PartEvent: Hashable, Sendable {
    /// Bytes of the part so far. A few times a second at most.
    case progress(PartID, Int64)
    case waiting(PartID, ModelWaitReason)
    /// It passed `DownloadRules.refusal`, has its full length and lies at its place.
    case arrived(PartID)
    case failed(PartID, TransferFailure)

    var part: PartID {
        switch self {
        case .progress(let id, _), .waiting(let id, _), .arrived(let id), .failed(let id, _): id
        }
    }
}

/// What became of a part that was handed over before this run of the app.
enum PartFate: Hashable, Sendable {
    case underWay
    /// It lies in its place.
    case arrived
    case failed(TransferFailure)
}

/// Fetches parts. It decides nothing: `run.json` says what is wanted, and appending and checking
/// belong to the store. Whoever takes this place later must keep to the same rules: only allowed
/// addresses, only exact answers, and the cellular choice of each request.
protocol PartTransfer: Sendable {
    /// How many parts of one model it may be given at a time.
    var limit: Int { get }

    /// Whether its tasks go on when the app is suspended or was ended by the system.
    var outlivesApp: Bool { get }

    /// The tasks that exist and the bytes each has received, also those of an earlier run of the app.
    func tasks() async -> [PartID: Int64]

    /// Hears of every part of a model until `unfollow`. What nobody follows still lies in its place.
    func follow(_ model: ModelID, _ report: @escaping @Sendable (PartEvent) -> Void)
    func unfollow(_ model: ModelID)

    func start(_ part: PartRequest)

    /// Cancels the tasks that match and returns when none of them exists any more. Called with a
    /// cancelled Swift task too, and has to do the same then. `false`: some would not go away.
    @discardableResult
    func end(_ matches: @escaping @Sendable (PartID) -> Bool) async -> Bool

    /// What is known of `parts`. Waits a moment for news of those in `owed`, which had a task. A part
    /// that is not in the answer is one that nothing is known of.
    func fates(of parts: Set<PartID>, owed: Set<PartID>) async -> [PartID: PartFate]

    /// Returns when the system has told everything about a session it started the app for, however
    /// long that takes. `false`: it was cancelled before, and there may be more.
    @discardableResult
    func delivered(_ session: String) async -> Bool
}

extension PartTransfer {
    var outlivesApp: Bool { false }
    func fates(of parts: Set<PartID>, owed: Set<PartID>) async -> [PartID: PartFate] { [:] }
    func delivered(_ session: String) async -> Bool { true }
}

/// Parts through today's session: only while the app is open, and every redirect is checked before a
/// connection to it is made. Each part has a session of its own, so none outlives its part.
///
/// The app may be suspended at any moment, so a part that was cut off stays beside its place as
/// `.arriving`, and the next `start` of the same part goes on from it.
final class OpenAppTransfer: PartTransfer {
    private struct Running {
        var task: Task<Void, Never>
        var received: Int64 = 0
    }
    private struct State {
        var running: [PartID: Running] = [:]
        var followers: [ModelID: @Sendable (PartEvent) -> Void] = [:]
    }

    let limit = 1
    private let state = Mutex(State())
    private let downloader: @Sendable (_ allowsCellular: Bool, _ onWaiting: @escaping @Sendable (ModelWaitReason) -> Void) -> FileDownloader

    init(downloader: @escaping @Sendable (_ allowsCellular: Bool, _ onWaiting: @escaping @Sendable (ModelWaitReason) -> Void) -> FileDownloader) {
        self.downloader = downloader
    }

    func tasks() async -> [PartID: Int64] { state.withLock { $0.running.mapValues(\.received) } }

    func follow(_ model: ModelID, _ report: @escaping @Sendable (PartEvent) -> Void) {
        state.withLock { $0.followers[model] = report }
    }

    func unfollow(_ model: ModelID) { state.withLock { $0.followers[model] = nil } }

    func start(_ part: PartRequest) {
        state.withLock { state in
            guard state.running[part.id] == nil else { return }
            // It cannot take itself off the list before it is on it: that needs the same lock.
            state.running[part.id] = Running(task: Task { await self.fetch(part) })
        }
    }

    func end(_ matches: @escaping @Sendable (PartID) -> Bool) async -> Bool {
        let tasks = state.withLock { $0.running.filter { matches($0.key) }.map(\.value.task) }
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        return true
    }

    private func fetch(_ part: PartRequest) async {
        let downloader = downloader(part.allowsCellular) { self.report(.waiting(part.id, $0)) }
        let arriving = ModelFiles.arriving(part.place)
        let last = Mutex<ContinuousClock.Instant?>(nil)
        var event = PartEvent.arrived(part.id)
        do throws(TransferFailure) {
            try await downloader.fetchPart(
                part.url, offset: part.id.offset, length: part.length, total: part.total, into: arriving
            ) { received in
                self.state.withLock { $0.running[part.id]?.received = received }
                let now = ContinuousClock.now
                let isDue = last.withLock { last in
                    if let last, now - last < .milliseconds(100) { return false }
                    last = now
                    return true
                }
                if isDue { self.report(.progress(part.id, received)) }
            }
            if rename(arriving.path, part.place.path) != 0 { throw .write(errno) }
        } catch {
            event = .failed(part.id, error)
        }
        // Before it leaves the list: whoever sees no task may count on no connection.
        downloader.shutDown()
        state.withLock { _ = $0.running.removeValue(forKey: part.id) }
        report(event)
    }

    private func report(_ event: PartEvent) {
        state.withLock { $0.followers[event.part.model] }?(event)
    }
}
