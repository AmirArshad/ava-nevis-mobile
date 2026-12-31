import AVCore
@testable import AVSummaries
import Foundation
import LlamaKit
import Testing

// The library for the simulator is a stand-in that runs no model.
#if os(macOS)
/// A whole model of some kilobytes, made here: one layer with made-up weights. It says nonsense, so
/// what an answer looks like comes from the grammar alone. No model file is needed for it.
private enum TinyModel {
    static let mark = "<|mark|>"
    private static let width = 32, heads = 4, inner = 64, room = 2048

    /// Word, score and kind (1 a usual one, 2 unknown, 3 a mark, 6 a single byte).
    private static let words: [(String, Float, Int32)] =
        [("<unk>", 0, 2), ("<s>", 0, 3), ("</s>", 0, 3), (mark, 0, 3)]
        + (0..<256).map { (String(format: "<0x%02X>", $0), 0, 6) }
        + [("a", -3, 1), ("b", -3, 1), ("ab", -1, 1), ("\u{2581}", -3, 1)]

    static func write(to file: URL) throws {
        let tensors: [(name: String, shape: [Int])] = [
            ("token_embd.weight", [width, words.count]), ("output_norm.weight", [width]), ("output.weight", [width, words.count]),
            ("blk.0.attn_norm.weight", [width]), ("blk.0.attn_q.weight", [width, width]), ("blk.0.attn_k.weight", [width, width]),
            ("blk.0.attn_v.weight", [width, width]), ("blk.0.attn_output.weight", [width, width]), ("blk.0.ffn_norm.weight", [width]),
            ("blk.0.ffn_gate.weight", [width, inner]), ("blk.0.ffn_down.weight", [inner, width]), ("blk.0.ffn_up.weight", [width, inner]),
        ]
        var facts = Data(), count = 0
        func fact(_ key: String, _ kind: UInt32, _ value: Data) {
            facts += text(key) + bytes(kind) + value
            count += 1
        }
        func list(_ kind: UInt32, _ values: [Data]) -> Data { bytes(kind) + bytes(UInt64(values.count)) + values.reduce(Data(), +) }
        fact("general.architecture", 8, text("llama"))
        for (key, value) in [
            ("context_length", room), ("embedding_length", width), ("block_count", 1), ("feed_forward_length", inner),
            ("attention.head_count", heads), ("rope.dimension_count", width / heads),
        ] { fact("llama.\(key)", 4, bytes(UInt32(value))) }
        fact("llama.attention.layer_norm_rms_epsilon", 6, bytes(Float(1e-5)))
        fact("tokenizer.ggml.model", 8, text("llama"))
        fact("tokenizer.ggml.tokens", 9, list(8, words.map { text($0.0) }))
        fact("tokenizer.ggml.scores", 9, list(6, words.map { bytes($0.1) }))
        fact("tokenizer.ggml.token_type", 9, list(5, words.map { bytes($0.2) }))
        for (key, id) in [("unknown", 0), ("bos", 1), ("eos", 2)] { fact("tokenizer.ggml.\(key)_token_id", 4, bytes(UInt32(id))) }
        fact("tokenizer.ggml.add_space_prefix", 7, Data([0]))

        var places = Data(), weights = Data(), random = SameEveryTime()
        for tensor in tensors {
            places += text(tensor.name) + bytes(UInt32(tensor.shape.count)) + tensor.shape.reduce(Data()) { $0 + bytes(UInt64($1)) }
            places += bytes(UInt32(0)) + bytes(UInt64(weights.count))
            for _ in 0..<tensor.shape.reduce(1, *) { weights += bytes(Float.random(in: -0.5...0.5, using: &random)) }
            pad(&weights)
        }
        var whole = Data("GGUF".utf8) + bytes(UInt32(3)) + bytes(UInt64(tensors.count)) + bytes(UInt64(count)) + facts + places
        pad(&whole)
        try (whole + weights).write(to: file)
    }

    private static func bytes(_ value: some Any) -> Data { withUnsafeBytes(of: value) { Data($0) } }
    private static func text(_ value: String) -> Data { bytes(UInt64(value.utf8.count)) + Data(value.utf8) }
    private static func pad(_ data: inout Data) { data += Data(count: (32 - data.count % 32) % 32) }

    /// The same weights every time.
    private struct SameEveryTime: RandomNumberGenerator {
        var state: UInt64 = 1
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }
}

#endif

/// The real llama.cpp, from the file to the answer. One test after the other: the library counts its
/// errors for the whole app, and a file that is no model is one.
@Suite(.serialized) struct TinyModelTests {
    private let sampling = LlamaSampling(temperature: 1, topP: 1, topK: 0)

    @Test func aFileThatIsNoModel() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "no-model-\(UUID().uuidString).gguf")
        try Data("GGUF and nothing right after it".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let llama = Llama()
        await #expect(throws: LlamaError.notLoaded) { try await llama.load(file, contextTokens: 512) }
        await #expect(throws: LlamaError.notLoaded) { try await llama.answer(to: [.text("a")], grammar: "root ::= \"a\"", sampling: sampling, limit: 4) }
        #expect(await !llama.isLoaded)
        await llama.unload()
    }

#if os(macOS)
    private func withModel(contextTokens: Int = 1024, _ body: (Llama) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tiny-\(UUID().uuidString).gguf")
        try TinyModel.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let llama = Llama()
        try await llama.load(file, contextTokens: contextTokens)
        #expect(await llama.isLoaded)
        try await body(llama)
        await llama.unload()
        #expect(await !llama.isLoaded)
        await #expect(throws: LlamaError.notLoaded) { try await llama.tokens(in: ["a"]) }
    }

    @Test func tokensAreCounted() async throws {
        try await withModel { llama in
            let long = String(repeating: "ab", count: 5_000)
            // Known words, single bytes, and what looks like a mark and is only said.
            let counts = try await llama.tokens(in: ["ab", "", "ab a", long, "é", TinyModel.mark, "a"])
            #expect(counts == [1, 0, 3, 5_000, 2, 8, 1])
            let none = try await llama.tokens(in: [])
            #expect(none.isEmpty)
            let cancelled = Task {
                while !Task.isCancelled { await Task.yield() }
                return try await llama.tokens(in: ["a"])
            }
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
        }
    }

    @Test func theGrammarDecidesWhatIsSaid() async throws {
        try await withModel { llama in
            // More than is read in one go, so the places in the text have to be right.
            let prompt: [LlamaPart] = [.mark(TinyModel.mark), .text(String(repeating: "ab ", count: 300))]
            let exact = try await llama.answer(to: prompt, grammar: #"root ::= "{\"ab\": \"é\"}""#, sampling: sampling, limit: 40)
            #expect(exact == LlamaAnswer(text: #"{"ab": "é"}"#, isWhole: true))

            let grammar = "root ::= [ab]{20}"
            let first = try await llama.answer(to: prompt, grammar: grammar, sampling: sampling, limit: 40)
            #expect(first.isWhole && first.text.count == 20 && Set(first.text).isSubset(of: "ab"))
            // Nothing of an earlier text is left.
            let again = try await llama.answer(to: prompt, grammar: grammar, sampling: sampling, limit: 40)
            #expect(again == first)

            let cut = try await llama.answer(to: prompt, grammar: grammar, sampling: sampling, limit: 3)
            #expect(!cut.isWhole && first.text.hasPrefix(cut.text) && !cut.text.isEmpty)
        }
    }

    /// Instructions are read once, and each answer is the one of a model that has read nothing before.
    @Test func instructionsAreKeptAndNothingElse() async throws {
        let grammar = "root ::= [ab]{40}"
        func instructions(_ count: Int) -> [LlamaPart] { [.mark(TinyModel.mark), .text(String(repeating: "ab a", count: count))] }
        func text(_ word: String, _ count: Int) -> [LlamaPart] { [.text(String(repeating: word, count: count))] }
        func ask(_ llama: Llama, _ instructions: [LlamaPart], _ text: [LlamaPart]) async throws -> LlamaAnswer {
            try await llama.answer(after: instructions, to: text, grammar: grammar, sampling: sampling, limit: 60)
        }
        func afresh(_ instructions: [LlamaPart], _ text: [LlamaPart]) async throws -> LlamaAnswer {
            var answer: LlamaAnswer?
            try await withModel { answer = try await ask($0, instructions, text) }
            return try #require(answer)
        }
        try await withModel { llama in
            // Each is 3 tokens and a mark.
            let (one, other) = (instructions(30), instructions(31))
            let texts = [text("b", 3), text("ab", 700), text("a", 1), text("b b", 90)]
            var whole: [LlamaAnswer] = []
            for piece in texts { whole.append(try await afresh(one, piece)) }
            #expect(Set(whole).count > 2)

            var read = 0
            func expectRead(_ tokens: Int, _ comment: Comment) async {
                let now = await llama.tokensRead
                #expect(now - read == tokens, comment)
                read = now
            }
            // Longer and shorter ones after each other, and the first again.
            #expect(try await ask(llama, one, texts[0]) == whole[0])
            await expectRead(91 + 3, "The first reads the instructions")
            for (index, count) in [(1, 700), (2, 1), (3, 270), (0, 3)] {
                #expect(try await ask(llama, one, texts[index]) == whole[index])
                await expectRead(count, "Text \(index) reads itself only")
            }

            // Calls that fail before and while they read.
            await #expect(throws: LlamaError.tooLong) { try await ask(llama, one, text("ab", 1000)) }
            await #expect(throws: LlamaError.badGrammar) { try await llama.answer(after: one, to: texts[1], grammar: "root ::= (", sampling: sampling, limit: 4) }
            #expect(try await ask(llama, one, texts[3]) == whole[3])
            await expectRead(270, "A failed call takes nothing away")

            // Others take their place, also when there are none.
            #expect(try await ask(llama, other, texts[1]) == afresh(other, texts[1]))
            await expectRead(94 + 700, "Others are read")
            #expect(try await ask(llama, [], texts[1]) == afresh([], texts[1]))
            await expectRead(700, "Without any")
            #expect(try await ask(llama, one, texts[1]) == whole[1])
            await expectRead(91 + 700, "The first ones again")
        }
    }

    /// Wherever a cancel comes, in the instructions or in the text, the next answer does not know of it.
    @Test(.timeLimit(.minutes(1))) func aCancelledReadLeavesNothing() async throws {
        let grammar = "root ::= [ab]{40}"
        let instructions: [LlamaPart] = [.mark(TinyModel.mark), .text(String(repeating: "ab a", count: 150))]
        let (long, short): ([LlamaPart], [LlamaPart]) = ([.text(String(repeating: "ab", count: 400))], [.text("ba")])
        var expected: LlamaAnswer?
        try await withModel { expected = try await $0.answer(after: instructions, to: short, grammar: grammar, sampling: sampling, limit: 60) }
        try await withModel { llama in
            for turns in 0..<30 {
                let cancelled = Task { try await llama.answer(after: instructions, to: long, grammar: grammar, sampling: sampling, limit: 60) }
                for _ in 0..<turns * 20 { await Task.yield() }
                cancelled.cancel()
                _ = try? await cancelled.value
                let next = try await llama.answer(after: instructions, to: short, grammar: grammar, sampling: sampling, limit: 60)
                #expect(next == expected)
            }
        }
    }

    /// The library takes the grammar that is made for each format.
    @Test func theGrammarOfEveryFormat() async throws {
        try await withModel { llama in
            for format in SummaryFormat.allCases {
                let form = PieceForm(format)
                let answer = try await llama.answer(to: [.text("a")], grammar: DownloadedSummaryModel.grammar(form), sampling: sampling, limit: 60)
                #expect(answer.text.hasPrefix("{\"\(form.lists[0].name)\":"), "\(format)")
            }
        }
    }

    @Test func whatCannotBeAnswered() async throws {
        try await withModel(contextTokens: 256) { llama in
            await #expect(throws: LlamaError.badGrammar) { try await llama.answer(to: [.text("a")], grammar: "root ::= (", sampling: sampling, limit: 4) }
            await #expect(throws: LlamaError.tooLong) {
                try await llama.answer(to: [.text(String(repeating: "ab", count: 250))], grammar: "root ::= \"a\"", sampling: sampling, limit: 40)
            }
            // It goes on after either.
            let next = try await llama.answer(to: [.text("a")], grammar: "root ::= \"b\"", sampling: sampling, limit: 4)
            #expect(next.text == "b")
        }
    }

    /// As when iOS stops the graphics chip: the library says it only in its log. Here another file
    /// that is no model makes it report an error while a text is being written.
    @Test(.timeLimit(.minutes(1))) func anErrorThatOnlyTheLogTellsEndsTheAnswer() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "no-model-\(UUID().uuidString).gguf")
        try Data("no model".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await withModel { llama in
            let noise = Task {
                let other = Llama()
                while !Task.isCancelled { try? await other.load(file, contextTokens: 512) }
            }
            defer { noise.cancel() }
            var ended: LlamaError?
            while ended == nil, !Task.isCancelled {
                do throws(any Error) {
                    _ = try await llama.answer(to: [.text("a")], grammar: "root ::= [ab]{500}", sampling: sampling, limit: 600)
                } catch { ended = error as? LlamaError }
            }
            #expect(ended == .stopped)
            noise.cancel()
            await noise.value
            let next = try await llama.answer(to: [.text("a")], grammar: "root ::= \"b\"", sampling: sampling, limit: 4)
            #expect(next.text == "b")
        }
    }
#endif
}
