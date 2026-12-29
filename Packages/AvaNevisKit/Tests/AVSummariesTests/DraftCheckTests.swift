import AVCore
@testable import AVSummaries
import Foundation
import Testing

/// What of a model's answer is kept.
@Suite struct DraftCheckTests {
    private static let lines: [(String?, String)] = [
        ("Marta", "The garden show moves from the 12th to the 19th of May."), ("Ilko", "I will tell the florists by Wednesday."),
        ("Marta", "Do we have parking for the vans?"), ("Ilko", "Nobody knows yet."), ("Marta", "The deposit of 2,400 euros is paid."),
        ("Marta", "We drop the"), ("Marta", "crossword puzzle for good."),
    ]
    private static func piece(_ lines: [(String?, String)] = lines) -> Piece {
        Piece(passages: lines.enumerated().map { Passage(start: Double($0) * 10, end: Double($0) * 10 + 9, speaker: $1.0, text: $1.1) })
    }

    private func check(_ draft: PieceDraft, _ piece: Piece = piece()) -> DraftCheck.Checked? {
        DraftCheck(quoteMatch: 0.6, passages: piece.passages, language: "en").check(draft, of: piece)
    }

    @Test func theTimeIsWhereTheQuoteStands() throws {
        let checked = try #require(check(PieceDraft(overview: "They talk.", keyPoints: [
            .init(quote: "Marta: the deposit of 2,400 Euros is paid", title: "Deposit", text: "2,400 euros are paid."),
            // Over two lines of the transcript.
            .init(quote: "We drop the crossword puzzle", title: "Puzzle", text: "It is dropped."),
        ])))
        #expect(checked.keyPoints.map(\.times) == [[40], [50]])
    }

    @Test func inventedWordsNumbersAndNamesAreDropped() throws {
        let checked = try #require(check(PieceDraft(
            overview: "The show moves. It costs 900 euros. It is on the 19th.",
            keyPoints: [
                .init(quote: "The mayor opens the show on Sunday", title: "Mayor", text: "The mayor comes."),
                .init(quote: "The deposit of 2,400 euros is paid", title: "Deposit", text: "3,400 euros are paid."),
                .init(quote: "", title: "Nothing", text: "No quote."), .init(quote: "deposit", title: "One", text: "One word."),
            ],
            nextSteps: [
                .init(quote: "I will tell the florists by Wednesday", text: "Tell the florists.", owner: "Benno", due: "Friday"),
                .init(quote: "Do we have parking for the vans?", text: "Find parking.", owner: "Ilko"),
            ]
        )))
        #expect(checked.overview == "The show moves. It is on the 19th.")
        #expect(checked.keyPoints.isEmpty)
        #expect(checked.nextSteps == [SummaryItem(text: "Tell the florists.", times: [10])])
    }

    @Test func ownerAndDayThatWereSaid() throws {
        let step = PieceDraft.Entry(quote: "I will tell the florists by Wednesday.", text: "Tell the florists.", owner: "Ilko", due: "Wednesday")
        let outcome = PieceDraft.Entry(quote: "I will tell the florists by Wednesday.", text: "Ilko tells them.")
        let checked = try #require(check(PieceDraft(overview: "They talk.", outcomes: [outcome], nextSteps: [step, step])))
        #expect(checked.nextSteps == [SummaryItem(text: "Tell the florists.", owner: "Ilko", due: "Wednesday", times: [10])])
        // It stands under the next steps already.
        #expect(checked.outcomes.isEmpty)
    }

    @Test func aQuestionWasAsked() throws {
        let draft = PieceDraft(overview: "They talk.", openQuestions: [
            .init(quote: "Do we have parking for the vans", text: "Is there parking?"),
            .init(quote: "The deposit of 2,400 euros is paid", text: "Is it paid?"),
        ])
        #expect(try #require(check(draft)).openQuestions.map(\.text) == ["Is there parking?"])
        // An engine that writes no question marks: then the model is believed.
        let plain = Self.piece(Self.lines.map { ($0.0, $0.1.replacingOccurrences(of: "?", with: "")) })
        #expect(try #require(check(draft, plain)).openQuestions.count == 2)
    }

    @Test func scriptsWithoutSpaces() throws {
        let piece = Self.piece([(nil, "来週の会議は火曜日に変わりました。"), (nil, "資料は田中さんが準備します。")])
        let checked = try #require(check(PieceDraft(overview: "会議の話。", nextSteps: [
            .init(quote: "資料は田中さんが準備します", text: "資料を準備する。", owner: "田中さん"),
            .init(quote: "山田さんが車を洗います", text: "車を洗う。"),
        ]), piece))
        #expect(checked.nextSteps == [SummaryItem(text: "資料を準備する。", owner: "田中さん", times: [10])])
    }

    @Test(arguments: ["The transcript is empty.", "No transcript was provided. Please share it.", "Es wurde kein Transkript bereitgestellt.", "", "In 1999 it was 5."])
    func noOverview(_ overview: String) { #expect(check(PieceDraft(overview: overview)) == nil) }

    @Test func piecesAreOfOneSizeAndLoseNothing() {
        let passages = Passage.all(of: speech(100).segments)
        let pieces = Piece.split(passages, sizes: passages.map { _ in 30 }, limit: 900)
        #expect(pieces.count == 4 && pieces.flatMap(\.passages) == passages)
        #expect(pieces.map(\.passages.count).allSatisfy { (20...30).contains($0) })
        let (first, second) = pieces[0].halves!
        #expect(first.passages + second.passages == pieces[0].passages && abs(first.passages.count - second.passages.count) < 3)
    }

    @Test(.timeLimit(.minutes(1))) func aLineOfMegabytes() {
        let long = String(repeating: "Some words that go on. ", count: 100_000)
        #expect(Passage.all(of: [TranscriptSegment(start: 0, end: 1, text: long)]).count > 3000)
    }

    @Test func aVeryLongLineIsDivided() {
        let long = Array(repeating: "Some words that go on.", count: 200).joined(separator: " ")
        let parts = Passage.all(of: [TranscriptSegment(start: 3, end: 900, text: long)])
        #expect(parts.count > 5 && parts.allSatisfy { $0.text.count <= 600 && $0.start == 3 })
        #expect(parts.map(\.text).joined(separator: " ") == long)
        #expect(Passage.all(of: [TranscriptSegment(start: 0, end: 1, text: String(repeating: "字", count: 2000))]).map(\.text.count).reduce(0, +) == 2000)
    }

    @Test func thePersonIsNamedWhereItChanges() {
        #expect(Self.piece().text(paragraph: 30) == """
        Marta: The garden show moves from the 12th to the 19th of May. Ilko: I will tell the florists by Wednesday. Marta: Do we have parking for the vans?
        Ilko: Nobody knows yet. Marta: The deposit of 2,400 euros is paid. We drop the
        Marta: crossword puzzle for good.
        """)
    }

    @Test func everyPieceIsHeard() {
        let lists = (0..<5).map { piece in (0..<4).map { SummaryItem(text: "\(piece) \($0)", times: [Double(piece * 100 + $0)]) } }
        let chosen = SummaryWork.chosen(lists, keep: 7)
        #expect(chosen.map(\.text) == ["0 0", "0 1", "1 0", "1 1", "2 0", "3 0", "4 0"])
    }
}
