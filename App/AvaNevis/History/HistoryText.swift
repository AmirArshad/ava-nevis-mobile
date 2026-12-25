import AVCore
import AVEncoding
import Foundation
import UIKit

/// The words History uses for errors and stored facts.
enum HistoryText {
    /// For sentences that name where something happens.
    @MainActor static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    static func message(for error: any Error) -> String {
        switch error {
        case let error as LibraryError: library(error)
        case let error as TranscriptionError: transcription(error)
        case let error as AudioFileError: audio(error)
        case let error as PlaybackFailure: playback(error)
        default: error.localizedDescription
        }
    }

    private static func library(_ error: LibraryError) -> String {
        switch error {
        case .notFound: String(localized: "This recording is no longer in the library.")
        case .notInRecentlyDeleted: String(localized: "This recording is no longer in Recently Deleted.")
        case .damaged(let detail): String(localized: "The library file is damaged. A copy was kept. \(detail)")
        case .writeFailed(let detail): detail
        case .audioMissing: String(localized: "The audio file of this recording is missing.")
        case .invalidTitle: String(localized: "Enter a name of up to 200 characters.")
        case .replacementNotAnswered: replacementUnanswered
        case .versionNotFound: String(localized: "This older transcript is no longer in the library.")
        }
    }

    private static func transcription(_ error: TranscriptionError) -> String {
        switch error {
        case .engineUnavailable(_, let availability): unavailable(availability)
        case .audioOnlyRecording: String(localized: "This recording was saved as audio only.")
        case .audioUnreadable(let detail), .modelLoadFailed(let detail), .engineFailed(let detail): detail
        case .cancelled: String(localized: "Transcription was cancelled.")
        case .replacementNeedsAnswer: replacementUnanswered
        }
    }

    static func unavailable(_ availability: EngineAvailability) -> String {
        switch availability {
        case .ready: String(localized: "Ready")
        case .needsSetup: String(localized: "Needs setup")
        case .unsupportedLanguage: String(localized: "This engine does not support the language of this recording.")
        case .unsupportedDevice(let reason): reason
        }
    }

    private static func audio(_ error: AudioFileError) -> String {
        switch error {
        case .notFound: String(localized: "The audio file of this recording is missing.")
        case .writeFailed(_, ENOSPC): String(localized: "There is not enough free storage.")
        case .writeFailed, .alreadyExists: String(localized: "The copy could not be written.")
        case .cannotOpen, .readFailed, .closed, .invalidSeek: String(localized: "The audio file could not be read.")
        case .unsupportedFormat, .damaged: String(localized: "The audio file is damaged or in a format this app cannot read.")
        case .codecFailed, .incompleteFrame, .alreadyFinished, .abandoned: String(localized: "The audio could not be converted.")
        }
    }

    static func playback(_ failure: PlaybackFailure) -> String {
        switch failure {
        case .recordingInProgress: String(localized: "Playback is off while you are recording.")
        case .outputUnavailable: String(localized: "The audio output could not be started. Try again.")
        case .unreadable(let detail): detail
        }
    }
}

// MARK: - Transcribing again

extension HistoryText {
    /// The code of a job that ended because a transcript with hand-made changes would
    /// have been replaced without an answer about it as it is now.
    static let replacementNotConfirmedCode = "REPLACEMENT_NOT_CONFIRMED"

    fileprivate static var replacementUnanswered: String {
        String(localized: "This transcript has speaker names or text that were changed by hand. AvaNevis replaces it only after you choose what happens to it. Nothing was changed.")
    }

    /// Why a transcription failed, for one line in a list. The queue's own words, except
    /// where nothing broke and only an answer is missing.
    static func failure(code: String, message: String?) -> String {
        if code == replacementNotConfirmedCode { return String(localized: "Transcribing again needs your answer") }
        return message ?? String(localized: "Transcription failed")
    }

    /// What a new transcript will not have, and what becomes of the old one.
    static func replacementMessage(_ handwork: TranscriptHandwork) -> String {
        let names = distinct(handwork.speakerNames)
        var lost: [String] = switch names.count {
        case 0: []
        case 1: [String(localized: "The new transcript will not have the speaker name you gave: \(list(names)).")]
        case 2...3: [String(localized: "The new transcript will not have the speaker names you gave: \(list(names)).")]
        default: [String(localized: "The new transcript will not have the \(names.count) speaker names you gave.")]
        }
        if handwork.textEdited {
            lost.append(names.isEmpty
                ? String(localized: "The new transcript will not have the changes made to the text of this one.")
                : String(localized: "It will not have the changes made to the text either."))
        }
        return lost.joined(separator: " ") + "\n\n" + String(localized: "You can keep the old transcript as an older version. If you replace it, it is deleted for good with these changes when the new one is saved. It is not moved to Recently Deleted.")
    }

    /// Names in a sentence. Each keeps its own direction, so that a Persian name does not
    /// reorder the English around it.
    static func list(_ names: [String]) -> String {
        distinct(names).map { "\u{2068}\($0)\u{2069}" }.formatted(.list(type: .and))
    }

    private static func distinct(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    static func engine(_ run: EngineRun) -> String {
        run.engineLabel.isEmpty || run.engineLabel == "unknown" ? String(localized: "Transcript engine unknown") : run.engineLabel
    }

    static func deleteVersionMessage(_ version: TranscriptVersion) -> String {
        String(localized: "\(engine(version.engineRun)), \(date(version.engineRun.completedAt)). It is deleted for good and not moved to Recently Deleted. The recording and its current transcript stay.")
    }
}

// MARK: - Recently Deleted

extension HistoryText {
    /// What Delete does in History.
    static var deleteMessage: String {
        String(localized: "The recording moves to Recently Deleted and is kept there for \(RecentlyDeleted.keepingDays) days. It still uses storage until it is deleted for good.")
    }

    static func recentlyDeletedRule(bytes: Int64) -> String {
        let size = bytes.formatted(.byteCount(style: .file))
        return String(localized: "Recordings are kept here for \(RecentlyDeleted.keepingDays) days and then deleted for good. Until then they still use storage: \(size) in total.")
    }

    static func deleteAllMessage(count: Int) -> String {
        String(localized: "This deletes \(count) recordings for good. This cannot be undone.")
    }

    /// Entries that are neither shown nor ever removed.
    static func unreadableEntries(count: Int) -> String {
        String(localized: "\(count) recordings here cannot be read right now. They are kept.")
    }

    /// Names no moment: a recording past its date goes with one of the next checks.
    static func timeLeft(for entry: DeletedRecording, now: Date) -> String {
        let days = RecentlyDeleted.daysLeft(until: entry.removalDate, now: now)
        guard !entry.isDue, days > 0 else { return String(localized: "Due to be deleted") }
        return String(localized: "\(days) days left")
    }
}

/// The stored engine facts, one row each. What was not stored says so.
struct EngineFact: Hashable, Identifiable {
    let label: String
    let value: String
    var id: String { label }

    static func all(for run: EngineRun, locale: Locale = .current) -> [EngineFact] {
        func known(_ value: String?) -> String {
            value.flatMap { $0.isEmpty || $0 == "unknown" ? nil : $0 } ?? String(localized: "Not recorded")
        }
        return [
            EngineFact(label: String(localized: "Engine"), value: known(run.engineLabel)),
            EngineFact(label: String(localized: "Model"), value: known(run.model)),
            EngineFact(label: String(localized: "Revision"), value: known(run.modelRevision)),
            EngineFact(label: String(localized: "Processor asked for"), value: compute(run.requestedCompute) ?? String(localized: "Not recorded")),
            // `nil` means the system did not say. It never means "as requested".
            EngineFact(label: String(localized: "Processor used"), value: compute(run.actualCompute) ?? String(localized: "Not reported by the system")),
            EngineFact(label: String(localized: "Device"), value: known(run.deviceModel)),
            EngineFact(label: String(localized: "System"), value: known(run.osVersion)),
            EngineFact(label: String(localized: "App version"), value: known(run.appVersion)),
            EngineFact(label: String(localized: "Finished"), value: run.completedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))),
        ]
    }

    private static func compute(_ value: String?) -> String? {
        switch value {
        case nil, "": nil
        case "all": String(localized: "Any available")
        case "cpuOnly": String(localized: "Main processor")
        case "cpuAndNeuralEngine": String(localized: "Main processor and Neural Engine")
        case "cpuAndGPU": String(localized: "Main processor and graphics")
        case .some(let other): other
        }
    }
}
