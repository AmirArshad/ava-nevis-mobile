import AVCore
import Accelerate
import Foundation
@testable import AVEncoding

/// A folder that is gone when the test is.
final class TemporaryFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("avencoding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() } }
}

/// Synthetic audio, the same on every run.
enum Signal {
    /// A sine from 100 Hz to `top` Hz, at half of full scale.
    static func sweep(frames: Int, top: Double = 8_000, phase: Double = 0) -> [Int16] {
        let seconds = Double(frames) / 48_000
        return (0..<frames).map { frame in
            let t = Double(frame) / 48_000
            let angle = 2 * Double.pi * (100 * t + (top - 100) * t * t / (2 * seconds)) + phase
            return Int16(16_000 * sin(angle))
        }
    }

    static func sine(_ frequency: Double, frames: Int, sampleRate: Double = 48_000) -> [Int16] {
        (0..<frames).map { Int16(16_000 * sin(2 * .pi * frequency * Double($0) / sampleRate)) }
    }

    static func silence(frames: Int) -> [Int16] { [Int16](repeating: 0, count: frames) }

    static func noise(frames: Int, seed: UInt32 = 1) -> [Int16] {
        var state = seed
        return (0..<frames).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int16(truncatingIfNeeded: Int32(bitPattern: state) >> 18)
        }
    }

    static func interleave(_ left: [Int16], _ right: [Int16]) -> [Int16] {
        zip(left, right).flatMap { [$0, $1] }
    }

    static func channel(_ index: Int, of samples: [Int16], channels: Int = 2) -> [Int16] {
        stride(from: index, to: samples.count, by: channels).map { samples[$0] }
    }
}

/// 1 for the same signal, 0 for unrelated ones.
func correlation(_ a: some Collection<Int16>, _ b: some Collection<Int16>) -> Double {
    correlation(a.map(Float.init), b.map(Float.init))
}

func correlation(_ a: [Float], _ b: [Float]) -> Double {
    precondition(a.count == b.count)
    let x = a.map(Double.init), y = b.map(Double.init)
    return vDSP.dot(x, y) / (vDSP.sumOfSquares(x) * vDSP.sumOfSquares(y)).squareRoot()
}

func rms(_ samples: some Collection<Int16>) -> Double {
    vDSP.rootMeanSquare(samples.map(Double.init))
}

/// Encodes `samples` in pieces of `chunk` frames.
@discardableResult
func encode(
    _ samples: [Int16],
    to url: URL,
    channels: Int = 1,
    chunk: Int = .max,
    factory: OpusFileEncoderFactory = OpusFileEncoderFactory()
) throws -> EncodedAudioFile {
    let encoder = try factory.makeEncoder(at: url, format: PCMFormat(sampleRate: 48_000, channels: channels))
    try samples.withUnsafeBufferPointer { all in
        let size = chunk == .max ? max(all.count, 1) : chunk * channels
        for start in stride(from: 0, to: all.count, by: size) {
            try encoder.append(UnsafeBufferPointer(rebasing: all[start..<min(start + size, all.count)]))
        }
    }
    return try encoder.finish()
}

/// Reads to the end in pieces of `chunk` frames.
func readAll(_ reader: any AudioFileReader, chunk: Int = 48_000) throws -> [Int16] {
    var all: [Int16] = []
    while true {
        let samples = try reader.read(maxFrames: chunk)
        if samples.isEmpty { return all }
        all += samples
    }
}

func decode(_ url: URL, chunk: Int = 48_000) throws -> [Int16] {
    let reader = try AudioFileDecoder().openReader(for: url)
    defer { reader.close() }
    return try readAll(reader, chunk: chunk)
}
