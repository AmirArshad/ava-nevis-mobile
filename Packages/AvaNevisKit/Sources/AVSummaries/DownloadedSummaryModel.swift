import AVCore
import Foundation
import LlamaKit

/// What runs a model file. The real one is `Llama`; tests have a double.
protocol LanguageEngine: Sendable {
    var isLoaded: Bool { get async }
    func load(_ file: URL, contextTokens: Int) async throws
    /// The memory is free when this returns, also after a call that was given up.
    func unload() async
    func tokens(in texts: [String]) async throws -> [Int]
    func answer(to parts: [LlamaPart], grammar: String, sampling: LlamaSampling, limit: Int) async throws -> LlamaAnswer
}

extension Llama: LanguageEngine {}

/// What differs between the models that can be downloaded.
struct DownloadedModelProfile: Hashable, Sendable {
    let id: ModelID
    let name: String
    let file: String
    /// Before everything else.
    let start: String
    /// A turn is `turnStart`, the role, a new line, the words and `turnEnd`.
    let turnStart: String
    let turnEnd: String
    /// Where the model goes on, with its reasoning off.
    let answerStart: String
    let sampling: LlamaSampling

    /// Reasoning off is an empty thought in this one.
    static let bonsai = DownloadedModelProfile(
        id: ModelID(rawValue: "ternary-bonsai-2-9b-gguf"), name: "Bonsai 2 9B", file: "Ternary-Bonsai-2-9B-Q2_0.gguf",
        start: "", turnStart: "<|im_start|>", turnEnd: "<|im_end|>\n", answerStart: "<|im_start|>assistant\n<think>\n\n</think>\n\n",
        sampling: LlamaSampling(temperature: 0.1, topP: 0.8, topK: 20)
    )
    /// This one reasons only when it is told to.
    static let gemma = DownloadedModelProfile(
        id: ModelID(rawValue: "gemma-4-e4b-it-gguf"), name: "Gemma 4 E4B", file: "gemma-4-E4B-it-Q4_0.gguf",
        start: "<bos>", turnStart: "<|turn>", turnEnd: "<turn|>\n", answerStart: "<|turn>model\n",
        sampling: LlamaSampling(temperature: 0.1, topP: 0.95, topK: 64)
    )
    static let all = [bonsai, gemma]

    /// The model's own form of a talk. What was said is never read as one of its marks.
    func prompt(system: String, user: String) -> [LlamaPart] {
        func turn(_ role: String, _ text: String) -> [LlamaPart] {
            [.mark("\(turnStart)\(role)\n"), .text(text.trimmingCharacters(in: .whitespacesAndNewlines)), .mark(turnEnd)]
        }
        return (start.isEmpty ? [] : [.mark(start)]) + turn("system", system) + turn("user", user) + [.mark(answerStart)]
    }
}

/// A model that the user has downloaded. It is in memory between `open` and `close` only.
actor DownloadedSummaryModel: SummaryModel {
    nonisolated let profile: DownloadedModelProfile
    nonisolated var name: String { profile.name }
    nonisolated var id: ModelID? { profile.id }
    /// iOS lets no app off screen use the graphics chip.
    nonisolated var stopsOffScreen: Bool { true }
    /// The models can hold more. More room takes more memory, and larger pieces gave no better summaries.
    static let context = 8192

    private let files: any ModelSetupService
    private let fit: SummaryModelFit
    private let engine: any LanguageEngine
    private var reservation: ModelReservation?

    init(_ profile: DownloadedModelProfile, files: any ModelSetupService, fit: SummaryModelFit = .thisDevice, engine: any LanguageEngine = Llama()) {
        self.profile = profile
        self.files = files
        self.fit = fit
        self.engine = engine
    }

    func availability() async -> SummaryAvailability {
        // No download would help such a device, so this comes first.
        guard fit == .fits else { return .tooLittleMemory }
        return await files.installedLocation(of: profile.id) == nil ? .needsSetup : .ready
    }

    /// Both know well over a hundred languages, and their makers give no list that a program could
    /// ask. The language needs a name, because the instructions name it.
    func supports(language: String) -> Bool { Locale(identifier: "en").localizedString(forIdentifier: language) != nil }

    // MARK: In memory

    var isOpen: Bool { get async { await engine.isLoaded } }

    func open() async throws(SummaryModelError) {
        if await engine.isLoaded { return }
        // What was held for a model that stopped.
        await close()
        guard fit == .fits else { throw .unavailable(.tooLittleMemory) }
        guard let files = await files.reserve(profile.id) else { throw .unavailable(.needsSetup) }
        reservation = files
        do {
            try await engine.load(files.folder.appending(path: profile.file), contextTokens: Self.context)
        } catch {
            await close()
            throw .notLoaded
        }
        await self.files.finishedLoading(files)
    }

    func close() async {
        await engine.unload()
        guard let held = reservation else { return }
        reservation = nil
        await files.release(held)
    }

    // MARK: Asking

    func contextTokens() -> Int { Self.context }

    func tokens(in text: String) async -> Int { await tokens(in: [text])[0] }

    func tokens(in texts: [String]) async -> [Int] { (try? await engine.tokens(in: texts)) ?? texts.map(AppleSummaryModel.estimate) }

    func pieceOverhead(language: String) async -> Int {
        // The marks and the lines around the transcript take less than 80.
        await tokens(in: AppleSummaryModel.pieceInstructions(language) + Self.form) + 80
    }

    /// Apple's framework tells its model the form of an answer. Here it is said in words, and the
    /// grammar lets nothing else through.
    static let form = """


        Answer with one JSON object and nothing else, in this form:
        {"keyPoints":[{"quote":string,"title":string,"summary":string}],"outcomes":[{"quote":string,"text":string}],"nextSteps":[{"quote":string,"text":string,"owner":string,"due":string}],"openQuestions":[{"quote":string,"text":string}],"summary":string}
        A list with nothing in it is []. Never write an entry without words.
        keyPoints: main points, at most 4. title: a few words. summary: one sentence on what was said.
        outcomes: only what was decided or settled, at most 3. Empty if nothing was.
        nextSteps: only what someone said they will do, at most 4. Empty if nobody did. owner: name of the person who will do it, or Unknown. due: the day or date that was said for it, or none.
        openQuestions: only questions that were asked and got no answer, at most 2. Empty if there are none.
        quote: the words from the transcript that say it, copied exactly as they stand there, without the name of the speaker, at most 12 words. text: one sentence.
        summary: two or three sentences on what was said, with the facts that matter.
        """

    private static let strings = #"""

        string ::= "\"" ( [^"\\\x7F\x00-\x1F] | "\\" (["\\bfnrt] | "u" [0-9a-fA-F]{4}) )+ "\""
        """#

    /// A space after a colon or a comma is allowed: Gemma writes one, and without it put the colon
    /// into the words.
    private static let grammar = #"""
        root ::= "{\"keyPoints\":" s "[" (point ("," s point){0,3})? "]," s "\"outcomes\":" s "[" (remark ("," s remark){0,2})? "]," s "\"nextSteps\":" s "[" (step ("," s step){0,3})? "]," s "\"openQuestions\":" s "[" (remark ("," s remark)?)? "]," s "\"summary\":" s string "}"
        s ::= " "?
        point ::= "{\"quote\":" s string "," s "\"title\":" s string "," s "\"summary\":" s string "}"
        remark ::= "{\"quote\":" s string "," s "\"text\":" s string "}"
        step ::= "{\"quote\":" s string "," s "\"text\":" s string "," s "\"owner\":" s string "," s "\"due\":" s string "}"
        """# + strings

    private static let overviewGrammar = #"root ::= "{\"summary\":" " "? string "}""# + strings

    private struct Piece: Decodable {
        struct Point: Decodable { var quote, title, summary: String }
        struct Remark: Decodable { var quote, text: String }
        struct Step: Decodable { var quote, text, owner, due: String }
        var keyPoints: [Point]
        var outcomes: [Remark]
        var nextSteps: [Step]
        var openQuestions: [Remark]
        var summary: String
    }

    private struct Overview: Decodable { var summary: String }

    func summarize(piece: String, language: String, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
        let answer: Piece = try await ask(
            system: AppleSummaryModel.pieceInstructions(language) + Self.form, user: AppleSummaryModel.piecePrompt(piece, language: language),
            grammar: Self.grammar, answerTokens: answerTokens
        )
        return PieceDraft(
            overview: answer.summary,
            keyPoints: answer.keyPoints.map { .init(quote: $0.quote, title: $0.title, text: $0.summary) },
            outcomes: answer.outcomes.map { .init(quote: $0.quote, text: $0.text) },
            nextSteps: answer.nextSteps.map { .init(quote: $0.quote, text: $0.text, owner: $0.owner, due: $0.due) },
            openQuestions: answer.openQuestions.map { .init(quote: $0.quote, text: $0.text) }
        )
    }

    func overview(of overviews: [String], language: String, answerTokens: Int) async throws(SummaryModelError) -> String {
        let answer: Overview = try await ask(
            system: AppleSummaryModel.overviewInstructions(language) + """


            Answer with one JSON object and nothing else, in this form: {"summary":string}
            summary: three to five sentences on the whole recording, with the facts that matter.
            """,
            user: AppleSummaryModel.overviewPrompt(overviews), grammar: Self.overviewGrammar, answerTokens: answerTokens
        )
        return answer.summary
    }

    private func ask<Answer: Decodable>(
        system: String, user: String, grammar: String, answerTokens: Int
    ) async throws(SummaryModelError) -> Answer {
        let answer: LlamaAnswer
        do {
            answer = try await engine.answer(
                to: profile.prompt(system: system, user: user), grammar: grammar, sampling: profile.sampling, limit: answerTokens
            )
        } catch LlamaError.tooLong {
            throw .tooLong
        } catch LlamaError.stopped, LlamaError.notLoaded {
            // The library cannot go on with this model in memory. It is loaded again for the next try.
            await close()
            throw .busy
        } catch {
            // Also when the task was cancelled, which the caller sees for itself.
            throw .unusable
        }
        guard answer.isWhole, let decoded = try? JSONDecoder().decode(Answer.self, from: Data(answer.text.utf8)) else { throw .unusable }
        return decoded
    }
}
