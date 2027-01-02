import CTinyASR
import Dispatch
import Foundation
import Synchronization

/// A word as the library gives it, with its punctuation.
public struct TinyASRWord: Hashable, Codable, Sendable {
    public var text: String
    /// Seconds from the start of the sound.
    public var start: Double
    public var end: Double
    /// Written without a space before it.
    public var isJoined: Bool

    public init(text: String, start: Double, end: Double, isJoined: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.isJoined = isJoined
    }

    private enum CodingKeys: String, CodingKey { case text, start, end, isJoined = "join" }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decode(String.self, forKey: .text)
        start = try values.decode(Double.self, forKey: .start)
        end = try values.decode(Double.self, forKey: .end)
        // The library leaves it out when it is false.
        isJoined = try values.decodeIfPresent(Bool.self, forKey: .isJoined) ?? false
    }
}

public enum TinyASRError: Error, Hashable, Sendable {
    /// With the library's own reason.
    case notLoaded(String)
    case refused(String)
}

/// One model in memory, and one piece of sound at a time.
///
/// The work runs on a queue of its own with a high priority, also for a caller with a
/// low one: a call keeps its thread for as long as it calculates, and at a low priority
/// the system may give it the slow cores. The model leaves memory with this object.
public final class TinyASR: Sendable {
    /// The library allows one call at a time. Only `queue` uses it.
    private struct Model: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    private static let sampleRate = 16_000
    /// Greedy search. The library's default of 4 gets 0.4 to 0.6 % more of the words right, but it
    /// lost whole sentences more often: in 13 of 1070 clips, against 5.
    public static let beam: UInt32 = 1
    private let queue: DispatchQueue
    private let model: Model
    /// The languages of the model file, by its own codes.
    public let languages: [String]

    /// Reads both files into memory. They can go afterwards.
    public static func load(model: URL, voiceActivity: URL) async throws -> TinyASR {
        let queue = DispatchQueue(label: "TinyASRKit", qos: .userInitiated)
        return try await run(on: queue) { _ in try TinyASR(model, voiceActivity, queue: queue) }
    }

    private init(_ file: URL, _ voiceActivity: URL, queue: DispatchQueue) throws {
        var reason = Reason()
        guard let pointer = reason.fill({
            tinyasr_load_file(file.path(percentEncoded: false), voiceActivity.path(percentEncoded: false), $0, $1)
        }) else { throw TinyASRError.notLoaded(reason.text) }
        tinyasr_set_threads(pointer, UInt32(Self.fastCores))
        self.queue = queue
        model = Model(pointer: pointer)
        languages = (0..<tinyasr_lang_count(pointer)).compactMap { tinyasr_lang(pointer, $0).map { String(cString: $0) } }
    }

    deinit { tinyasr_free(model.pointer) }

    /// The words in `samples`: 16 kHz, one channel, -1...1. Ends soon after its task is cancelled.
    ///
    /// - Parameter language: one of `languages`. The library never guesses one.
    public func words(in samples: [Float], language: String) async throws -> [TinyASRWord] {
        try await Self.run(on: queue) { [self] isCancelled in
            var reason = Reason()
            guard let file = reason.fill({ tinyasr_file_new(model.pointer, language, Self.beam, $0, $1) }) else {
                throw TinyASRError.refused(reason.text)
            }
            defer { tinyasr_file_free(file) }
            var words: [TinyASRWord] = []
            func take() throws {
                while let json = tinyasr_file_next(file) {
                    if isCancelled() { throw CancellationError() }
                    let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: json), count: strlen(json), deallocator: .none)
                    words += try JSONDecoder().decode([TinyASRWord].self, from: data)
                }
            }
            try samples.withUnsafeBufferPointer { buffer in
                try Self.feed(buffer.count, isCancelled: { isCancelled() }) { position, count in
                    tinyasr_file_push(file, buffer.baseAddress! + position, count)
                    try take()
                } finish: {
                    tinyasr_file_finish(file)
                    try take()
                }
            }
            return words
        }
    }

    /// Gives `count` samples a second at a time: the library then holds little, and a cancelled call ends
    /// soon. At the end it works through what it still holds, which nothing stops: not begun after a cancel.
    static func feed(
        _ count: Int, isCancelled: () -> Bool, push: (_ position: Int, _ count: Int) throws -> Void, finish: () throws -> Void
    ) throws {
        var position = 0
        while position < count {
            if isCancelled() { throw CancellationError() }
            let length = min(sampleRate, count - position)
            try push(position, length)
            position += length
        }
        if isCancelled() { throw CancellationError() }
        try finish()
    }

    /// Where the library says why it did not do something.
    private struct Reason {
        private var bytes = [CChar](repeating: 0, count: 512)

        mutating func fill(_ call: (UnsafeMutablePointer<CChar>, Int) -> OpaquePointer?) -> OpaquePointer? {
            bytes.withUnsafeMutableBufferPointer { call($0.baseAddress!, $0.count) }
        }

        var text: String { String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) }
    }

    /// The library's advice for Apple's processors: only the fast cores, because each step
    /// waits for its slowest part. Its makers measured no gain above four.
    static let fastCores: Int = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return 1 }
        return min(Int(count), 4)
    }()

    /// `enforceQoS`: otherwise the work would take over the low priority of whoever asks.
    static func run<Value: Sendable>(
        on queue: DispatchQueue, _ work: @escaping @Sendable (_ isCancelled: () -> Bool) throws -> Value
    ) async throws -> Value {
        let cancelled = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async(qos: .userInitiated, flags: .enforceQoS) {
                    continuation.resume(with: Result {
                        if cancelled.isSet { throw CancellationError() }
                        return try work { cancelled.isSet }
                    })
                }
            }
        } onCancel: { cancelled.set() }
    }

    private final class Flag: Sendable {
        private let value = Atomic(false)
        var isSet: Bool { value.load(ordering: .relaxed) }
        func set() { value.store(true, ordering: .relaxed) }
    }
}
