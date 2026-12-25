import AVCore
import AVModels
import SwiftUI

/// Decides whether a download may be offered. The Download button is built from
/// this value, so it cannot be enabled while a fact is missing.
enum DownloadGate: Hashable {
    case allowed
    /// Something the user must be told is not known.
    case factsMissing
    case notEnoughStorage(needed: Int64, free: Int64)

    init(facts: ModelFacts?, details: ModelProgressDetails?, freeBytes: Int64?) {
        guard let facts, let details, let bytes = facts.downloadBytes, bytes > 0, details.neededBytes > 0,
              [facts.name, facts.purpose, facts.sourceHost, facts.repository, facts.revision, facts.license]
                  .allSatisfy({ !$0.isEmpty })
        else { self = .factsMissing; return }
        if let freeBytes, freeBytes < details.neededBytes {
            self = .notEnoughStorage(needed: details.neededBytes, free: freeBytes)
        } else {
            // An unknown amount of free space is said on the screen and does not
            // block: the store reports a full disk itself.
            self = .allowed
        }
    }
}

/// What the setup screen shows and offers for one state. Pure, so every state
/// is covered by a test.
struct ModelSetupPresentation: Hashable {
    enum Action: Hashable {
        case download, continueDownload, tryAgain, update
        case cancel, checkFiles, remove, deletePartial, tryRemovingAgain

        /// Starts a download, so it belongs under the facts and behind the gate.
        var startsDownload: Bool {
            switch self {
            case .download, .continueDownload, .tryAgain, .update: true
            case .cancel, .checkFiles, .remove, .deletePartial, .tryRemovingAgain: false
            }
        }

        /// Looks after files that are already here, so it stands last, away from what
        /// the user most likely came for.
        var isMaintenance: Bool {
            switch self {
            case .checkFiles, .remove, .deletePartial, .tryRemovingAgain: true
            case .download, .continueDownload, .tryAgain, .update, .cancel: false
            }
        }

        var isDestructive: Bool { isMaintenance && self != .checkFiles }

        var title: String {
            switch self {
            case .download: String(localized: "Download")
            case .continueDownload: String(localized: "Continue download")
            case .tryAgain: String(localized: "Try again")
            case .update: String(localized: "Download update")
            case .cancel: String(localized: "Cancel download")
            case .checkFiles: String(localized: "Check files")
            case .remove: String(localized: "Remove model")
            case .deletePartial: String(localized: "Delete partial download")
            case .tryRemovingAgain: String(localized: "Try removing again")
            }
        }
    }

    /// The row that names the state. `nil` when only the facts are shown.
    var row: ModelSetupState?
    /// Heads the state when the facts are shown as well. The first note belongs to it.
    var title: String?
    var notes: [String] = []
    /// Why the last attempt failed, when `row` does not say it.
    var problem: String?
    var actions: [Action] = []
    var showsMobileData = false

    /// The consent facts stand above every button that starts a download.
    var showsFacts: Bool { actions.contains(where: \.startsDownload) }

    static let removeFailedCode = "MODEL_REMOVE_FAILED"

    /// - Parameter updateProblem: Why the last update failed. The state does not
    ///   say it: after a failed update it is `updateRequired` again.
    init(state: ModelSetupState, details: ModelProgressDetails?, deviceName: String, updateProblem: String? = nil) {
        let staged = details?.stagedBytes ?? 0
        let keptNote = String(localized: "If you cancel, what has arrived is kept.")
        let openNote = String(localized: "The download runs only while AvaNevis is open. If you leave, you can continue it here later.")
        switch state {
        case .notInstalled where staged > 0:
            title = String(localized: "Partly downloaded")
            notes = [
                Self.staged(details, deviceName: deviceName),
                String(localized: "It continues only when you tap Continue download."),
            ]
            actions = [.continueDownload, .deletePartial]
            showsMobileData = true
        case .notInstalled:
            actions = [.download]
            showsMobileData = true
        case .waiting(let reason):
            row = state
            notes = [
                reason == .waitingForWiFi
                    ? String(localized: "This connection is mobile data, a personal hotspot, or in Low Data Mode. The download starts on Wi-Fi.")
                    : String(localized: "The download starts when this \(deviceName) is connected."),
                openNote, keptNote,
            ]
            actions = [.cancel]
            showsMobileData = true
        case .downloading(let received, let total, _):
            row = state
            if let total {
                notes.append(String(localized: "\(Self.bytes(received)) of \(Self.bytes(total))"))
            }
            notes += [openNote, keptNote]
            actions = [.cancel]
            showsMobileData = true
        case .verifying:
            row = state
            notes = [String(localized: "Every file is compared with its expected size and fingerprint before it is used.")]
        case .preparing:
            row = state
            notes = [String(localized: "This \(deviceName) is loading the model for the first time. It can take over a minute.")]
        case .ready:
            row = state
            notes = [String(localized: "Installed and checked. It needs no connection.")]
            actions = [.checkFiles, .remove]
        case .updateRequired:
            title = String(localized: "Update required")
            problem = updateProblem
            notes = [
                String(localized: "This model can’t transcribe until you download the update. The installed files have a fault that could garble words, so AvaNevis no longer uses them."),
                String(localized: "The installed files stay on this \(deviceName) until the new download has been checked."),
            ]
            if staged > 0, let details {
                notes += [
                    String(localized: "\(Self.bytes(staged)) of the \(Self.bytes(details.totalBytes)) update are already on this \(deviceName)."),
                    String(localized: "It continues only when you tap Continue download."),
                ]
            }
            // Deleting only the part is not offered: the store removes a model whole.
            actions = [staged > 0 ? .continueDownload : .update, .remove]
            showsMobileData = true
        case .removing:
            row = state
        case .failed(code: Self.removeFailedCode, _):
            row = state
            actions = [.tryRemovingAgain]
        case .failed:
            row = state
            title = String(localized: "Setup did not finish")
            notes = [String(localized: "Unfinished or damaged files are never used.")]
            if staged > 0 { notes += [Self.staged(details, deviceName: deviceName)] }
            actions = staged > 0 ? [.tryAgain, .deletePartial] : [.tryAgain]
            showsMobileData = true
        }
    }

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }
    static func exactBytes(_ count: Int64) -> String { String(localized: "\(count.formatted()) bytes") }

    /// The store's sentences for the same failures of a first download, which
    /// arrive there as a state. `nil` when nothing failed.
    static func problem(for error: ModelSetupError?) -> String? {
        switch error {
        case .notEnoughStorage(let needed, let free):
            String(localized: "There is not enough free storage. \(bytes(needed)) is needed and \(bytes(free)) is free.")
        case .verificationFailed:
            String(localized: "A downloaded file was damaged and has been deleted. Nothing was installed from it. Try again to download that file.")
        case .downloadFailed(let reason):
            String(localized: "The download stopped: \(reason). What has arrived is kept. Try again to continue.")
        case .cancelled, .busy, .unknownModel, nil: nil
        }
    }

    private static func staged(_ details: ModelProgressDetails?, deviceName: String) -> String {
        guard let details else { return "" }
        return String(localized: "\(bytes(details.stagedBytes)) of \(bytes(details.totalBytes)) are already on this \(deviceName).")
    }
}

/// Why the last download of each model failed. One for the whole app: a download
/// goes on when its screen is closed, and the next screen must still say why.
@MainActor
@Observable
final class ModelDownloadProblems {
    fileprivate(set) var errors: [ModelID: ModelSetupError] = [:]
}

/// Setup of the downloadable model. A download starts in `perform` and nowhere
/// else, so only from a tap.
@MainActor
@Observable
final class ModelSetupModel {
    let model: ModelID
    let deviceName: String
    private let setup: any ModelSetupService
    private let detailsProvider: any ModelSetupDetailsProviding
    private let storage: any StorageReporting
    private let preferences: AppPreferences
    private let problems: ModelDownloadProblems
    /// Whether a job is using this model right now.
    private let isInUse: @MainActor () async -> Bool

    /// `nil` until the first answer.
    private(set) var state: ModelSetupState?
    private(set) var facts: ModelFacts?
    private(set) var details: ModelProgressDetails?
    private(set) var freeBytes: Int64?
    private(set) var hasLoaded = false
    /// An answer that is not a state of the model, for example "busy".
    private(set) var notice: String?
    @ObservationIgnored private var restarting = false

    init(
        model: ModelID = ModelCatalogue.parakeetV3,
        setup: any ModelSetupService,
        details: any ModelSetupDetailsProviding,
        storage: any StorageReporting,
        preferences: AppPreferences,
        deviceName: String,
        problems: ModelDownloadProblems = ModelDownloadProblems(),
        isInUse: @escaping @MainActor () async -> Bool = { false }
    ) {
        self.model = model
        self.setup = setup
        detailsProvider = details
        self.storage = storage
        self.preferences = preferences
        self.deviceName = deviceName
        self.problems = problems
        self.isInUse = isInUse
    }

    convenience init(services: AppServices, dependencies: SettingsDependencies, preferences: AppPreferences) {
        self.init(
            setup: services.models, details: dependencies.modelDetails, storage: dependencies.storage,
            preferences: preferences, deviceName: SettingsDependencies.deviceName,
            problems: dependencies.downloadProblems,
            isInUse: { await Self.isTranscribing(.parakeetV3, services: services) }
        )
    }

    var gate: DownloadGate { DownloadGate(facts: facts, details: details, freeBytes: freeBytes) }

    var presentation: ModelSetupPresentation? {
        state.map {
            ModelSetupPresentation(
                state: $0, details: details, deviceName: deviceName,
                updateProblem: ModelSetupPresentation.problem(for: problems.errors[model])
            )
        }
    }

    /// What removing deletes. The size of an older set is not known here, so no
    /// size is claimed for it.
    var removalMessage: String {
        if state == .updateRequired {
            return String(localized: "This deletes the installed files and any part of the update from this \(deviceName). Recordings and transcripts stay. To use the model again, download it again.")
        }
        let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
        return String(localized: "This deletes the model’s files (\(size)) from this \(deviceName). Recordings and transcripts stay. To use it again, download it again.")
    }

    /// Follows the model until the task is cancelled. Never starts anything.
    func observe() async {
        await refresh()
        for await next in await setup.stateStream(of: model) {
            let changedKind = state.map { !$0.isSameKind(as: next) } ?? true
            // Read before the state is shown, so a kept part is known when
            // "not installed" appears.
            if changedKind { await refresh() }
            state = next
        }
    }

    /// Reads the facts again, for example after the user made room.
    func refresh() async {
        facts = await detailsProvider.facts(for: model, deviceName: deviceName)
        details = await detailsProvider.progressDetails(of: model)
        freeBytes = await storage.freeBytes()
        hasLoaded = true
    }

    /// - Parameter willDownload: called when the checks have let a download through,
    ///   before it starts. Not called when nothing is downloaded.
    func perform(_ action: ModelSetupPresentation.Action, willDownload: () -> Void = {}) async {
        notice = nil
        switch action {
        case .download, .continueDownload, .tryAgain, .update:
            await refresh()
            guard gate == .allowed else { return }
            willDownload()
            await install()
        case .cancel:
            await setup.cancel(model)
        case .checkFiles:
            do {
                if try await detailsProvider.checkFiles(of: model) {
                    notice = String(localized: "Every file is as it should be.")
                }
            } catch { report(error) }
        case .remove, .deletePartial, .tryRemovingAgain:
            if action != .deletePartial, await isInUse() {
                notice = String(localized: "This model is transcribing a recording. Remove it when that is done.")
                return
            }
            do { try await setup.remove(model) } catch { report(error) }
            await refresh()
        }
    }

    /// The store uses the setting from the next start, so a running or waiting
    /// download is stopped and started again. What has arrived is kept.
    func setMobileData(_ allowed: Bool) async {
        preferences.allowCellularModelDownloads = allowed
        await detailsProvider.setMobileDataAllowed(allowed)
        switch state {
        case .waiting, .downloading: break
        default: return
        }
        guard !restarting else { return }
        restarting = true
        await setup.cancel(model)
        let current = await setup.state(of: model)
        restarting = false
        // It may have finished, or failed, in the meantime.
        guard current == .notInstalled || current == .updateRequired else { return }
        await install()
    }

    private func install() async {
        await detailsProvider.setMobileDataAllowed(preferences.allowCellularModelDownloads)
        problems.errors[model] = nil
        do {
            try await setup.install(model)
        } catch {
            // Cancelling is no failure, and it may already have been followed by
            // a new start.
            if ModelSetupPresentation.problem(for: error) != nil { problems.errors[model] = error }
            report(error)
        }
    }

    /// Failures of a download are shown with the state. Only the rest is said here.
    private func report(_ error: ModelSetupError) {
        switch error {
        case .busy: notice = String(localized: "The model is busy. Try again in a moment.")
        case .unknownModel: notice = String(localized: "This version of AvaNevis does not know this model.")
        case .notEnoughStorage, .verificationFailed, .downloadFailed, .cancelled: break
        }
    }

    /// Whether the queue is using `engine` right now.
    static func isTranscribing(_ engine: EngineID, services: AppServices) async -> Bool {
        guard let recordings = try? await services.library.recordings() else { return false }
        for recording in recordings where recording.transcription == .pending && recording.transcriptionRequest?.engine == engine {
            switch await services.transcription.jobState(for: recording.id) {
            case .preparing, .running: return true
            default: continue
            }
        }
        return false
    }
}

extension ModelSetupState {
    /// Same case, whatever the progress.
    func isSameKind(as other: ModelSetupState) -> Bool {
        switch (self, other) {
        case (.downloading, .downloading), (.waiting, .waiting), (.failed, .failed): true
        default: self == other
        }
    }

    var isBusy: Bool {
        switch self {
        case .waiting, .downloading, .verifying, .preparing, .removing: true
        case .notInstalled, .ready, .updateRequired, .failed: false
        }
    }
}
