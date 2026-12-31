import AVCore
import AVEncoding
@testable import AVImport
import Foundation
import Testing

/// Where the time of an import goes, for the files that `AVANEVIS_PERF_FILES` names, with
/// colons between them. Only a release build says anything, and nothing about a phone:
///
///     AVANEVIS_PERF=1 AVANEVIS_PERF_FILES=/a/long.m4a swift test -c release --disable-keychain \
///         -Xswiftc -enable-testing --filter ImportPerformance
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_PERF"] != nil))
struct ImportPerformance {
    private static let files = (ProcessInfo.processInfo.environment["AVANEVIS_PERF_FILES"] ?? "")
        .split(separator: ":").map { URL(fileURLWithPath: String($0)) }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func measure(_ name: String, runs: Int = 3, _ work: () async throws -> Void) async throws {
        var lines: [String] = []
        for _ in 0..<runs {
            let before = processorSeconds()
            let wall = try await ContinuousClock().measure { try await work() }
            lines.append(String(format: "%.3f s (processor %.3f s)", wall / .seconds(1), processorSeconds() - before))
        }
        print("PERF \(name): \(lines.joined(separator: ", "))")
    }

    @Test(arguments: files) func anImport(of file: URL) async throws {
        let name = file.lastPathComponent
        let opened = try await OpenedSound.open(file, decoder: AudioFileDecoder())
        try await Self.measure("\(name), read and mixed") {
            let source = try opened.start()
            defer { source.close() }
            while try autoreleasepool(invoking: { try source.next() }) != nil {}
        }
        let source = try opened.start()
        var pieces: [[Int16]] = []
        while let piece = try source.next() { pieces.append(piece) }
        source.close()
        let app = try TestApp()
        try await Self.measure("\(name), encoded") {
            let encoder = try OpusFileEncoderFactory().makeEncoder(at: app.picked("\(UUID().uuidString).opus"), format: .capture)
            for piece in pieces { try piece.withUnsafeBufferPointer { try encoder.append($0) } }
            _ = try encoder.finish()
        }
        pieces = []
        try await Self.measure("\(name), whole import") { _ = try await app.run(file) }
    }

    @Test func theDigestOfALongRecording() async throws {
        let app = try TestApp()
        let file = try app.pick(Data((0..<75 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }), as: "long.opus")
        try await Self.measure("SHA-256 of 75 MB", runs: 7) { _ = try DurableFile.sha256(of: file) }
    }
}
