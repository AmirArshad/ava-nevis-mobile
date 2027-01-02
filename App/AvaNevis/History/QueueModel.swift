import AVCore
import Foundation
import SwiftUI

/// A model's files on their way, or a download that did not come through.
struct QueueDownload: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case waiting(ModelWaitReason)
        /// `totalBytes` is `nil` when the size is not known.
        case downloading(receivedBytes: Int64, totalBytes: Int64?, fraction: Double)
        case verifying
        case failed(message: String)
    }

    var id: ModelID
    var name: String
    var state: State

    var isFailed: Bool { if case .failed = state { true } else { false } }
}

/// What Library's row says.
struct QueueRowLine: Equatable {
    /// Where the row can measure one job, it keeps the place of the bar while the job
    /// changes its stage. `fraction` is `nil` while there is nothing to measure.
    struct Bar: Equatable { var fraction: Double? }

    var text: String
    var hasFailure = false
    var bar: Bar?
}

/// The order of the work and the downloads, as the row and the page show them.
@MainActor
@Observable
final class QueueModel {
    private(set) var snapshot = WorkSnapshot() { didSet { refreshAwaited(); refreshRow() } }
    /// Of the recordings that have a job.
    private(set) var names: [RecordingID: String] = [:]
    /// The order and every model have been read. Until then nothing is said to be empty.
    private(set) var isLoaded = false

    private var states: [ModelID: ModelSetupState] = [:] { didSet { refreshRow() } }
    /// Of the recordings that have a job: what their text is to be made with.
    private(set) var requests: [RecordingID: TranscriptionRequest] = [:] {
        didSet { if requests != oldValue { askForDownloads(); refreshAwaited(); refreshRow() } }
    }
    /// Of the transcriptions that are not finished: the downloads that the row can speak of. Kept
    /// apart from `requests`, which also has those of jobs that ended, and written only when it differs.
    private(set) var awaited: Set<TranscriptionRequest> = []
    /// Says where a transcription stands, in the words used everywhere. Without it the job says.
    @ObservationIgnored var textSetup: TextSetup? { didSet { askForDownloads(); refreshRow() } }
    private var descriptors: [ModelDescriptor] = []
    var question: QueueQuestion?
    /// A change could not be written, so nothing changed.
    var showsNotSaved = false
    /// Models whose files are being checked or removed. That is not a download, also when
    /// it fails.
    @ObservationIgnored private var checking: Set<ModelID> = []

    let device: String
    @ObservationIgnored let work: any WorkQueueService
    @ObservationIgnored let models: any ModelSetupService
    @ObservationIgnored let announce: @MainActor (String) -> Void
    @ObservationIgnored private let library: any RecordingLibrary

    init(
        work: any WorkQueueService, models: any ModelSetupService, library: any RecordingLibrary, device: String? = nil,
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) {
        self.announce = announce
        self.work = work
        self.models = models
        self.library = library
        self.device = device ?? RecordWording.device
    }

    convenience init(services: AppServices) {
        self.init(work: services.work, models: services.models, library: services.library)
    }

    // MARK: - Following the services

    /// Reads everything and keeps it current until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between.
        let changes = await library.changes().dropFirst()
        let snapshots = await work.snapshots()
        let listed = await models.models()
        for model in listed {
            let state = await models.state(of: model.id)
            // Begun before anybody looked here, a check of installed files looks like a download.
            if state == .verifying, await models.isCheckingInstalled(model.id) { checking.insert(model.id) }
            apply(state, of: model)
        }
        apply(await work.snapshot())
        await readAllNames()
        isLoaded = true
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.followDownloads() }
            group.addTask {
                for await next in snapshots {
                    await self.apply(next)
                    await self.readNewNames()
                }
            }
            group.addTask { for await change in changes { await self.apply(change) } }
            for model in listed {
                group.addTask {
                    for await state in await self.models.stateStream(of: model.id) { await self.apply(state, of: model) }
                }
            }
        }
    }

    /// The downloads are known beside the queue, not by it. Without `snapshot`, which draws the
    /// row by itself.
    private func followDownloads() async {
        for await _ in Observations({ self.awaited.map { self.textSetup?.download(for: $0) } }) { refreshRow() }
    }

    private func refreshAwaited() {
        let next = Set(unfinished.filter { $0.kind == .transcription }.compactMap { requests[$0.recordingID] })
        if awaited != next { awaited = next }
    }

    func apply(_ next: WorkSnapshot) {
        snapshot = next
        dropSettledQuestion()
    }

    func apply(_ state: ModelSetupState, of model: ModelDescriptor) {
        if !descriptors.contains(where: { $0.id == model.id }) { descriptors.append(model) }
        let before = states[model.id]
        switch state {
        case .removing: checking.insert(model.id)
        case .verifying where before?.isUsable == true: checking.insert(model.id)
        case .verifying, .failed: break
        default: checking.remove(model.id)
        }
        states[model.id] = state
        dropSettledQuestion()
    }

    /// A question about something that has moved on is not asked, also not later.
    private func dropSettledQuestion() {
        if let question, ask(question) == nil { self.question = nil }
    }

    /// A name is read again only for the recording that changed.
    private func apply(_ change: LibraryChange) async {
        switch change {
        case .added(let id), .updated(let id):
            // Without a job the old name is only forgotten, and read when a job comes.
            if snapshot.jobs.contains(where: { $0.recordingID == id }) {
                await readName(id)
            } else {
                names[id] = nil
                requests[id] = nil
            }
        case .reloaded: await readAllNames()
        // A job whose recording has gone keeps its name, and goes with it.
        case .deleted, .recentlyDeletedChanged: break
        }
    }

    /// For when any name may have changed unheard.
    private func readAllNames() async {
        let withJobs = Set(snapshot.jobs.map(\.recordingID))
        names = names.filter { withJobs.contains($0.key) }
        requests = requests.filter { withJobs.contains($0.key) }
        for id in withJobs { await readName(id) }
    }

    private func readNewNames() async {
        for id in Set(snapshot.jobs.map(\.recordingID)) where names[id] == nil { await readName(id) }
    }

    private func readName(_ id: RecordingID) async {
        guard let recording = try? await library.recording(id) else { return }
        requests[id] = recording.transcriptionRequest
        names[id] = recording.title
    }

    private func askForDownloads() { textSetup?.need(requests.values) }

    // MARK: - What there is

    var unfinished: [WorkJob] {
        snapshot.jobs.filter { if case .failed = $0.state { false } else { true } }
    }

    var downloads: [QueueDownload] {
        descriptors.compactMap { model in
            guard !checking.contains(model.id), let state = states[model.id] else { return nil }
            let shown: QueueDownload.State? = switch state {
            case .waiting(let reason): .waiting(reason)
            case .downloading(let received, let total, let fraction):
                .downloading(receivedBytes: received, totalBytes: total, fraction: fraction)
            case .verifying: .verifying
            case .failed(_, let message): .failed(message: message)
            // `preparing` is also a model being loaded for work, which is not a download.
            case .notInstalled, .preparing, .ready, .updateRequired, .removing: nil
            }
            return shown.map { QueueDownload(id: model.id, name: model.name, state: $0) }
        }
    }

    // MARK: - The row

    /// `nil`: nothing is unfinished, and there is no row. A failure alone does not keep it, but
    /// saved work that could not be read does: nothing else tells of it.
    /// Stored and written only when it differs, so that a tick of progress which changes
    /// nothing in it does not redraw the Library.
    private(set) var row: QueueRowLine?
    /// Stored apart: the list as a whole asks only this, and is not to be drawn for each percent.
    private(set) var hasRow = false

    /// Everything the row is made of is in `snapshot` and `states`, or changes just before them.
    private func refreshRow() {
        let next = currentRow
        if row != next { row = next }
        if hasRow != (next != nil) { hasRow = next != nil }
    }

    private var currentRow: QueueRowLine? {
        // Jobs can be missing from the list then.
        if snapshot.isUnreadable { return QueueRowLine(text: QueueWording.unreadable, hasFailure: true) }
        let jobs = unfinished
        let active = downloads.filter { !$0.isFailed }
        guard !jobs.isEmpty || !active.isEmpty else {
            return snapshot.hasSetAside ? QueueRowLine(text: QueueWording.setAside, hasFailure: true) : nil
        }

        let failed = snapshot.jobs.count - jobs.count + downloads.count - active.count
        if failed > 0 {
            return QueueRowLine(text: QueueWording.joined([
                QueueWording.failedCount(failed), QueueWording.remainingCount(jobs.count + active.count),
            ]), hasFailure: true)
        }
        guard !jobs.isEmpty else {
            guard active.count == 1, let only = active.first else {
                return QueueRowLine(text: QueueWording.downloadCount(active.count))
            }
            return QueueRowLine(text: line(of: only))
        }

        // The row says what the first job says, unless the recordings stand in different places.
        let first = jobs.first(where: \.isUnderWay) ?? jobs.first { $0.state != .waiting(.paused) } ?? jobs[0]
        var text = words(of: first)
        let recordings = Set(jobs.map(\.recordingID)).count
        if recordings > 1, jobs.contains(where: { words(of: $0) != text }) {
            return QueueRowLine(text: QueueWording.recordingCount(recordings))
        }
        var bar: QueueRowLine.Bar?
        if jobs.count == 1, active.isEmpty, first.isUnderWay {
            var fraction: Double?
            if case .running(let measured) = first.state, !first.isPausing { fraction = measured }
            // A transcription's words have the number already.
            if let fraction, first.kind != .transcription { text = QueueWording.joined([text, QueueWording.percent(fraction)]) }
            // To the percent the words say, so that the row changes only with them.
            bar = QueueRowLine.Bar(fraction: fraction.map { ($0 * 100).rounded() / 100 })
        }
        return QueueRowLine(text: text, bar: bar)
    }

    /// Where one job stands, as the row says it.
    private func words(of job: WorkJob) -> String {
        if let state = textState(of: job) { return state.line(device: device) }
        if followsDownload(job) { return QueueWording.waitingForDownload }
        if case .waiting(let wait) = job.state { return QueueWording.waiting(wait, isNext: false, device: device) }
        return stage(of: job)
    }

    /// Of a transcription, the same as under its recording. `nil`: the queue's own words.
    func textState(of job: WorkJob) -> TextState? {
        guard job.kind == .transcription else { return nil }
        switch job.state {
        case .waiting(let wait):
            let download = textSetup?.download(for: requests[job.recordingID])
            // A job that was stopped says so; one that waits for its turn says first what is missing.
            let isStopped = wait == .paused || wait == .leftApp || wait == .endedBySystem
            return TextState(job: .waiting(isStopped ? .appNotActive : .queued), wait: wait, download: download)
        case .preparing: return job.isPausing ? nil : .preparing
        case .running(let fraction): return job.isPausing ? nil : .transcribing(fraction)
        case .saving, .failed: return nil
        }
    }

    /// The stage of a job under way.
    func stage(of job: WorkJob) -> String {
        if job.isPausing { return QueueWording.pausing }
        return switch job.state {
        case .preparing: QueueWording.loadingModel
        case .saving: QueueWording.saving
        default: QueueWording.running(job.kind)
        }
    }

    private func line(of download: QueueDownload) -> String {
        switch download.state {
        case .waiting(let reason): QueueWording.download(reason)
        case .downloading(_, _, let fraction):
            QueueWording.joined([QueueWording.downloading, QueueWording.percent(fraction)])
        case .verifying: QueueWording.verifying
        case .failed(let message): message
        }
    }
}

extension WorkJob {
    /// The one that has the model now.
    var isUnderWay: Bool {
        switch state {
        case .preparing, .running, .saving: true
        case .waiting, .failed: false
        }
    }
}
