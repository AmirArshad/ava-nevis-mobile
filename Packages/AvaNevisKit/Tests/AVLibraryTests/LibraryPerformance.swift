import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// Times of a large library. They say something about the machine they ran on and nothing
/// about a phone. Skipped unless asked for, and only a release build is worth reading:
///
///     AVANEVIS_PERF=1 swift test -c release --package-path Packages/AvaNevisKit \
///         --disable-keychain --filter LibraryPerformance
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_PERF"] != nil))
struct LibraryPerformance {
    private static let words = """
        roadmap budget meeting quarter onboarding checklist customer launch review design engine transcript recording \
        schedule friday monday number question answer follow team project decision risk owner detail change result plan
        """.split(separator: " ").map(String.init)

    private static func text(_ seed: Int, wordCount: Int) -> [TranscriptSegment] {
        (0..<wordCount / 20).map { line in
            let words = (0..<20).map { Self.words[(seed &* 31 &+ line &* 17 &+ $0 &* ($0 &+ 7)) % Self.words.count] + ($0 == 7 ? "\((seed + line) % 97)" : "") }
            return TranscriptSegment(start: Double(line) * 7, end: Double(line) * 7 + 6.5, text: words.joined(separator: " "))
        }
    }

    /// 499 recordings with 600 words and one with 30,000. `failed` of them, the longest
    /// first, had a new transcription that failed and still have the older transcript.
    private static func library(failed: Int = 0, deleted: Int = 0) async throws -> TestLibrary {
        let files = try TestLibrary()
        let mapping = RecordMapping(naming: DesktopNaming(timeZone: { TestLibrary.zone }))
        var rows: [JSONObject] = []
        for index in 0..<500 + deleted {
            let start = TestLibrary.clock - Double(index) * 3_600
            let id = mapping.naming.baseID(for: start), stem = "meeting_\(id)", attempt = UUID().uuidString.lowercased()
            let capture = FinishedCapture(
                sessionID: CaptureSessionID(rawValue: "session-\(index)"), audioFile: files["\(stem).opus"], startedAt: start, duration: 1_800,
                audioOnly: false, endReason: .interruptionNotResumed, gaps: [], markers: [], input: nil, transcription: nil
            )
            var saved = transcript([])
            saved.segments = text(index, wordCount: index == 0 ? 30_000 : 600)
            let markdown = TranscriptMarkdown.build(
                audioFileName: "\(stem).opus", datedAt: "2026-12-25 15:30:00", duration: 1_800, languageLabel: "English",
                engineLabel: "Parakeet v3", segments: saved.segments
            )
            let hash = TextRules.transcriptHash(markdown)
            let names = (RecordMapping.transcriptName(audioName: "\(stem).opus", attemptID: attempt), RecordMapping.captionsName(audioName: "\(stem).opus", attemptID: attempt))
            try files.write("OggS", to: "\(stem).opus")
            try files.write(markdown, to: names.0)
            try CaptionSidecar(sourceTranscriptHash: hash, engine: "parakeet", segments: saved.segments, duration: 1_800).serialized().write(to: files[names.1])
            var row = mapping.row(for: capture, id: id, audioPath: files["\(stem).opus"].path, notePath: files["\(stem).md"].path)
            mapping.markCompleted(&row, transcript: saved, attemptID: attempt, transcriptPath: files[names.0].path, captionsPath: files[names.1].path, transcriptHash: hash)
            if index < failed { RecordMapping.markFailed(&row, code: "ENGINE", message: "It failed.") }
            rows.append(row)
        }
        try LibraryContents.serialize(rows).write(to: files["meetings.json"])
        let library = files.open()
        for row in rows.suffix(deleted) { try await library.delete(RecordingID(RecordMapping.id(row))) }
        return files
    }

    private static func milliseconds(_ duration: Duration) -> Double { duration / .milliseconds(1) }

    private static func report(_ name: String, _ times: [Double]) {
        let sorted = times.sorted()
        func text(_ value: Double) -> String { String(format: "%.2f", value) }
        print("PERF \(name): median \(text(sorted[sorted.count / 2])) ms, fastest \(text(sorted[0])) ms, slowest \(text(sorted[sorted.count - 1])) ms, \(sorted.count) runs")
    }

    private static func measure(_ name: String, runs: Int = 12, _ work: () async throws -> Void) async throws {
        try await work()
        var times: [Double] = []
        for _ in 0..<runs { times.append(milliseconds(try await ContinuousClock().measure { try await work() })) }
        report(name, times)
    }

    @Test(arguments: [0, 50]) func list(failed: Int) async throws {
        let files = try await Self.library(failed: failed)
        let library = files.open()
        #expect(try await library.recordings().count == 500)
        try await Self.measure("recordings(), \(failed) of 500 failed with an older transcript") { _ = try await library.recordings() }
    }

    @Test func recentlyDeleted() async throws {
        let files = try await Self.library(deleted: 20)
        let library = files.open()
        #expect(try await library.recentlyDeleted().count == 20)
        try await Self.measure("recentlyDeleted()") { _ = try await library.recentlyDeleted() }
        try await Self.measure("the four answers one by one") {
            _ = try await library.recentlyDeleted()
            _ = try await library.recentlyDeletedUnreadableCount()
            _ = try await library.unreadableRecentlyDeleted()
            _ = try await library.recentlyDeletedByteCount()
        }
        try await Self.measure("recentlyDeletedSummary()") { _ = try await library.recentlyDeletedSummary() }
    }

    @Test func oneRecordingOfACapture() async throws {
        let files = try await Self.library(failed: 50)
        let library = files.open()
        try await Self.measure("recordings(), to find one") { _ = try await library.recordings().first { $0.duration == 1 } }
        try await Self.measure("recording(savedFrom:), the last row") { _ = try await library.recording(savedFrom: CaptureSessionID(rawValue: "session-499")) }
    }

    /// The first search, and how long another call has to wait while it runs.
    @Test func search() async throws {
        let files = try await Self.library()
        var cold: [Double] = [], processor: [Double] = [], waits: [Double] = []
        for _ in 0..<5 {
            try? FileManager.default.removeItem(at: files.directories.search)
            let library = files.open()
            let id = try #require(await library.recordings().first).id
            let search = Task { () throws -> Double in
                Self.milliseconds(try await ContinuousClock().measure { _ = try await library.search("roadmap") })
            }
            let other = Task { () throws -> Double in
                var longest = 0.0
                while !Task.isCancelled {
                    longest = max(longest, Self.milliseconds(try await ContinuousClock().measure { _ = try await library.recording(id) }))
                    try? await Task.sleep(for: .milliseconds(1))
                }
                return longest
            }
            let before = clock()
            cold.append(try await search.value)
            processor.append(Double(clock() - before) * 1_000 / Double(CLOCKS_PER_SEC))
            other.cancel()
            waits.append(try await other.value)
        }
        Self.report("search(), cold index", cold)
        // Other work on the machine changes this one least.
        Self.report("processor time of it", processor)
        Self.report("longest wait of recording(_:) during it", waits)

        let library = files.open()
        #expect(try await library.search("roadmap").hits.count >= 1_000)
        try await Self.measure("search(), warm index, rare word") { _ = try await library.search("budget96").hits }
        try await Self.measure("search(), warm index, common word") { _ = try await library.search("roadmap") }
        try await Self.measure("search(), warm index, two letters") { _ = try await library.search("ro").hits }
    }
}
