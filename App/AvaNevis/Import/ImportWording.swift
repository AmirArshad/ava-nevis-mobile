import AVCore
import Foundation

/// Every sentence of the Import tab that is not a plain label. Kept together for the copy pass.
///
/// "Import", never "upload": nothing leaves the device.
enum ImportWording {
    // MARK: States

    static var checking: String { String(localized: "Checking the file") }
    static var importing: String { String(localized: "Importing") }
    static var waiting: String { String(localized: "Waiting for the recording to finish") }
    static var saving: String { String(localized: "Saving") }
    static var cancelling: String { String(localized: "Cancelling") }
    /// Only spoken.
    static var readyToImport: String { String(localized: "Ready to import") }
    /// Only spoken.
    static var cancelled: String { String(localized: "Import cancelled") }

    static func fetching(_ source: ImportState.Source) -> String {
        switch source {
        case .iCloud: String(localized: "Getting the file from iCloud")
        case .photos: String(localized: "Getting the video from Photos")
        case .elsewhere: String(localized: "Getting the file")
        }
    }

    // MARK: Before an import

    static var original: String { String(localized: "Only the audio is saved. The original stays where it is.") }
    static var recordingFirst: String { String(localized: "Finish recording before importing") }

    /// For a file that arrives while a recording is open.
    static var recordingIsOpen: String { String(localized: "A recording is in progress. Finish it, then choose the file again.") }

    /// What is missing for a transcript, before a file is chosen. `nil` when nothing is.
    static func setup(_ plan: AfterStopPlan) -> ImportDisplay.Note? {
        switch plan {
        case .transcribe, .audioOnly:
            nil
        case .noEngine:
            .init(text: String(localized: "No engine chosen for transcription"), tone: .neutral, leadsToSettings: true)
        case .needsSetup(let engine):
            .init(text: String(localized: "\(engine) needs setup to transcribe"), tone: .neutral,
                  symbol: "arrow.down.circle", leadsToSettings: true)
        case .unsupportedLanguage(let engine):
            .init(text: unsupportedLanguage(engine), tone: .warning, leadsToSettings: true)
        case .unsupportedDevice(let engine, let reason):
            .init(text: unsupportedDevice(engine, reason), tone: .warning, leadsToSettings: true)
        }
    }

    /// The same for the chosen file, below the choice it is about.
    static func choice(_ plan: AfterStopPlan) -> (engine: ImportDisplay.Note?, language: ImportDisplay.Note?) {
        switch plan {
        case .transcribe, .audioOnly:
            (nil, nil)
        case .noEngine:
            (.init(text: String(localized: "The recording waits until you choose an engine."), tone: .neutral), nil)
        case .needsSetup(let engine):
            (.init(text: String(localized: "The recording waits until \(engine) is set up."), tone: .neutral,
                   symbol: "arrow.down.circle", leadsToSettings: true), nil)
        case .unsupportedLanguage(let engine):
            (nil, .init(text: String(localized: "\(unsupportedLanguage(engine)). There will be no transcript."), tone: .warning))
        case .unsupportedDevice(let engine, let reason):
            (.init(text: String(localized: "\(unsupportedDevice(engine, reason)) There will be no transcript."), tone: .warning), nil)
        }
    }

    private static func unsupportedLanguage(_ engine: String) -> String {
        String(localized: "\(engine) doesn’t support the chosen language")
    }

    private static func unsupportedDevice(_ engine: String, _ reason: String) -> String {
        String(localized: "\(engine) can’t be used. \(reason)")
    }

    static var noTranscript: String { String(localized: "There will be no transcript.") }

    /// Promises a transcript only where there can be one.
    static func start(audioOnly: Bool, plan: AfterStopPlan?) -> String {
        if audioOnly { return String(localized: "Import audio only") }
        return switch plan {
        case .transcribe, .needsSetup: String(localized: "Import and transcribe")
        case nil, .noEngine, .audioOnly, .unsupportedLanguage, .unsupportedDevice: String(localized: "Import")
        }
    }

    /// `nil` for a file with one track.
    static func tracks(_ candidate: ImportCandidate) -> String? {
        guard candidate.audioTrackCount > 1 else { return nil }
        return candidate.kind == .video
            ? String(localized: "This video has \(candidate.audioTrackCount) audio tracks. The first one is imported.")
            : String(localized: "This file has \(candidate.audioTrackCount) audio tracks. The first one is imported.")
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

    static func noRoom(_ candidate: ImportCandidate, device: String) -> String {
        guard let needed = candidate.neededBytes, let free = candidate.freeBytes else {
            return String(localized: "Not enough storage on this \(device).")
        }
        return String(localized: "Not enough storage. The import needs about \(size(needed)), and \(size(free)) is available on this \(device).")
    }

    // MARK: Results

    static var saved: String { String(localized: "Import saved") }
    static var silent: String { String(localized: "This file has no audible sound.") }
    static var refused: String { String(localized: "Not imported") }

    static func unfinished(_ titles: [String]) -> String {
        titles.count == 1
            ? String(localized: "The import of “\(titles[0])” did not finish.")
            : String(localized: "The imports of \(titles.map { "“\($0)”" }.formatted(.list(type: .and))) did not finish.")
    }

    static func chooseAgain(count: Int) -> String {
        count == 1
            ? String(localized: "Choose the file again to import it.")
            : String(localized: "Choose each file again to import it.")
    }

    // MARK: Errors

    /// Why nothing was imported, each with its own sentence.
    static func sentence(for error: ImportError, device: String) -> String {
        switch error {
        case .noSound: String(localized: "This video has no audio.")
        case .protected: String(localized: "This file is copy-protected, so its sound can’t be read.")
        case .unsupported: String(localized: "The system can’t open this kind of file.")
        case .damaged: String(localized: "This file is damaged and can’t be read to the end.")
        case .refersElsewhere: String(localized: "This file’s sound is kept in another file or on the web, not in the file itself.")
        case .sampleRate: String(localized: "This file’s sample rate is too low or too high to import.")
        case .tooLong: String(localized: "This file is longer than the \(Int(ImportLimits.maxDuration / 86_400))-day limit.")
        case .notEnoughSpace(let needed?):
            String(localized: "Not enough storage on this \(device). The import needs about \(size(needed)).")
        case .notEnoughSpace(nil): String(localized: "Not enough storage on this \(device).")
        case .stalled: String(localized: "The import stopped making progress. Try again.")
        case .changed: String(localized: "The file was moved, changed or deleted after you chose it. Choose it again.")
        case .notReadable: String(localized: "The system didn’t let AvaNevis read this file.")
        case .busy: String(localized: "Another import is still running. Try again when it has finished.")
        case .cancelled: String(localized: "The import was cancelled.")
        case .saveFailed(let reason): String(localized: "The audio could not be saved. \(reason)")
        }
    }

    static func sentence(for failure: ImportFailure, device: String) -> String {
        switch failure {
        case .refused(let error): sentence(for: error, device: device)
        case .notFetched(.photos, let reason): String(localized: "Could not get the video from Photos. \(reason)")
        case .notFetched(.iCloud, let reason): String(localized: "Could not get the file from iCloud. \(reason)")
        case .notFetched(.elsewhere, let reason): String(localized: "Could not get the file. \(reason)")
        }
    }

    // Why the system could not fetch a file.
    static var noConnection: String { String(localized: "There is no internet connection.") }
    static var connectionFailed: String { String(localized: "The connection failed.") }
    static var serverUnreachable: String { String(localized: "The service that holds it can’t be reached.") }
    static var signedOut: String { String(localized: "You are signed out of the service that holds it.") }
    static var notInICloud: String { String(localized: "It isn’t available in iCloud right now.") }
    static var nothingHandedOver: String { String(localized: "Photos didn’t provide a video.") }

    // MARK: History

    static func importedFrom(_ kind: ImportSourceKind) -> String {
        switch kind {
        case .audio: String(localized: "Imported from an audio file")
        case .video: String(localized: "Imported from a video")
        }
    }

    // MARK: Waiting files

    static func waitingHeading(count: Int?) -> String {
        guard let count else { return String(localized: "Waiting to import") }
        return String(localized: "Waiting to import (\(count))")
    }

    static var waitingUnreadableTitle: String { String(localized: "Can’t check waiting files") }

    static func waitingUnreadableDetail(hasLastKnown: Bool) -> String {
        hasLastKnown
            ? String(localized: "The list below may be out of date. Try again in a moment.")
            : String(localized: "AvaNevis couldn’t load the shared files. Try again in a moment.")
    }

    static var lastKnownFiles: String { String(localized: "Last known files") }

    static func notRemovedTitle(_ title: String) -> String {
        String(localized: "Couldn’t remove “\(title)”")
    }

    static var notRemovedDetail: String {
        String(localized: "AvaNevis still has this copy. Try again.")
    }

    static var alreadyImported: String { String(localized: "Already imported") }
    static var alreadyImportedDetail: String { String(localized: "You can remove these copies.") }

    static var libraryUnknownTitle: String { String(localized: "Can’t check History") }

    static var libraryUnknownDetail: String {
        String(localized: "AvaNevis can’t tell whether these files have already been imported. Importing is unavailable until it can.")
    }

    static func removeConfirmTitle(_ filename: String) -> String {
        String(localized: "Remove “\(filename)”?")
    }

    /// For a row whose recording is saved, where "AvaNevis's copy" could mean the recording.
    static var removeImportedMessage: String {
        String(localized: "This permanently deletes the waiting copy. It doesn’t delete a recording in History.")
    }

    static var removeConfirmMessage: String {
        String(localized: "This permanently deletes AvaNevis’s copy. It doesn’t delete anything in the other app.")
    }

    static func receivedDate(
        _ date: Date,
        now: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        var cal = calendar
        cal.locale = locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: cal, timeZone: cal.timeZone))
        if cal.isDate(date, inSameDayAs: now) {
            return String(localized: "Today, \(time)")
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, calendar: cal, timeZone: cal.timeZone))
    }

    static func waitingFacts(
        byteCount: Int64,
        receivedAt: Date,
        now: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let sizeText = size(byteCount)
        let dateText = receivedDate(receivedAt, now: now, calendar: calendar, locale: locale)
        return String(localized: "\(sizeText) · \(dateText)")
    }

    static func otherWaiting(count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1
            ? String(localized: "1 other file waiting")
            : String(localized: "\(count) other files waiting")
    }
}
