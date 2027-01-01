import AVCore
import Foundation

/// The bytes of the picked file, read where they are needed and never changed.
final class FileBytes {
    let size: Int64
    private let descriptor: Int32
    private let reading: (_ offset: Int64) -> Void

    /// - Parameter reading: told before each read. For tests.
    init(_ url: URL, reading: @escaping (_ offset: Int64) -> Void = { _ in }) throws {
        // Without O_NONBLOCK the open of a pipe would wait for a writer.
        let descriptor = url.withUnsafeFileSystemRepresentation { $0.map { open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } ?? -1 }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw ImportError.unsupported
        }
        self.descriptor = descriptor
        self.reading = reading
        size = Int64(info.st_size)
    }

    deinit { close(descriptor) }

    /// Fewer bytes than asked for only at the end of the file.
    func read(_ count: Int, at offset: Int64) throws -> [UInt8] {
        guard offset >= 0, offset < size else { return [] }
        reading(offset)
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let read = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, count - done, off_t(offset) + off_t(done)) }
            if read < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if read == 0 { break }
            done += read
        }
        return Array(bytes.prefix(done))
    }
}

/// What a file is, by its content. The system goes largely by the file name: an MP4 file
/// called .mp3 does not open. Told the kind with `AVURLAssetOverrideMIMETypeKey` it looks at
/// nothing else (AVAsset.h), so the name never matters and the original is never renamed.
///
/// Some lengths are read here as well, because the system reports a guess and a statement of
/// the file in the same way, and ends some files that were cut short without an error:
///
/// | Cut short | Noticed by |
/// |---|---|
/// | MP4, MOV | the system, with an error |
/// | AIFF, AU | the system, with an error or by the length it reads |
/// | CAF | the sizes of its chunks and packets. The system must not get such a file: see `isCAFCutShort` |
/// | WAV | the size its header gives the audio |
/// | MP3 with a Xing, Info or VBRI header | the size or the number of frames in it |
/// | FLAC | the number of samples in its header |
/// | Ogg | the last page, which ends beyond the file |
/// | MP3 without such a header, ADTS, AMR, MPEG transport stream, Ogg cut between two pages | nothing, except in the middle of a frame of AMR: they are streams that say nowhere how long they are |
struct RecognizedFile: Hashable, Sendable {
    enum Reader: Hashable, Sendable {
        case system(mimeType: String)
        /// The app's own decoder.
        case ownDecoder
    }

    enum Length: Hashable, Sendable {
        /// As the system reads it from the file, or works it out from the time stamps of a
        /// stream. Good enough to show, and no proof that something is missing.
        case bySystem
        /// As the system reads it, from a kind of file that has no edits or gaps. Less sound than
        /// that means that the file was cut short, which the system does not always say.
        case bySystemExactly
        case stated(TimeInterval)
        /// The file does not say.
        case unknown
    }

    var reader: Reader
    var length = Length.bySystem
    var isCutShort = false
    /// The least a second of sound takes in a file of this kind. A file that claims more time
    /// than that is wrong. The first two are the desktop's (its `audio-import/convert.js`).
    var leastBytesPerSecond = 50.0

    static let plainBytesPerSecond = 500.0
    static let oggBytesPerSecond = 15.0
    /// How much sound may be missing before a file counts as cut short. Headers and codecs
    /// differ by some hundredths of a second.
    static let tolerance: TimeInterval = 1
}

extension RecognizedFile {
    /// `nil` for a kind that is not known or that the system cannot open: also MKV, WebM, AVI,
    /// MPEG program streams, and every text file. A playlist is a text file, so none of those
    /// can send the system to another address.
    init?(_ file: FileBytes) throws {
        let start = try file.read(16, at: 0)
        func has(_ text: String, at offset: Int = 0) -> Bool { start.dropFirst(offset).starts(with: Array(text.utf8)) }

        if ["RIFF", "RF64", "BW64"].contains(where: { has($0) }), has("WAVE", at: 8) {
            self.init(reader: .system(mimeType: "audio/wav"), leastBytesPerSecond: Self.plainBytesPerSecond)
            isCutShort = try Self.isWAVCutShort(file)
        } else if has("FORM"), has("AIFF", at: 8) || has("AIFC", at: 8) {
            self.init(reader: .system(mimeType: "audio/aiff"), length: .bySystemExactly)
        } else if has("caff") {
            self.init(reader: .system(mimeType: "audio/x-caf"), length: .bySystemExactly)
            isCutShort = try Self.isCAFCutShort(file)
        } else if has(".snd") {
            self.init(reader: .system(mimeType: "audio/basic"), length: .bySystemExactly)
        } else if has("#!AMR-WB\n") {
            self.init(reader: .system(mimeType: "audio/AMR-WB"), length: .unknown)
        } else if has("#!AMR\n") {
            self.init(reader: .system(mimeType: "audio/AMR"), length: .unknown)
        } else if has("OggS") {
            try self.init(ogg: file)
        } else if has("ftyp", at: 4) {
            self.init(reader: .system(mimeType: has("qt  ", at: 8) ? "video/quicktime" : "video/mp4"))
        } else if ["moov", "mdat", "wide", "free", "skip", "pnot"].contains(where: { has($0, at: 4) }) {
            // A QuickTime file from before there was an `ftyp`.
            self.init(reader: .system(mimeType: "video/quicktime"))
        } else if start.first == 0x47, try file.read(1, at: 188) == [0x47], try file.read(1, at: 376) == [0x47] {
            self.init(reader: .system(mimeType: "video/mp2t"))
        } else {
            try self.init(tagged: file, start: start)
        }
    }

    // MARK: WAV

    private static func isWAVCutShort(_ file: FileBytes) throws -> Bool {
        var offset: Int64 = 12
        var bytesPerSecond: Int64 = 1
        var longSize: Int64?
        // Far more chunks than any program writes ahead of the audio.
        for _ in 0..<1_000 {
            let header = try file.read(8, at: offset)
            guard header.count == 8 else { return true }
            var size = Int64(littleEndian(header[4..<8]))
            let body = offset + 8
            switch String(decoding: header[0..<4], as: UTF8.self) {
            case "ds64":
                // It gives the size of the audio in the second eight of its bytes. One that is too
                // short for that says nothing, and only a file that needs it is cut short.
                let sizes = try file.read(16, at: body)
                guard size >= 16, sizes.count == 16 else { break }
                let stated = Int64(bitPattern: littleEndian(sizes.dropFirst(8)))
                // More than a disk can hold: the header is wrong.
                guard stated >= 0 else { return true }
                longSize = stated
            case "fmt ":
                let format = try file.read(12, at: body)
                guard format.count == 12 else { return true }
                guard ImportLimits.sampleRates.contains(Int(littleEndian(format[4..<8]))) else { throw ImportError.sampleRate }
                bytesPerSecond = max(1, Int64(littleEndian(format[8..<12])))
            case "data":
                if size == Int64(UInt32.max), let longSize { size = longSize }
                // Also a header that was never filled in. The system reads one sample then.
                let missing = size - (file.size - body)
                return Double(missing) / Double(bytesPerSecond) > tolerance
            default: break
            }
            offset = body + size + (size & 1)
        }
        return true
    }

    // MARK: CAF

    /// A chunk goes on after the end of the file, or a packet after the end of the audio (Apple's
    /// Core Audio Format Specification: a name of 4 bytes and a size of 8, after a file header of 8).
    ///
    /// The system's reader ends a compressed file that lost its last seconds without an error, or
    /// never returns from it (macOS 26).
    private static func isCAFCutShort(_ file: FileBytes) throws -> Bool {
        var offset: Int64 = 8
        var description: [UInt8] = []
        var table: Range<Int64>?
        var audio: Int64?
        var chunks = 0
        while offset < file.size {
            // Nobody waits for the answer any more, and a damaged file can have very many of them.
            try Task.checkCancellation()
            chunks += 1
            // Far more than any program writes. What comes after them would go unchecked.
            guard chunks <= 100_000 else { return true }
            let header = try file.read(12, at: offset)
            guard header.count == 12 else {
                // Behind the audio a few bytes that hold no chunk take nothing away.
                if audio == nil { return true }
                break
            }
            let name = String(decoding: header[0..<4], as: UTF8.self)
            var size = Int64(bitPattern: bigEndian(header[4..<12]))
            let body = offset + 12
            // Up to the end of the file, whatever that is: allowed for the audio alone.
            if size == -1, name == "data" { size = file.size - body }
            guard size >= 0, size <= file.size - body else { return true }
            switch name {
            case "desc" where description.isEmpty: description = try file.read(Int(min(size, 32)), at: body)
            case "pakt" where table == nil: table = body..<body + size
            // A count of edits comes before the audio.
            case "data" where audio == nil: audio = size - 4
            default: break
            }
            offset = body + size
            // The specification knows no padding, but some programs fill up an odd size with a
            // zero, also in sounds of macOS. No name begins with one.
            if !size.isMultiple(of: 2), try file.read(1, at: offset) == [0] { offset += 1 }
        }
        guard description.count == 32 else { return false }
        // Opus has no flags, so they must be zero. With others and a damaged description of the
        // stream the system does not fail but ends the app (macOS 26).
        if description[8..<12].elementsEqual(Array("opus".utf8)), bigEndian(description[12..<16]) != 0 { return true }
        let (hasSizes, hasFrames) = (bigEndian(description[16..<20]) == 0, bigEndian(description[20..<24]) == 0)
        // Packets that differ need a table, and it can stand after the audio.
        guard let table else { return hasSizes || hasFrames }
        guard hasSizes, let audio else { return false }
        return try isPacketCutShort(file, table, hasFrames: hasFrames, audio: audio)
    }

    /// One packet begins in the audio and ends after it: the system's reader waits for the rest
    /// for ever. It leaves out packets that begin after the audio, and bytes that no packet
    /// uses, so neither counts here.
    ///
    /// - Parameter hasFrames: each size in the table is followed by a number of frames.
    private static func isPacketCutShort(_ file: FileBytes, _ table: Range<Int64>, hasFrames: Bool, audio: Int64) throws -> Bool {
        var left = Int64(bitPattern: bigEndian(try file.read(8, at: table.lowerBound)))
        var end: Int64 = 0
        var number: Int64 = 0
        var isSize = true
        var offset = table.lowerBound + 24
        while offset < table.upperBound {
            // The table can be nearly as long as the file.
            try Task.checkCancellation()
            let bytes = try file.read(Int(min(65_536, table.upperBound - offset)), at: offset)
            guard !bytes.isEmpty else { return false }
            offset += Int64(bytes.count)
            for byte in bytes {
                guard left > 0, end < audio else { return false }
                // Seven bits in each byte, and the highest bit in all but the last. No more than
                // the size of any file, so that it cannot overflow.
                number = min(number, .max >> 9) << 7 | Int64(byte & 0x7F)
                guard byte < 0x80 else { continue }
                if isSize {
                    guard number <= audio - end else { return true }
                    end += number
                }
                if hasFrames { isSize.toggle() }
                if isSize { left -= 1 }
                number = 0
            }
        }
        return false
    }

    // MARK: Ogg

    private init(ogg file: FileBytes) throws {
        self.init(reader: .system(mimeType: "audio/ogg"), length: .unknown, leastBytesPerSecond: Self.oggBytesPerSecond)
        // The first page holds the first packet of the stream alone, and that names the codec.
        let page = try file.read(27 + 255 + 8, at: 0)
        if page.count > 26, page.dropFirst(27 + Int(page[26])).starts(with: Array("OpusHead".utf8)) { reader = .ownDecoder }

        // A page has at most 65,307 bytes, so the last one starts in here.
        let tail = try file.read(65_307, at: max(0, file.size - 65_307))
        let mark = Array("OggS\0".utf8)
        guard let last = tail.indices.dropLast(mark.count - 1).last(where: { tail[$0] == mark[0] && tail[$0..<$0 + mark.count].elementsEqual(mark) })
        else { return }
        let rest = tail[last...]
        guard rest.count > 26 else {
            isCutShort = true
            return
        }
        let segments = Int(rest[last + 26])
        let table = rest.dropFirst(27).prefix(segments)
        isCutShort = table.count < segments || rest.count < 27 + segments + table.reduce(0) { $0 + Int($1) }
    }

    // MARK: Files that can begin with an ID3 tag

    private init?(tagged file: FileBytes, start: [UInt8]) throws {
        var offset: Int64 = 0
        if start.count >= 10, start.starts(with: Array("ID3".utf8)), start[6..<10].allSatisfy({ $0 < 0x80 }) {
            // The size is in four times seven bits. A tag can have a footer as long as its header.
            offset = 10 + start[6..<10].reduce(0) { $0 << 7 | Int64($1) } + (start[5] & 0x10 == 0 ? 0 : 10)
        }
        let head = try file.read(42, at: offset)
        if head.starts(with: Array("fLaC".utf8)) {
            self.init(reader: .system(mimeType: "audio/flac"), length: .unknown)
            // The first block is always STREAMINFO: 20 bits for the rate, 36 for the samples.
            guard head.count >= 26 else {
                isCutShort = true
                return
            }
            let packed = head[18..<26].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let (rate, samples) = (packed >> 44, packed & 0xF_FFFF_FFFF)
            if rate > 0, samples > 0 { length = .stated(Double(samples) / Double(rate)) }
        } else if try Self.isADTS(file, at: offset) {
            self.init(reader: .system(mimeType: "audio/aac"), length: .unknown)
        } else if let first = try MPEGFrame.first(in: file, from: offset) {
            self.init(reader: .system(mimeType: "audio/mpeg"), length: .unknown, leastBytesPerSecond: Self.plainBytesPerSecond)
            try readLengthHeader(file, first.frame, at: first.offset)
        } else {
            return nil
        }
    }

    /// Two frames of raw AAC in a row, or one that ends with the file.
    private static func isADTS(_ file: FileBytes, at offset: Int64) throws -> Bool {
        func frame(at offset: Int64) throws -> Int64? {
            let header = try file.read(7, at: offset)
            guard header.count == 7, header[0] == 0xFF, header[1] & 0xF6 == 0xF0, (header[2] >> 2) & 0xF < 13 else { return nil }
            let length = Int64(header[3] & 3) << 11 | Int64(header[4]) << 3 | Int64(header[5] >> 5)
            return length >= 7 ? length : nil
        }
        guard let length = try frame(at: offset) else { return false }
        return try offset + length == file.size || frame(at: offset + length) != nil
    }

    /// The header that most programs put into the first frame of an MP3 file.
    private mutating func readLengthHeader(_ file: FileBytes, _ frame: MPEGFrame, at offset: Int64) throws {
        var frames: UInt64?
        var bytes: UInt64?
        let info = try file.read(16, at: offset + 4 + frame.sideInformation)
        let fraunhofer = try file.read(18, at: offset + 4 + 32)
        if info.count == 16, info.starts(with: Array("Xing".utf8)) || info.starts(with: Array("Info".utf8)) {
            let flags = info[7]
            if flags & 1 != 0 { frames = Self.bigEndian(info[8..<12]) }
            if flags & 2 != 0 { bytes = Self.bigEndian(flags & 1 != 0 ? info[12..<16] : info[8..<12]) }
        } else if fraunhofer.count == 18, fraunhofer.starts(with: Array("VBRI".utf8)) {
            bytes = Self.bigEndian(fraunhofer[10..<14])
            frames = Self.bigEndian(fraunhofer[14..<18])
        }
        guard let frames, frames > 0 else { return }
        let seconds = Double(frames) * Double(frame.samples) / Double(frame.sampleRate)
        if let bytes, bytes > 0 {
            let missing = 1 - Double(file.size - offset) / Double(bytes)
            isCutShort = missing * seconds > Self.tolerance
        }
        // All the bytes are there, so the number of frames is what is wrong.
        if let bytes, bytes > 0, !isCutShort, seconds > Double(file.size) / leastBytesPerSecond + 10 { return }
        length = .stated(seconds)
    }

    private static func littleEndian(_ bytes: some Collection<UInt8>) -> UInt64 { bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    private static func bigEndian(_ bytes: some Collection<UInt8>) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
}

/// The header of one frame of MPEG audio, layers I to III.
struct MPEGFrame: Hashable, Sendable {
    var version1: Bool
    var layer: Int
    var sampleRate: Int
    var isMono: Bool
    var length: Int64

    /// Samples per channel in one frame.
    var samples: Int { layer == 1 ? 384 : layer == 3 && !version1 ? 576 : 1_152 }
    /// Bytes between the header of a layer III frame and its data.
    var sideInformation: Int64 { version1 ? (isMono ? 17 : 32) : (isMono ? 9 : 17) }

    /// Kilobits per second by the index in the header.
    private static let rates: [[Int]] = [
        [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
        [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
        [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    ]

    init?(_ header: some RandomAccessCollection<UInt8>) {
        let header = Array(header)
        guard header.count >= 4, header[0] == 0xFF, header[1] & 0xE0 == 0xE0 else { return nil }
        let version = header[1] >> 3 & 3, layerBits = header[1] >> 1 & 3, rate = Int(header[2] >> 4), frequency = Int(header[2] >> 2 & 3)
        guard version != 1, layerBits != 0, (1...14).contains(rate), frequency != 3 else { return nil }
        version1 = version == 3
        layer = 4 - Int(layerBits)
        sampleRate = [44_100, 48_000, 32_000][frequency] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        isMono = header[3] >> 6 == 3
        let bits = Self.rates[version1 ? layer - 1 : layer == 1 ? 3 : 4][rate] * 1_000
        let padding = Int(header[2] >> 1 & 1)
        length = 0
        length = Int64(layer == 1 ? (12 * bits / sampleRate + padding) * 4 : samples / 8 * bits / sampleRate + padding)
    }

    /// The first frame that two more of its kind follow. Some files begin with zeros or in the
    /// middle of a frame, so a little is skipped. Three headers at the right distances are not
    /// found by chance, least of all in a text.
    static func first(in file: FileBytes, from start: Int64) throws -> (frame: MPEGFrame, offset: Int64)? {
        let window = try file.read(65_536, at: start)
        for index in window.indices where window[index] == 0xFF {
            guard let frame = MPEGFrame(window[index...].prefix(4)) else { continue }
            var next = start + Int64(index) + frame.length
            var found = 1
            while found < 3, next < file.size, let follower = try MPEGFrame(file.read(4, at: next)),
                  follower.version1 == frame.version1, follower.layer == frame.layer, follower.sampleRate == frame.sampleRate {
                found += 1
                next += follower.length
            }
            if found == 3 { return (frame, start + Int64(index)) }
        }
        return nil
    }
}
