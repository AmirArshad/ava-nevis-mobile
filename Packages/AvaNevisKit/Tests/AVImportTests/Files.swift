import AVCore
import AVFAudio
import Foundation

extension FixedWidthInteger {
    var big: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
    var little: Data { withUnsafeBytes(of: littleEndian) { Data($0) } }
}

/// Made-up sound, and files written byte by byte.
enum Made {
    static func tone(_ frequency: Double = 440, seconds: Double, rate: Int = 48_000, amplitude: Double = 0.5) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / Double(rate))) }
    }

    static func silence(seconds: Double, rate: Int = 48_000) -> [Float] { [Float](repeating: 0, count: Int(seconds * Double(rate))) }

    static func pcm(_ channels: [[Float]]) -> Data {
        var data = Data(capacity: channels[0].count * channels.count * 2)
        for frame in channels[0].indices { for channel in channels { data += Int16(channel[frame] * 32_767).little } }
        return data
    }

    /// - Parameter claiming: the size of the audio that the header gives, when it is not the true one.
    /// - Parameter mask: the speakers, in the extensible form.
    static func wav(_ channels: [[Float]], rate: Int = 48_000, claiming: UInt32? = nil, mask: UInt32? = nil) -> Data {
        let audio = pcm(channels), count = UInt16(channels.count), block = count * 2
        var format = UInt16(mask == nil ? 1 : 0xFFFE).little + count.little + UInt32(rate).little
        format += (UInt32(rate) * UInt32(block)).little + block.little + UInt16(16).little
        if let mask {
            format += UInt16(22).little + UInt16(16).little + mask.little
            format += Data([1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71])
        }
        let size = claiming ?? UInt32(audio.count)
        return Data("RIFF".utf8) + (size &+ UInt32(format.count + 20)).little + Data("WAVEfmt ".utf8) + UInt32(format.count).little + format
            + Data("data".utf8) + size.little + audio
    }

    /// A WAV for more than 4 GB, which states the size of its sound in a chunk of its own.
    static func longWAV(_ channel: [Float], claiming: UInt64) -> Data {
        let short = wav([channel], claiming: .max)
        return Data("RF64".utf8) + UInt32.max.little + Data("WAVEds64".utf8) + UInt32(28).little
            + UInt64(short.count + 28).little + claiming.little + UInt64(channel.count).little + UInt32(0).little + short.dropFirst(12)
    }

    /// Written by the system.
    static func write(_ channels: [[Float]], rate: Double = 48_000, as type: AudioFormatID, to url: URL, layout: AudioChannelLayoutTag? = nil) throws {
        var settings: [String: Any] = [AVFormatIDKey: type, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels.count]
        if type == kAudioFormatLinearPCM { settings[AVLinearPCMBitDepthKey] = 16 }
        if let layout {
            settings[AVChannelLayoutKey] = withUnsafeBytes(of: AudioChannelLayout(
                mChannelLayoutTag: layout, mChannelBitmap: [], mNumberChannelDescriptions: 0, mChannelDescriptions: .init()
            )) { Data($0.prefix(12)) }
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(channels[0].count))!
        buffer.frameLength = buffer.frameCapacity
        for (index, channel) in channels.enumerated() {
            channel.withUnsafeBufferPointer { buffer.floatChannelData![index].update(from: $0.baseAddress!, count: $0.count) }
        }
        try file.write(from: buffer)
        file.close()
    }
}

/// A QuickTime file with one track of 16-bit mono sound, as the QuickTime File Format
/// Specification describes it.
struct Movie {
    enum Reference {
        case inside
        case url(String)
    }

    static let rate = 24_000
    var sound = Made.tone(seconds: 2, rate: rate)
    var reference = Reference.inside
    /// A second entry in the list of references that nothing uses.
    var unusedReference: String?
    /// Seconds before the sound starts, by an edit list.
    var start = 0
    /// Seconds without sound that an edit list adds at the end.
    var emptyEnd = 0
    /// What the headers claim, in seconds.
    var claimed: Int?
    var codec = "sowt"
    /// Bytes between the start of the file and the sound, left as a hole.
    var hole: Int64 = 0
    var brand: String? = "qt  "

    private func box(_ type: String, _ parts: Data...) -> Data {
        let body = parts.reduce(Data(), +)
        return UInt32(body.count + 8).big + Data(type.utf8) + body
    }

    private func full(_ type: String, flags: UInt32 = 0, _ parts: Data...) -> Data { box(type, flags.big + parts.reduce(Data(), +)) }

    private func moov(soundAt offset: Int64) -> Data {
        let rate = UInt32(Self.rate), frames = UInt32(sound.count)
        let length = claimed.map { UInt32($0) * rate } ?? frames, total = length + UInt32(start + emptyEnd) * rate
        let matrix = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000].map { UInt32($0).big }.reduce(Data(), +)
        var entries = [Data]()
        switch reference {
        case .inside: entries.append(full("url ", flags: 1))
        case .url(let address): entries.append(full("url ", Data(address.utf8) + [0]))
        }
        if let unusedReference { entries.append(full("url ", Data(unusedReference.utf8) + [0])) }
        let description = box(codec, Data(count: 6) + UInt16(1).big + Data(count: 8) + UInt16(1).big + UInt16(16).big + Data(count: 4) + (rate << 16).big)
        let table = box(
            "stbl", full("stsd", UInt32(1).big, description), full("stts", UInt32(1).big, frames.big, UInt32(1).big),
            full("stsc", UInt32(1).big, UInt32(1).big, frames.big, UInt32(1).big), full("stsz", UInt32(2).big, frames.big),
            full("co64", UInt32(1).big, offset.big)
        )
        let media = box(
            "mdia", full("mdhd", Data(count: 8), rate.big, length.big, Data(count: 4)), full("hdlr", Data("mhlrsoun".utf8), Data(count: 13)),
            box("minf", full("smhd", Data(count: 4)), box("dinf", full("dref", UInt32(entries.count).big, entries.reduce(Data(), +))), table)
        )
        func edit(_ length: UInt32, from start: UInt32) -> Data { length.big + start.big + UInt32(0x10000).big }
        var list = [edit(length, from: 0)]
        if start > 0 { list.insert(edit(UInt32(start) * rate, from: .max), at: 0) }
        if emptyEnd > 0 { list.append(edit(UInt32(emptyEnd) * rate, from: .max)) }
        let edits = list.count == 1 ? Data() : box("edts", full("elst", UInt32(list.count).big, list.reduce(Data(), +)))
        return box(
            "moov",
            full("mvhd", Data(count: 8), rate.big, total.big, UInt32(0x10000).big, UInt16(0x100).big, Data(count: 10), matrix, Data(count: 24), UInt32(2).big),
            box("trak", full("tkhd", flags: 7, Data(count: 8), UInt32(1).big, Data(count: 4), total.big, Data(count: 12), UInt16(0x100).big, Data(count: 2), matrix, Data(count: 8)), edits, media)
        )
    }

    /// The sound comes before the description, as a camera writes it.
    func write(to url: URL) throws {
        let start = brand.map { box("ftyp", Data($0.utf8), UInt32(0x200).big, Data($0.utf8)) } ?? Data()
        var audio = Data()
        if case .inside = reference { audio = Made.pcm([sound]) }
        let offset = Int64(start.count) + 16 + hole
        // The size of an `mdat` that can be longer than 4 GB comes after its name.
        let header = start + UInt32(1).big + Data("mdat".utf8) + (16 + hole + Int64(audio.count)).big
        FileManager.default.createFile(atPath: url.path, contents: header)
        let file = try FileHandle(forWritingTo: url)
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: audio + moov(soundAt: offset))
        try file.close()
    }
}
