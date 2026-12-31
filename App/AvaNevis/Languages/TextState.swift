import AVCore
import Foundation

/// Where the text of a recording stands, in the one set of words that Record, Import, Library,
/// a recording's page and the queue share. Pure: `TextSetup` gathers what it is made from.
enum TextState: Hashable {
    case audioOnly
    case notStarted
    case chooseLanguage
    case checkingLanguage
    case unsupported(language: String)
    /// Nobody has agreed to the download. `bytes` is `nil` when the size is not known.
    case setUp(language: String?, bytes: Int64?, isUpdate: Bool)
    case waitingForDownload(ModelWaitReason, bytes: Int64?)
    case downloading(language: String?, fraction: Double)
    case checkingDownload
    case downloadFailed
    /// Everything is here and the job is not running.
    case waiting(WorkWait)
    case preparing
    case transcribing(Double?)
    case failed
    case ready
    case noSpeech

    /// What a download for text is doing, before any job. `nil`: it can be used.
    init?(asset state: ModelSetupState?, language: String?, bytes: Int64?) {
        switch state {
        case nil, .notInstalled?, .removing?: self = .setUp(language: language, bytes: bytes, isUpdate: false)
        case .updateRequired?: self = .setUp(language: language, bytes: bytes, isUpdate: true)
        case .waiting(let reason)?: self = .waitingForDownload(reason, bytes: bytes)
        case .downloading(_, _, let fraction)?: self = .downloading(language: language, fraction: fraction)
        case .verifying?: self = .checkingDownload
        case .failed?: self = .downloadFailed
        case .ready?, .preparing?: return nil
        }
    }

    /// The state of a job.
    /// - Parameters:
    ///   - wait: why it waits, when the queue has said it.
    ///   - download: what its files are doing. `nil`: they can be used.
    init(job: TranscriptionJobState, wait: WorkWait?, download: TextState?) {
        switch job {
        case .waiting(.needsModelSetup): self = download ?? .waiting(.checkingModel)
        case .waiting(.appNotActive): self = .waiting(wait ?? .leftApp)
        case .waiting(.queued), .waiting(.deviceBusy):
            // The queue looks at the files only when the job's turn comes. Files that are
            // missing hold it back before anything else does.
            if let download { self = download }
            else if case .needsModel? = wait { self = .waiting(.checkingModel) }
            else { self = .waiting(wait ?? .turn) }
        case .preparing: self = .preparing
        case .running(let fraction): self = .transcribing(fraction)
        case .completed: self = .ready
        case .failed: self = .failed
        }
    }

    /// For a recording that was just saved. `nil`: it was not queued, and why is kept
    /// nowhere else, so the notice says that itself.
    /// - Parameters:
    ///   - download: what the files for its language are doing. `nil`: they can be used.
    ///   - before: what stands in the way of queueing it at all.
    init?(outcome: TranscriptionOutcome, wait: WorkWait?, download: TextState?, before: TextState?) {
        switch outcome {
        case .audioOnly: self = .audioOnly
        case .noEngine: self = before ?? .notStarted
        case .queued(_, let job): self.init(job: job, wait: wait, download: download)
        case .noSpeech: self = .noSpeech
        case .notQueued: return nil
        }
    }

    /// The line is itself the way to the download, or to the choice of a language.
    var needsPerson: Bool {
        switch self {
        case .chooseLanguage, .setUp, .downloadFailed: true
        default: false
        }
    }

    /// A tap shows how the download goes.
    var isDownload: Bool {
        switch self {
        case .waitingForDownload, .downloading, .checkingDownload: true
        default: false
        }
    }

    var fraction: Double? {
        switch self {
        case .downloading(_, let fraction): fraction
        case .transcribing(let fraction): fraction
        default: nil
        }
    }

    func line(device: String) -> String {
        switch self {
        case .audioOnly: String(localized: "Audio only")
        case .notStarted: String(localized: "Not transcribed yet")
        case .chooseLanguage: String(localized: "Choose language")
        case .checkingLanguage: String(localized: "Checking your language")
        case .unsupported(let language): LanguageNames.waits(language, device: device)
        case .setUp(let language, let bytes, let isUpdate): Self.setUp(language, bytes: bytes, isUpdate: isUpdate)
        case .waitingForDownload(let reason, let bytes): Self.sized(QueueWording.download(reason), bytes)
        case .downloading(let language, let fraction):
            QueueWording.joined([
                language.map { String(localized: "Downloading \(Self.name($0))") } ?? QueueWording.downloading,
                QueueWording.percent(fraction),
            ])
        case .checkingDownload: String(localized: "Checking download…")
        case .downloadFailed: QueueWording.joined([QueueWording.downloadFailed, String(localized: "Try again")])
        case .waiting(.turn), .waiting(.needs): String(localized: "Waiting for other work")
        case .waiting(let wait): QueueWording.waiting(wait, isNext: false, device: device)
        case .preparing: QueueWording.loadingModel
        case .transcribing(let fraction):
            QueueWording.joined([QueueWording.running(.transcription)] + (fraction.map { [QueueWording.percent($0)] } ?? []))
        case .failed: String(localized: "Couldn’t transcribe")
        case .ready: String(localized: "Transcript ready")
        case .noSpeech: String(localized: "No speech found.")
        }
    }

    private static func setUp(_ language: String?, bytes: Int64?, isUpdate: Bool) -> String {
        let what: String = switch (language, isUpdate) {
        case (let language?, false): String(localized: "Set up \(name(language))")
        case (nil, false): String(localized: "Set up transcription")
        case (let language?, true): String(localized: "Update \(name(language))")
        case (nil, true): String(localized: "Update transcription")
        }
        return sized(what, bytes)
    }

    private static func sized(_ text: String, _ bytes: Int64?) -> String {
        bytes.map { QueueWording.joined([text, ImportWording.size($0)]) } ?? text
    }

    /// Without its country, which would make a line of three.
    private static func name(_ code: String) -> String { LanguageNames.name(LanguageNames.base(code)) }
}
