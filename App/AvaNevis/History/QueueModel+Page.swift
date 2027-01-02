import AVCore
import Foundation

/// A job or a download, as a row of the page.
enum QueueItem: Identifiable, Equatable {
    case job(WorkJob)
    case download(QueueDownload)

    enum ID: Hashable { case job(WorkJobID), download(ModelID) }

    var id: ID {
        switch self {
        case .job(let job): .job(job.id)
        case .download(let download): .download(download.id)
        }
    }
}

enum QueueAction: Hashable, Sendable {
    case pause, resume, doNext, cancel, retry, setUpModel, dismiss
}

/// What has to be answered before something is thrown away.
struct QueueQuestion: Equatable {
    enum Kind: Hashable { case cancel, pause }
    var kind: Kind
    var item: QueueItem.ID
}

/// A question in words.
struct QueueAsk: Equatable {
    var title: String
    var message: String
    var confirm: String
    var keep: String
    var isDestructive: Bool
}

/// A state of the whole device that holds the work, said once above the page.
enum QueueCondition: Equatable {
    /// Wins over Low Power Mode and has no way past it.
    case tooHot
    case pausedInLowPower
    /// Still going; it would pause when the app is left. With "Continue anyway".
    case lowPowerAhead
}

extension QueueModel {
    // MARK: - The sections

    var attention: [QueueItem] {
        snapshot.jobs.filter { if case .failed = $0.state { true } else { false } }.map(QueueItem.job)
            + downloads.filter(\.isFailed).map(QueueItem.download)
    }

    var inProgress: [QueueItem] { unfinished.filter(\.isUnderWay).map(QueueItem.job) }
    /// In the order in which they will run, paused and held ones too.
    var waiting: [QueueItem] { unfinished.filter { !$0.isUnderWay }.map(QueueItem.job) }
    var downloading: [QueueItem] { downloads.filter { !$0.isFailed }.map(QueueItem.download) }

    var isEmpty: Bool { snapshot.jobs.isEmpty && downloads.isEmpty && !snapshot.isUnreadable && !snapshot.hasSetAside }

    /// Everything that could run was stopped by hand.
    var isQueuePaused: Bool { !unfinished.isEmpty && unfinished.allSatisfy { $0.state == .waiting(.paused) } }

    var condition: QueueCondition? {
        let jobs = unfinished
        if jobs.contains(where: { $0.state == .waiting(.tooHot) }) { return .tooHot }
        if jobs.contains(where: { $0.state == .waiting(.lowPower) }) { return .pausedInLowPower }
        // Only where something would otherwise go on: nothing is offered that cannot be kept.
        let goesOn = jobs.contains { $0.runsAfterLeaving && $0.state != .waiting(.paused) }
        return snapshot.isLowPower && !snapshot.allowsLowPower && goesOn ? .lowPowerAhead : nil
    }

    // MARK: - What can be done

    func actions(for item: QueueItem) -> [QueueAction] {
        switch item {
        case .download(let download):
            return switch download.state {
            case .waiting, .downloading: [.cancel]
            // The files are being moved into place; it may be too late to stop.
            case .verifying: []
            case .failed: [.setUpModel, .dismiss]
            }
        case .job(let job):
            if case .failed(let failure) = job.state {
                return switch failure.remedy {
                case .retry: [.retry, .dismiss]
                case .setUpModel: [.setUpModel, .dismiss]
                case .none: [.dismiss]
                }
            }
            var actions: [QueueAction] = []
            if case .waiting(.needsModel) = job.state, !followsDownload(job) { actions.append(.setUpModel) }
            if job.state == .waiting(.paused) {
                actions.append(.resume)
            } else if job.canPause && !job.isPausing {
                actions.append(.pause)
            }
            if job.canDoNext { actions.append(.doNext) }
            // While the result is being saved a cancel does nothing.
            if job.state != .saving { actions.append(.cancel) }
            return actions
        }
    }

    /// Does it, or asks first where something would be thrown away.
    func choose(_ action: QueueAction, on item: QueueItem) async {
        switch (action, item) {
        case (.cancel, .download): question = QueueQuestion(kind: .cancel, item: item.id)
        case (.cancel, .job(let job)) where lost(by: job) != nil: question = QueueQuestion(kind: .cancel, item: item.id)
        case (.pause, .job(let job)) where job.pauseLosesProgress && job.isUnderWay:
            question = QueueQuestion(kind: .pause, item: item.id)
        default: await perform(action, on: item)
        }
    }

    func confirm(_ question: QueueQuestion) async {
        self.question = nil
        guard let item = item(question.item) else { return }
        await perform(question.kind == .cancel ? .cancel : .pause, on: item)
    }

    /// `nil` where the question no longer stands.
    func ask(_ question: QueueQuestion) -> QueueAsk? {
        switch item(question.item) {
        case nil: nil
        case .download?: QueueWording.cancelDownload
        case .job(let job)?:
            switch question.kind {
            case .pause: job.isUnderWay && job.state != .saving ? QueueWording.pauseQuestion : nil
            case .cancel: lost(by: job).map { QueueWording.cancel(job.kind, lost: $0) }
            }
        }
    }

    /// The sentence about what a cancel would throw away. `nil`: nothing.
    private func lost(by job: WorkJob) -> String? {
        var isRunning = false
        switch job.state {
        case .running: isRunning = true
        case .waiting, .preparing: break
        case .saving, .failed: return nil
        }
        // A speaker search keeps nothing on the way.
        if job.kind == .speakers { return isRunning ? QueueWording.lostSpeakers : nil }
        let saved = job.savedFraction ?? 0
        // Less would be written as 0%.
        if saved >= 0.005 { return QueueWording.lost(job.kind, done: saved) }
        return isRunning || saved > 0 ? QueueWording.lostWork : nil
    }

    private func item(_ id: QueueItem.ID) -> QueueItem? {
        switch id {
        case .job(let id): snapshot.jobs.first { $0.id == id }.map(QueueItem.job)
        case .download(let id): downloads.first { $0.id == id }.map(QueueItem.download)
        }
    }

    private func perform(_ action: QueueAction, on item: QueueItem) async {
        switch item {
        case .download(let download):
            switch action {
            case .cancel: await models.cancel(download.id)
            case .dismiss: await models.dismissFailure(of: download.id)
            default: break
            }
        case .job(let job):
            do throws(WorkQueueError) {
                switch action {
                case .pause: try await work.pause(job.id)
                case .resume: try await work.resume(job.id)
                case .cancel: try await work.cancel(job.id)
                case .retry: try await work.retry(job.id)
                case .dismiss: try await work.dismiss(job.id)
                case .doNext:
                    try await work.doNext(job.id)
                    announce(QueueWording.movedNext(job.kind, name: name(of: job)))
                case .setUpModel: break
                }
            } catch {
                // A job that is gone takes its row with it; there is nothing to say.
                if error == .notSaved { showsNotSaved = true }
            }
        }
    }

    func setAsideWasSeen() async { await work.setAsideWasSeen() }
    func continueInLowPower() async { await work.continueInLowPower() }

    // MARK: - A row in words

    func name(of job: WorkJob) -> String {
        names[job.recordingID].flatMap { $0.isEmpty ? nil : $0 } ?? QueueWording.recording
    }

    /// Speakers that wait for a model which is on its way: there is nothing to set up.
    func followsDownload(_ job: WorkJob) -> Bool {
        guard job.kind == .speakers, case .waiting(.needsModel) = job.state else { return false }
        return downloads.contains { !$0.isFailed && SpeakerModels.all.contains($0.id) }
    }

    /// The stage or the reason, without a number.
    func status(of job: WorkJob) -> String {
        switch job.state {
        // The card above the page says it once for all.
        case .waiting(.tooHot) where condition == .tooHot, .waiting(.lowPower) where condition == .pausedInLowPower:
            QueueWording.waiting(.turn, isNext: false, device: device)
        case .waiting where followsDownload(job): QueueWording.waitingForDownload
        case .waiting(let wait): textState(of: job)?.line(device: device) ?? QueueWording.waiting(wait, isNext: job.isNext, device: device)
        case .preparing, .running, .saving: stage(of: job)
        case .failed(let failure): failure.message ?? QueueWording.unexpected
        }
    }
}
