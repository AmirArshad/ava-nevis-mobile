import Foundation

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
