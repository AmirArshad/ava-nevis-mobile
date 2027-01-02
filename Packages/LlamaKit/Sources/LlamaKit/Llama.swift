import Foundation
import llama
import Synchronization

/// A part of what the model reads.
public enum LlamaPart: Hashable, Sendable {
    /// A mark of the model's own chat form, such as the beginning of a turn.
    case mark(String)
    /// Never becomes a mark, whatever stands in it.
    case text(String)
}

/// How the next word is chosen.
public struct LlamaSampling: Hashable, Sendable {
    public var temperature: Float
    public var topP: Float
    public var topK: Int32
    public var seed: UInt32

    public init(temperature: Float, topP: Float, topK: Int32, seed: UInt32 = 1) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.seed = seed
    }
}

public struct LlamaAnswer: Hashable, Sendable {
    public var text: String
    /// The model came to an end by itself, before the limit.
    public var isWhole: Bool

    public init(text: String, isWhole: Bool) {
        self.text = text
        self.isWhole = isWhole
    }
}

public enum LlamaError: Error, Hashable, Sendable {
    /// The file is no model for this library, or there is not enough memory for it.
    case notLoaded
    /// The text and the room for the answer do not fit.
    case tooLong
    /// The library or the graphics chip stopped, for example because the app left the screen.
    case stopped
    case badGrammar
}

/// One model from a GGUF file and one text at a time.
///
/// All of it runs on a queue of its own: a call blocks its thread for as long as the model works.
/// Every call ends soon after its task is cancelled, with `CancellationError`.
public actor Llama {
    private let queue = DispatchSerialQueue(label: "LlamaKit", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var loaded: Loaded?

    public init() {}

    public var isLoaded: Bool { loaded != nil }

    /// How many tokens the model has read since it was loaded, without those that it wrote itself.
    public var tokensRead: Int { loaded?.tokensRead ?? 0 }

    public func load(_ file: URL, contextTokens: Int) throws {
        try Task.checkCancellation()
        loaded = nil
        loaded = try Loaded(file, contextTokens: contextTokens)
    }

    /// The model is out of memory when this returns. The allocator and the graphics driver give the last
    /// of their pages, some hundred megabytes, back within seconds.
    public func unload() { loaded = nil }

    /// How many tokens each text has. Many texts in one call: each call waits for the queue.
    public func tokens(in texts: [String]) throws -> [Int] {
        guard let loaded else { throw LlamaError.notLoaded }
        var room: [llama_token] = []
        return try texts.map { text in
            try Task.checkCancellation()
            return loaded.tokens(text, areMarks: false, in: &room)
        }
    }

    /// - Parameters:
    ///   - instructions: What comes before `parts`. The next call with the same ones does not read them
    ///     again, and its answer is the same as if it had. They are kept until others come or the model
    ///     is unloaded, so nothing of a recording belongs here.
    ///   - grammar: In llama.cpp's own form (GBNF). It begins at `root`.
    public func answer(
        after instructions: [LlamaPart] = [], to parts: [LlamaPart], grammar: String, sampling: LlamaSampling, limit: Int
    ) throws -> LlamaAnswer {
        try Task.checkCancellation()
        guard let loaded else { throw LlamaError.notLoaded }
        func tokens(_ parts: [LlamaPart]) throws -> [llama_token] {
            try parts.flatMap { part in
                try Task.checkCancellation()
                return loaded.tokens([part])
            }
        }
        return try loaded.answer(after: tokens(instructions), to: tokens(parts), grammar: grammar, sampling: sampling, limit: limit)
    }
}

/// Counts what the library reports as an error. Its words are never kept or printed: they could
/// hold what somebody said.
private final class Reports: Sendable {
    static let errors = Reports()
    private let count = Mutex(0)

    var total: Int { count.withLock { $0 } }

    static func listen() {
        _ = once
    }

    private static let once: Void = {
        llama_log_set({ level, _, _ in
            if level == GGML_LOG_LEVEL_ERROR { Reports.errors.count.withLock { $0 += 1 } }
        }, nil)
        llama_backend_init()
    }()
}

/// What the library holds in memory for a model. Gone with this object.
private final class Loaded {
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocabulary: OpaquePointer
    private let batch: OpaquePointer
    private let contextTokens: Int
    /// The most tokens that are read in one go.
    private static let largestBatch = 512
    /// How many are read next. One go cannot be interrupted, so it has to be short on every
    /// device: a phone reads some hundred tokens a second, a Mac thousands.
    private var batchTokens = 32
    private static let longestBatch = Duration.milliseconds(400)
    /// The memory as it was right after the last instructions. Not all models can go back to that by
    /// themselves: some keep a running state, and some have forgotten the beginning of a longer text.
    private var kept: (beginning: ArraySlice<llama_token>, memory: [UInt8])?
    /// How many tokens of the instructions. Of a model that looks back through a window, the library
    /// gives only what the window still shows. After longer ones the copy would lack the beginning, the
    /// text would stand elsewhere in the memory, and the numbers would come out a little different.
    private let mostKept: Int
    private(set) var tokensRead = 0
    /// Every token of the vocabulary with its score, filled anew for each choice. Some megabytes:
    /// too much to ask for again for every word of an answer.
    private var candidates: [llama_token_data]

    init(_ file: URL, contextTokens: Int) throws {
        Reports.listen()
        var parameters = llama_model_default_params()
        // All layers on the graphics chip. The file is mapped, not copied.
        parameters.n_gpu_layers = -1
        parameters.load_mode = LLAMA_LOAD_MODE_MMAP
        // Called on this thread, so it sees the task it works for.
        parameters.progress_callback = { _, _ in !Task.isCancelled }
        guard let model = llama_model_load_from_file(file.path(percentEncoded: false), parameters) else {
            try Task.checkCancellation()
            throw LlamaError.notLoaded
        }
        guard !Task.isCancelled else {
            llama_model_free(model)
            throw CancellationError()
        }
        var options = llama_context_default_params()
        options.n_ctx = UInt32(contextTokens)
        options.n_batch = UInt32(Self.largestBatch)
        options.n_ubatch = UInt32(Self.largestBatch)
        options.n_seq_max = 1
        // The library's own number is 4. Its threads wait for each other without sleeping, so with more
        // of them than processors nearly all the time goes into waiting.
        let threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 1)))
        options.n_threads = threads
        options.n_threads_batch = threads
        options.no_perf = true
        // As llama.cpp's own server: Gemma only looks back 512 tokens in most layers.
        options.swa_full = false
        guard let context = llama_init_from_model(model, options) else {
            llama_model_free(model)
            throw LlamaError.notLoaded
        }
        guard let vocabulary = llama_model_get_vocab(model), let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            llama_model_free(model)
            throw LlamaError.notLoaded
        }
        self.model = model
        self.context = context
        self.vocabulary = vocabulary
        self.batch = batch
        self.contextTokens = contextTokens
        let window = Int(llama_model_n_swa(model))
        mostKept = window > 0 ? window : contextTokens
        candidates = [llama_token_data](repeating: llama_token_data(id: 0, logit: 0, p: 0), count: Int(llama_vocab_n_tokens(vocabulary)))
    }

    deinit {
        llama_synchronize(context)
        llama_batch_ext_free(batch)
        llama_free(context)
        llama_model_free(model)
    }

    // MARK: Reading

    func tokens(_ parts: [LlamaPart]) -> [llama_token] {
        parts.flatMap { part in
            let (text, areMarks) = switch part {
            case .mark(let text): (text, true)
            case .text(let text): (text, false)
            }
            var tokens: [llama_token] = []
            let count = self.tokens(text, areMarks: areMarks, in: &tokens)
            return tokens.prefix(count)
        }
    }

    /// Puts the tokens at the start of `tokens`, which grows when it has to, and returns how many they are.
    func tokens(_ text: String, areMarks: Bool, in tokens: inout [llama_token]) -> Int {
        var text = text
        return text.withUTF8 { bytes in
            guard let start = bytes.baseAddress, !bytes.isEmpty else { return 0 }
            return start.withMemoryRebound(to: CChar.self, capacity: bytes.count) { start in
                if tokens.count < bytes.count + 8 { tokens = [llama_token](repeating: 0, count: bytes.count + 8) }
                var found = llama_tokenize(vocabulary, start, Int32(bytes.count), &tokens, Int32(tokens.count), false, areMarks)
                if found < 0, found > -10_000_000 {
                    // It says how many it needs.
                    tokens = [llama_token](repeating: 0, count: Int(-found))
                    found = llama_tokenize(vocabulary, start, Int32(bytes.count), &tokens, Int32(tokens.count), false, areMarks)
                }
                return Int(max(0, found))
            }
        }
    }

    /// Waits for the graphics chip: work that was only handed over could not be interrupted.
    private func process(_ tokens: ArraySlice<llama_token>, at start: Int, needsChoice: Bool) throws {
        let errorsBefore = Reports.errors.total
        llama_batch_ext_clear(batch)
        var position = llama_pos(start)
        for (offset, token) in tokens.enumerated() {
            let index = llama_batch_ext_add_token(batch, 0, token)
            guard index >= 0, llama_batch_ext_set_pos(batch, index, &position) else { throw LlamaError.stopped }
            if needsChoice, offset == tokens.count - 1 { _ = llama_batch_ext_set_output_logits(batch, index, true) }
            position += 1
        }
        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw LlamaError.stopped }
        llama_synchronize(context)
        // When iOS stops the graphics chip, only the log says so at first, and the next word would
        // be chosen from whatever is in memory.
        guard Reports.errors.total == errorsBefore else { throw LlamaError.stopped }
    }

    /// Each token has the place that its index says.
    private func read(_ tokens: ArraySlice<llama_token>, needsChoice: Bool) throws {
        var position = tokens.startIndex
        while position < tokens.endIndex {
            try Task.checkCancellation()
            let end = min(position + batchTokens, tokens.endIndex)
            let began = ContinuousClock.now
            try process(tokens[position..<end], at: position, needsChoice: needsChoice && end == tokens.endIndex)
            let took = ContinuousClock.now - began
            if end - position == batchTokens {
                if took * 2 < Self.longestBatch { batchTokens = min(batchTokens * 2, Self.largestBatch) }
                if took > Self.longestBatch { batchTokens = max(batchTokens / 2, 16) }
            }
            tokensRead += end - position
            position = end
        }
    }

    /// Afterwards the memory holds this beginning and nothing of the last text.
    private func begin(with beginning: ArraySlice<llama_token>) throws {
        llama_memory_clear(llama_get_memory(context), true)
        if let kept, kept.beginning == beginning {
            if putBack(kept.memory) { return }
            // It may hold a part of them.
            llama_memory_clear(llama_get_memory(context), true)
        }
        // Never two of them in memory: one takes some ten megabytes.
        kept = nil
        guard !beginning.isEmpty else { return }
        try read(beginning, needsChoice: false)
        // By itself, so that the text is not kept with it.
        kept = copyOfMemory().map { (ArraySlice(Array(beginning)), $0) }
    }

    /// `nil` when the library cannot give it. The instructions are then read each time.
    private func copyOfMemory() -> [UInt8]? {
        let errorsBefore = Reports.errors.total
        let size = llama_state_seq_get_size(context, 0)
        guard size > 0 else { return nil }
        let copy = [UInt8](unsafeUninitializedCapacity: size) { $1 = llama_state_seq_get_data(context, $0.baseAddress, size, 0) }
        return copy.count == size && Reports.errors.total == errorsBefore ? copy : nil
    }

    private func putBack(_ copy: [UInt8]) -> Bool {
        let errorsBefore = Reports.errors.total
        return llama_state_seq_set_data(context, copy, copy.count, 0) == copy.count && Reports.errors.total == errorsBefore
    }

    // MARK: Answering

    func answer(
        after instructions: [llama_token], to prompt: [llama_token], grammar text: String, sampling: LlamaSampling, limit: Int
    ) throws -> LlamaAnswer {
        try Task.checkCancellation()
        guard !prompt.isEmpty, limit > 0, instructions.count + prompt.count + limit <= contextTokens else { throw LlamaError.tooLong }

        guard let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { throw LlamaError.stopped }
        defer { llama_sampler_free(chain) }
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(sampling.topK))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(sampling.topP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(sampling.temperature))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(sampling.seed))
        guard let grammar = llama_sampler_init_grammar(vocabulary, text, "root") else { throw LlamaError.badGrammar }
        defer { llama_sampler_free(grammar) }

        let whole = instructions + prompt
        let beginning = whole[..<min(instructions.count, mostKept)]
        try begin(with: beginning)
        try read(whole[beginning.endIndex...], needsChoice: true)
        var position = whole.count

        var bytes: [UInt8] = []
        var piece = [CChar](repeating: 0, count: 256)
        for _ in 0..<limit {
            try Task.checkCancellation()
            let token = try choose(chain, grammar)
            llama_sampler_accept(chain, token)
            llama_sampler_accept(grammar, token)
            if llama_vocab_is_eog(vocabulary, token) { return LlamaAnswer(text: String(decoding: bytes, as: UTF8.self), isWhole: true) }
            var length = llama_token_to_piece(vocabulary, token, &piece, Int32(piece.count), 0, false)
            if length < 0 {
                // It says how much room it needs. Without it the text would lack a part, and nobody would know.
                piece = [CChar](repeating: 0, count: Int(-length))
                length = llama_token_to_piece(vocabulary, token, &piece, Int32(piece.count), 0, false)
                guard length >= 0 else { throw LlamaError.stopped }
            }
            if length > 0 { bytes += piece.prefix(Int(length)).map(UInt8.init(bitPattern:)) }
            try process([token], at: position, needsChoice: true)
            position += 1
        }
        return LlamaAnswer(text: String(decoding: bytes, as: UTF8.self), isWhole: false)
    }

    /// As in llama.cpp's own tools: the choice is made first and the grammar looks at one token.
    /// Only when it says no does it go through all of them, which takes much longer.
    private func choose(_ chain: UnsafeMutablePointer<llama_sampler>, _ grammar: UnsafeMutablePointer<llama_sampler>) throws -> llama_token {
        guard let logits = llama_get_logits_ith(context, -1) else { throw LlamaError.stopped }
        return try candidates.withUnsafeMutableBufferPointer { all in
            let data = all.baseAddress, size = all.count
            // The library sorts them in place, so each use begins with all of them in their order.
            func fill() -> llama_token_data_array {
                for id in 0..<size { data?[id] = llama_token_data(id: llama_token(id), logit: logits[id], p: 0) }
                return llama_token_data_array(data: data, size: size, selected: -1, sorted: false)
            }
            func selected(_ candidates: llama_token_data_array) throws -> llama_token_data {
                guard candidates.selected >= 0, candidates.selected < candidates.size, let data = candidates.data else { throw LlamaError.stopped }
                return data[Int(candidates.selected)]
            }
            var list = fill()
            llama_sampler_apply(chain, &list)
            let token = try selected(list).id
            var one = llama_token_data(id: token, logit: 1, p: 0)
            let isAllowed = withUnsafeMutablePointer(to: &one) { pointer in
                var single = llama_token_data_array(data: pointer, size: 1, selected: -1, sorted: false)
                llama_sampler_apply(grammar, &single)
                return pointer.pointee.logit != -.infinity
            }
            if isAllowed { return token }
            list = fill()
            llama_sampler_apply(grammar, &list)
            llama_sampler_apply(chain, &list)
            let next = try selected(list)
            // The library ends the app when a grammar is given a token that it does not allow.
            guard next.logit != -.infinity else { throw LlamaError.stopped }
            return next.id
        }
    }
}
