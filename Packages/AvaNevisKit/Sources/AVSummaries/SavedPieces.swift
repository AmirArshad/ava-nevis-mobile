import AVCore
import Foundation

/// The finished pieces of a summary as they are on disk, so that an end of the app costs no more
/// than the piece in hand. They are worth something only for exactly the same work.
struct SavedPieces: Codable, Hashable, Sendable {
    /// Raise it with every change to the instructions, the tuning, the checks of a draft, what is
    /// withheld from the model, how overviews are brought together or this file: a summary never
    /// consists of pieces that were made in two ways.
    static let version = 2

    /// What the pieces were made from and with.
    struct Basis: Codable, Hashable, Sendable {
        var version = SavedPieces.version
        var job: WorkJobID
        /// The transcript's hash.
        var transcript: String
        /// `nil`: the system's own.
        var model: ModelID?
        var revision: String
        var format: String
        var language: String
    }

    var basis: Basis
    /// Those that the work began with. New ones do not end it.
    var speakerNamesHash: String
    var tag: String?
    var fraction: Double
    var work: SummaryWork.Saved

    /// `nil` before the first piece: there is nothing to go on with.
    init?(_ work: SummaryWork, on basis: Basis, speakerNamesHash: String, tag: String?, fraction: Double) {
        guard let saved = work.saved, saved.isUsable else { return nil }
        (self.basis, self.speakerNamesHash, self.tag, self.fraction, self.work) = (basis, speakerNamesHash, tag, fraction, saved)
    }

    /// `nil` when it is damaged or belongs to other work.
    init?(_ data: Data, for basis: Basis) {
        guard let read = try? JSONDecoder().decode(SavedPieces.self, from: data), read.basis == basis, read.work.isUsable,
              (0...1).contains(read.fraction) else { return nil }
        self = read
    }

    var data: Data? { try? JSONEncoder().encode(self) }
}

extension SummaryWork {
    /// Everything that a step changes, except the pauses for a busy model.
    struct Saved: Codable, Hashable, Sendable {
        struct Round: Codable, Hashable, Sendable {
            var groups: [[String]]
            var merged: [String]
        }

        var hasQuestionMarks: Bool
        var open: [Piece]
        var done: [DraftCheck.Checked]
        var missing: [SummaryRange]
        var leftOut: Int
        var unmerged: Int
        var facts: SummaryRunFacts
        var overviews: [String]?
        var stitched: [String]
        var round: Round?
        var result: SummaryText?

        /// A piece is finished, and the numbers fit. Without one a person who tries again after
        /// everything was refused would get the same answer at once.
        var isUsable: Bool { !done.isEmpty && done.count == facts.pieces && leftOut >= 0 && open.allSatisfy { !$0.passages.isEmpty } }
    }
}
