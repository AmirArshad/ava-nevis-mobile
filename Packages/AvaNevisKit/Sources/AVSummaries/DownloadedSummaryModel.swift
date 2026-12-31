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
    /// The instructions are kept for the next call, so nothing of a recording belongs there.
    func answer(
        after instructions: [LlamaPart], to parts: [LlamaPart], grammar: String, sampling: LlamaSampling, limit: Int
    ) async throws -> LlamaAnswer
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
    func instructions(_ system: String) -> [LlamaPart] { (start.isEmpty ? [] : [.mark(start)]) + turn("system", system) }

    /// What comes after them.
    func prompt(_ user: String) -> [LlamaPart] { turn("user", user) + [.mark(answerStart)] }

    private func turn(_ role: String, _ text: String) -> [LlamaPart] {
        [.mark("\(turnStart)\(role)\n"), .text(text.trimmingCharacters(in: .whitespacesAndNewlines)), .mark(turnEnd)]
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

    func revision() async -> String { await files.models().first { $0.id == profile.id }?.revision ?? "" }

    func availability() async -> SummaryAvailability {
        // No download would help such a device, so this comes first.
        guard fit == .fits else { return .tooLittleMemory }
        return await files.installedLocation(of: profile.id) == nil ? .needsSetup : .ready
    }

    func readiness() async -> WorkReadiness {
        if fit == .fits, await files.state(of: profile.id) == .verifying { return .checking }
        return await availability().missing(id) ?? .ready
    }

    func changes() async -> AsyncStream<WorkReadiness> {
        let states = await files.stateStream(of: profile.id)
        let (changes, sender) = AsyncStream.makeStream(of: WorkReadiness.self)
        let task = Task {
            var wasDownloading = false
            for await state in states {
                // Progress comes ten times a second and makes nothing ready.
                let isDownloading = if case .downloading = state { true } else { false }
                if !(isDownloading && wasDownloading) { sender.yield(await readiness()) }
                wasDownloading = isDownloading
            }
            sender.finish()
        }
        sender.onTermination = { _ in task.cancel() }
        return changes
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

    func pieceOverhead(language: String, as format: SummaryFormat) async -> Int {
        // The marks and the lines around the transcript take less than 80.
        await tokens(in: AppleSummaryModel.pieceInstructions(language, as: format) + Self.words(PieceForm(format))) + 80
    }

    /// Apple's framework tells its model the form of an answer. Here it is said in words, and the
    /// grammar lets nothing else through.
    static func words(_ form: PieceForm) -> String {
        let shape = form.lists.map { list in
            "\"\(list.name)\":[{\(list.fields.map { "\"\($0.name)\":string" }.joined(separator: ","))}]"
        } + ["\"\(PieceForm.overviewName)\":string"]
        let lists = form.lists.map { list in
            (["\(list.name): \(list.what), at most \(list.most)."] + [list.empty].filter { !$0.isEmpty }
                + list.fields.filter(\.isExplained).map { "\($0.name): \($0.meaning)." }).joined(separator: " ")
        }
        return """


        Answer with one JSON object and nothing else, in this form:
        {\(shape.joined(separator: ","))}
        A list with nothing in it is []. Never write an entry without words.
        \(lists.joined(separator: "\n"))
        quote: \(PieceForm.quote) as they stand there, without the name of the speaker, at most 12 words. text: one sentence.
        \(PieceForm.overviewName): \(PieceForm.overview).
        """
    }

    private static let strings = #"""

        string ::= "\"" ( [^"\\\x7F\x00-\x1F] | "\\" (["\\bfnrt] | "u" [0-9a-fA-F]{4}) )+ "\""
        """#

    /// A space after a colon or a comma is allowed: Gemma writes one, and without it put the colon
    /// into the words.
    static func grammar(_ form: PieceForm) -> String {
        func name(_ name: String) -> String { #"\"\#(name)\":"# }
        var rules: [String] = []
        let lists = form.lists.enumerated().map { index, list in
            rules.append("e\(index) ::= \"{" + list.fields.map { name($0.name) + "\" s string " }.joined(separator: "\",\" s \"") + "\"}\"")
            let more = list.most > 1 ? #" ("," s e\#(index)){0,\#(list.most - 1)}"# : ""
            return name(list.name) + "\" s \"[\" (e\(index)\(more))? \"],\" s \""
        }
        let root = "root ::= \"{" + lists.joined() + name(PieceForm.overviewName) + "\" s string \"}\""
        return ([root, #"s ::= " "?"#] + rules).joined(separator: "\n") + strings
    }

    static let overviewGrammar = #"root ::= "{\"summary\":" " "? string "}""# + strings

    private enum Value: Decodable {
        case text(String), entries([[String: String]])

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = if let text = try? value.decode(String.self) { .text(text) } else { .entries(try value.decode([[String: String]].self)) }
        }
    }

    private struct Overview: Decodable { var summary: String }

    func summarize(piece: String, language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
        let form = PieceForm(format)
        let answer: [String: Value] = try await ask(
            system: AppleSummaryModel.pieceInstructions(language, as: format) + Self.words(form),
            user: AppleSummaryModel.piecePrompt(piece, language: language), grammar: Self.grammar(form), answerTokens: answerTokens
        )
        guard case .text(let overview)? = answer[PieceForm.overviewName] else { throw .unusable }
        return try form.draft(overview: overview) { list throws(SummaryModelError) in
            guard case .entries(let entries)? = answer[list.name], entries.allSatisfy({ $0.count == list.fields.count }) else { throw .unusable }
            return entries
        }
    }

    func overview(of overviews: [String], language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> String {
        let answer: Overview = try await ask(
            system: AppleSummaryModel.overviewInstructions(language, as: format) + """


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
                after: profile.instructions(system), to: profile.prompt(user), grammar: grammar, sampling: profile.sampling, limit: answerTokens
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
