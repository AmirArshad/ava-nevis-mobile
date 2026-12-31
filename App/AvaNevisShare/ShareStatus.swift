import Foundation
import Synchronization

/// What the share sheet shows after AvaNevis was tapped there. It is only ever about the one
/// file that is being shared, never about other waiting files, the library or the app lock.
enum ShareStatus: Equatable, Sendable {
    /// The system brings the file, or it is being copied. `nil` while nobody knows how far it is.
    case copying(fraction: Double?)
    /// The whole copy is on this device's disk. Never shown before that.
    /// `hasBanner`: a notification leads to the file, and the sheet closes by itself.
    case waiting(title: String, hasBanner: Bool)
    /// Nothing was kept.
    case failed(ShareFailure)
}

/// What the sheet says once the file is kept. A notification leads to the file, or the
/// person has to open AvaNevis themselves and is told how.
struct ShareKeptText: Equatable {
    let heading: String
    /// Only where the person has to find the file themselves.
    let name: String?
    let next: String

    init(title: String, hasBanner: Bool) {
        heading = hasBanner ? String(localized: "Ready to import") : String(localized: "File copied")
        name = hasBanner ? nil : title
        next = hasBanner
            ? String(localized: "Tap the notification to finish importing.")
            : String(localized: "Open AvaNevis and tap Import to save it in Library.")
    }

    /// For VoiceOver, all of it at once.
    var spoken: String { ["\(heading).", name.map { "\($0)." }, next].compactMap(\.self).joined(separator: " ") }
}

enum ShareFailure: Error, Equatable, Sendable {
    /// `needed` is what must be free, when it is known.
    case notEnoughSpace(needed: Int64?)
    /// A folder, a link, or nothing that is audio or video.
    case unsupported
    /// The other app did not hand the file over, or the system could not fetch it.
    case notHandedOver
    /// The copy could not be written, or AvaNevis's folder could not be opened.
    case notCopied
}

/// The system tells of a copy's progress far more often than the sheet's figure changes. Only a
/// new whole percent goes on to the main actor.
final class CopyPercent: Sendable {
    private let last = Mutex(-1)

    /// The whole percent of `fraction`, or `nil` when this one or a later one has been given.
    func new(_ fraction: Double) -> Int? {
        let percent = Int((min(1, max(0, fraction)) * 100).rounded(.down))
        return last.withLock { last in
            guard percent > last else { return nil }
            last = percent
            return percent
        }
    }
}
