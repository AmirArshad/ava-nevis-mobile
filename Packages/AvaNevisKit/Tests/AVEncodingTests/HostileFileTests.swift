import AVCore
import Foundation
import Testing
@testable import AVEncoding

/// Files made to break the reader. Audio can come from outside the app, so no
/// size, count or rate in a file may be believed.
@Suite struct HostileFileTests {
    let folder = try! TemporaryFolder()

    // MARK: Ogg Opus

    /// A few seconds that claim to end at `granule`. On a file of one page the
    /// stamp would only move the start.
    private func opus(endingAt granule: Int64) throws -> URL {
        let url = folder.file("a.opus")
        try encode(Signal.sine(440, frames: 200_000), to: url)
        var ogg = try OggFile(try Data(contentsOf: url))
        ogg.pages[ogg.pages.count - 1].granule = granule
        let forged = folder.file("forged.opus")
        try ogg.data.write(to: forged)
        return forged
    }

    @Test(arguments: [
        0x7FFF_FFFF_FFFF_0000, // Overflows as soon as it is multiplied.
        Int64.max / 16_000, // Fits until it is counted in bytes.
        48_000 * 86_400 * 365, // A year, which would fill the disk on export.
    ] as [Int64])
    func opusLengthThatTheFileCannotHoldIsRefused(granule: Int64) throws {
        let url = try opus(endingAt: granule)
        #expect(throws: AudioFileError.damaged(name: "forged.opus", detail: "it claims to be longer than it can be")) {
            try AudioFileDecoder().openReader(for: url)
        }
        #expect(throws: AudioFileError.self) { try AudioFileInfo(probing: url) }
    }

    @Test func exportOfAForgedLengthLeavesNothing() async throws {
        let url = try opus(endingAt: 0x7FFF_FFFF_FFFF_0000)
        for format in AudioExporter.Format.allCases {
            await #expect(throws: AudioFileError.self) {
                try await AudioExporter().export(url, to: folder.file("out"), as: format)
            }
        }
        #expect(try folder.names == ["a.opus", "forged.opus"])
    }

    @Test func opusLengthLimitFollowsTheSizeUpToAWeek() {
        #expect(OpusFileReader.maxFrames(inFileOf: -1) == 0)
        #expect(OpusFileReader.maxFrames(inFileOf: 1_000) == 500 * 5_760)
        #expect(OpusFileReader.maxFrames(inFileOf: .max) == 7 * 86_400 * 48_000)
    }

    @Test func forgedPositionInsideTheFileDoesNotAddAudio() throws {
        let url = folder.file("a.opus")
        try encode(Signal.sine(440, frames: 480_000), to: url)
        var ogg = try OggFile(try Data(contentsOf: url))
        ogg.pages[5].granule = 0x7FFF_FFFF_FFFF_0000
        try ogg.data.write(to: url)
        #expect(try decode(url).count == 480_000)
    }

    /// The shortest packet there is, one byte for 120 ms of silence.
    @Test func smallestPossiblePacketsAreNotTakenForAForgery() throws {
        let url = folder.file("a.opus")
        try encode(Signal.silence(frames: 960), to: url)
        var ogg = try OggFile(try Data(contentsOf: url))
        let serial = ogg.pages[0].serial
        ogg.pages.removeLast(ogg.pages.count - 2)
        let pages = 40
        for page in 1...pages {
            // Two frames of 60 ms without data.
            let packets = [UInt8](repeating: 3 << 3 | 1, count: 255)
            ogg.pages.append(OggFile.Page(
                flags: page == pages ? 4 : 0, granule: Int64(page) * 255 * 5_760, serial: serial, sequence: UInt32(page + 1),
                lacing: [UInt8](repeating: 1, count: 255), body: packets
            ))
        }
        try ogg.data.write(to: url)
        let reader = try AudioFileDecoder().openReader(for: url)
        #expect(reader.frameCount == Int64(pages) * 255 * 5_760 - 312)
        #expect(try reader.read(maxFrames: 48_000).count == 48_000)
    }

    @Test func oneReadIsBoundedWhateverIsAskedFor() throws {
        let opus = folder.file("a.opus"), wav = folder.file("a.wav")
        let frames = 1_500_000
        try encode(Signal.silence(frames: frames), to: opus)
        try wavFile(data: Data(count: frames * 2)).write(to: wav)
        for url in [opus, wav] {
            let reader = try AudioFileDecoder().openReader(for: url)
            let first = try reader.read(maxFrames: .max).count
            #expect(first > 0 && first <= 1 << 20)
            #expect(try first + readAll(reader, chunk: .max).count == frames)
        }
    }

    // MARK: WAV

    private func littleEndian<Integer: FixedWidthInteger>(_ value: Integer) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    /// The end of the GUID that marks plain PCM in the extensible format.
    private static let pcmGUID: [UInt8] = [1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71]

    private func wavFile(
        rate: UInt32 = 48_000, channels: UInt16 = 1, guid: [UInt8]? = nil, chunksBeforeData: Data = Data(), data: Data
    ) -> Data {
        var format = littleEndian(UInt16(guid == nil ? 1 : 0xFFFE)) + littleEndian(channels) + littleEndian(rate)
        format += littleEndian(rate &* UInt32(channels) &* 2) + littleEndian(channels * 2) + littleEndian(UInt16(16))
        if let guid { format += littleEndian(UInt16(22)) + littleEndian(UInt16(16)) + littleEndian(UInt32(4)) + Data(guid) }
        return Data("RIFF".utf8) + littleEndian(UInt32.max) + Data("WAVEfmt ".utf8) + littleEndian(UInt32(format.count)) + format
            + chunksBeforeData + Data("data".utf8) + littleEndian(UInt32(data.count)) + data
    }

    @Test(arguments: [0, 1, 999, 384_001, 1_500_000_000, .max] as [UInt32])
    func impossibleSampleRateIsRefused(rate: UInt32) throws {
        let url = folder.file("a.wav")
        try wavFile(rate: rate, channels: 2, data: Data(count: 400)).write(to: url)
        #expect(throws: AudioFileError.self) { try AudioFileDecoder().openReader(for: url) }
    }

    @Test(arguments: [8_000, 192_000, 384_000] as [UInt32])
    func unusualSampleRateIsRead(rate: UInt32) throws {
        let url = folder.file("a.wav")
        try wavFile(rate: rate, channels: 2, data: Data(count: 400)).write(to: url)
        #expect(try AudioFileDecoder().openReader(for: url).frameCount == 100)
    }

    @Test func extensibleFormatIsReadOnlyWhenItIsPCM() throws {
        let url = folder.file("a.wav")
        try wavFile(guid: Self.pcmGUID, data: Data(count: 400)).write(to: url)
        #expect(try decode(url).count == 200)
        var other = Self.pcmGUID
        other[15] = 0
        for guid in [other, Array(Self.pcmGUID.prefix(2))] {
            try wavFile(guid: guid, data: Data(count: 400)).write(to: url)
            #expect(throws: AudioFileError.self) { try decode(url) }
        }
    }

    @Test func endlessEmptyChunksAreRefused() throws {
        let url = folder.file("a.wav")
        let empty = Data("JUNK".utf8) + Data(count: 4)
        try wavFile(chunksBeforeData: Data(repeatElement(empty, count: 50).joined()), data: Data(count: 400)).write(to: url)
        #expect(try decode(url).count == 200)
        try wavFile(chunksBeforeData: Data(repeatElement(empty, count: 5_000).joined()), data: Data(count: 400)).write(to: url)
        #expect(throws: AudioFileError.self) { try decode(url) }
    }

    @Test(arguments: [
        (48_000, 2, Int64.max), (48_000, 2, .min), (48_000, 2, -9), (48_000, 1, -1),
        (1_500_000_000, 2, 1), (.max, 2, 1), (-1, 1, 1), (48_000, 70_000, 1), (48_000, -1, 1), (48_000, .max, 1),
    ] as [(Int, Int, Int64)])
    func headerThatCannotBeWrittenIsAnError(rate: Int, channels: Int, frames: Int64) {
        #expect(throws: AudioFileError.self) {
            try WAVHeader.make(format: PCMFormat(sampleRate: rate, channels: channels), frames: frames)
        }
    }

    // MARK: M4A

    @Test(arguments: [
        (.nan, 1, 1), (.infinity, 1, 1), (1e300, 1, 1), (0, 1, 1), (-48_000, 1, 1), (48_000, 0, 1), (48_000, 1, -1),
    ] as [(Double, UInt32, Int64)])
    func impossibleM4AHeaderIsRefused(rate: Double, channels: UInt32, frames: Int64) {
        #expect(throws: AudioFileError.damaged(name: "a.m4a", detail: "the M4A header is invalid")) {
            try AudioFileInfo(m4a: "a.m4a", sampleRate: rate, channels: channels, frameCount: frames)
        }
    }
}
