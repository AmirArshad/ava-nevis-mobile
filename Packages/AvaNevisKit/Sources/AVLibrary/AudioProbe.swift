import Foundation

/// Reads the length of an audio file from its own headers.
enum AudioProbe {
    static func duration(of url: URL) -> TimeInterval? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        switch url.pathExtension.lowercased() {
        case "opus": return try? oggOpus(handle)
        case "wav": return try? wav(handle)
        default: return nil
        }
    }

    private static func integer(_ bytes: some Collection<UInt8>) -> UInt64 {
        bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// The position of the last page less the pre-skip, at Opus's 48 kHz clock.
    private static func oggOpus(_ handle: FileHandle) throws -> TimeInterval? {
        let head = [UInt8](try handle.read(upToCount: 4096) ?? Data())
        guard head.count > 27, head.starts(with: "OggS".utf8), head[5] & 0x02 != 0 else { return nil }
        let payload = 27 + Int(head[26])
        guard head.count >= payload + 19, head[payload...].starts(with: "OpusHead".utf8) else { return nil }
        let preSkip = integer(head[payload + 10..<payload + 12])
        let serial = Array(head[14..<18])

        let size = try handle.seekToEnd()
        let largestPage: UInt64 = 27 + 255 + 255 * 255
        try handle.seek(toOffset: size > largestPage ? size - largestPage : 0)
        let tail = [UInt8](try handle.readToEnd() ?? Data())
        var index = tail.count - 27
        while index >= 0 {
            defer { index -= 1 }
            // The last page of this stream, and only when the file is whole up to its end.
            guard tail[index] == 0x4F, tail[index...].starts(with: "OggS".utf8), tail[index + 5] & 0x04 != 0,
                  tail[index + 14..<index + 18].elementsEqual(serial)
            else { continue }
            let bodyStart = index + 27 + Int(tail[index + 26])
            guard bodyStart <= tail.count,
                  bodyStart + tail[index + 27..<bodyStart].reduce(0, { $0 + Int($1) }) == tail.count
            else { continue }
            let position = integer(tail[index + 6..<index + 14])
            return position > preSkip && position < 1 << 62 ? Double(position - preSkip) / 48_000 : nil
        }
        return nil
    }

    /// The limit of the encoding module's reader. Without one a file of empty chunks
    /// costs a read for every eight bytes, and the library reads this at its start.
    private static let maximumChunks = 1_000

    private static func wav(_ handle: FileHandle) throws -> TimeInterval? {
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let riff = [UInt8](try handle.read(upToCount: 12) ?? Data())
        guard riff.count == 12, riff.starts(with: "RIFF".utf8), riff[8...].starts(with: "WAVE".utf8) else { return nil }
        var offset: UInt64 = 12
        var bytesPerSecond: UInt64 = 0
        for _ in 0..<maximumChunks where offset + 8 <= size {
            try handle.seek(toOffset: offset)
            let header = [UInt8](try handle.read(upToCount: 8) ?? Data())
            guard header.count == 8 else { return nil }
            let length = integer(header[4..<8])
            if header.starts(with: "fmt ".utf8) {
                let format = [UInt8](try handle.read(upToCount: 16) ?? Data())
                guard format.count == 16 else { return nil }
                bytesPerSecond = integer(format[8..<12])
            } else if header.starts(with: "data".utf8) {
                let present = min(length, size - offset - 8)
                return bytesPerSecond > 0 && present > 0 ? Double(present) / Double(bytesPerSecond) : nil
            }
            offset += 8 + length + length % 2
        }
        return nil
    }
}
