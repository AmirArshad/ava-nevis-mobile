import Foundation
import Testing
@testable import AVCore

@Suite struct CoreTypesTests {
    @Test func timestampsMatchTheDesktopFormat() {
        #expect(formatTranscriptTimestamp(0) == "00:00")
        #expect(formatTranscriptTimestamp(59.9) == "00:59")
        #expect(formatTranscriptTimestamp(61) == "01:01")
        #expect(formatTranscriptTimestamp(3600) == "01:00:00")
        #expect(formatTranscriptTimestamp(-4) == "00:00")
        #expect(formatTranscriptTimestamp(.nan) == "00:00")
    }

    @Test func identifiersEncodeAsPlainStrings() throws {
        let data = try JSONEncoder().encode([RecordingID("20261225_101500")])
        #expect(String(decoding: data, as: UTF8.self) == "[\"20261225_101500\"]")
        #expect(try JSONDecoder().decode([RecordingID].self, from: data) == [RecordingID("20261225_101500")])
    }

    @Test func captureFormatIs48kMono() {
        #expect(PCMFormat.capture.sampleRate == 48_000)
        #expect(PCMFormat.capture.channels == 1)
        #expect(PCMFormat.capture.bytesPerFrame == 2)
        #expect(PCMFormat.capture.frames(in: 1.5) == 72_000)
        #expect(PCMFormat.capture.duration(ofFrames: 24_000) == 0.5)
    }

    @Test func onlyAnUnsupportedFullSyncFallsBack() throws {
        for code in [ENOTSUP, ENOTTY, EINVAL] {
            var plain = 0
            try DurableFile.sync(path: "f", full: { code }, plain: { plain += 1; return 0 })
            #expect(plain == 1)
            #expect(throws: DurableFile.Failure.sync(path: "f", errno: EIO)) {
                try DurableFile.sync(path: "f", full: { code }, plain: { EIO })
            }
        }
        for code in [EIO, ENOSPC, EBADF, ENXIO] {
            var plain = 0
            #expect(throws: DurableFile.Failure.sync(path: "f", errno: code)) {
                try DurableFile.sync(path: "f", full: { code }, plain: { plain += 1; return 0 })
            }
            #expect(plain == 0)
        }
        var answers = [EINTR, 0]
        try DurableFile.sync(path: "f", full: { answers.removeFirst() }, plain: { EIO })
        #expect(answers.isEmpty)
    }

    @Test func directoriesAreMadeWithTheirParents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("avcore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent("a/b", isDirectory: true)
        try DurableFile.createDirectory(deep)
        try DurableFile.createDirectory(deep)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: deep.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: DurableFile.Failure.makeDirectory(path: "file", errno: ENOTDIR)) { try DurableFile.createDirectory(file) }
    }

    @Test func atomicWriteReplacesTheWholeFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("avcore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("state.json")
        try DurableFile.writeAtomically(Data("first".utf8), to: file)
        try DurableFile.writeAtomically(Data("second".utf8), to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "second")
        // No temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["state.json"])
    }

    @Test func onlyItsOwnTemporaryFilesAreRecognised() {
        let id = UUID().uuidString
        #expect(DurableFile.target(ofTemporary: ".state.json.tmp-\(id)") == "state.json")
        for name in ["state.json.tmp-\(id)", ".state.json", ".state.json.tmp-", ".state.json.tmp-\(id.lowercased())", ".tmp-\(id)", ".state.json.tmp-\(id)a", ""] {
            #expect(DurableFile.target(ofTemporary: name) == nil, "\(name)")
        }
    }

    /// `write(2)` may take part of the data, may be interrupted, and on a broken volume
    /// may take nothing without an error. The last must not be repeated for ever.
    @Test func aWriteThatTakesNothingIsAnError() throws {
        let data = Data("some bytes".utf8)
        var calls = 0
        #expect(throws: CocoaError.self) {
            try DurableFile.writeAll(data, path: "f") { rest in
                calls += 1
                // Lets a loop that goes on come to an end.
                return calls > 5 ? rest.count : 0
            }
        }
        #expect(calls == 1)

        var taken = Data()
        var interruptions = 1
        try DurableFile.writeAll(data, path: "f") { rest in
            if interruptions > 0 { interruptions -= 1; errno = EINTR; return -1 }
            taken += rest.prefix(3)
            return min(3, rest.count)
        }
        #expect(taken == data)
    }

    @Test func aBroadcasterDeliversToEverySubscriber() async {
        let broadcaster = Broadcaster<Int>()
        let first = broadcaster.stream(initial: 0)
        let second = broadcaster.stream()
        broadcaster.send(1)
        broadcaster.finish()
        var a: [Int] = []
        for await value in first { a.append(value) }
        var b: [Int] = []
        for await value in second { b.append(value) }
        #expect(a == [0, 1])
        #expect(b == [1])
    }
}
