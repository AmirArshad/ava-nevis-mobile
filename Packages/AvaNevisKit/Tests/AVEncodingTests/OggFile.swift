import Foundation

/// An Ogg reader and writer written from RFC 3533 for the tests alone, so the
/// files are checked by something other than the libraries that made them.
struct OggFile {
    struct Page {
        var flags: UInt8
        var granule: Int64
        var serial: UInt32
        var sequence: UInt32
        var lacing: [UInt8]
        var body: [UInt8]

        var continuesPacket: Bool { flags & 1 != 0 }
        var isFirst: Bool { flags & 2 != 0 }
        var isLast: Bool { flags & 4 != 0 }
    }

    struct Malformed: Error { var reason: String }

    var pages: [Page] = []

    init(pages: [Page]) { self.pages = pages }

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        var at = 0
        while at < bytes.count {
            guard at + 27 <= bytes.count, Array(bytes[at..<at + 4]) == Array("OggS".utf8), bytes[at + 4] == 0 else {
                throw Malformed(reason: "no page at byte \(at)")
            }
            let segments = Int(bytes[at + 26])
            guard at + 27 + segments <= bytes.count else { throw Malformed(reason: "cut segment table") }
            let lacing = Array(bytes[at + 27..<at + 27 + segments])
            let bodyStart = at + 27 + segments
            let end = bodyStart + lacing.reduce(0) { $0 + Int($1) }
            guard end <= bytes.count else { throw Malformed(reason: "cut page") }
            var raw = Array(bytes[at..<end])
            let stored: UInt32 = Self.integer(raw, 22)
            raw.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            guard Self.checksum(raw) == stored else { throw Malformed(reason: "wrong checksum at byte \(at)") }
            pages.append(Page(
                flags: raw[5],
                granule: Self.integer(raw, 6),
                serial: Self.integer(raw, 14),
                sequence: Self.integer(raw, 18),
                lacing: lacing,
                body: Array(bytes[bodyStart..<end])
            ))
            at = end
        }
    }

    /// The packets, and how many pages the longest one touches.
    func packets() throws -> (packets: [[UInt8]], longestSpan: Int) {
        var packets: [[UInt8]] = []
        var current: [UInt8] = []
        var isOpen = false
        var span = 0, longest = 0
        for page in pages {
            guard page.continuesPacket == isOpen else { throw Malformed(reason: "wrong continuation flag") }
            var at = 0
            span += isOpen ? 1 : 0
            for size in page.lacing {
                if !isOpen { span = 1; isOpen = true }
                current += page.body[at..<at + Int(size)]
                at += Int(size)
                if size < 255 {
                    packets.append(current)
                    longest = max(longest, span)
                    current = []
                    isOpen = false
                }
            }
        }
        guard !isOpen else { throw Malformed(reason: "unfinished packet") }
        return (packets, longest)
    }

    var data: Data {
        var out: [UInt8] = []
        for page in pages {
            var raw = Array("OggS".utf8) + [0, page.flags]
            raw += Self.littleEndian(page.granule) + Self.littleEndian(page.serial) + Self.littleEndian(page.sequence)
            raw += [0, 0, 0, 0, UInt8(page.lacing.count)] + page.lacing + page.body
            raw.replaceSubrange(22..<26, with: Self.littleEndian(Self.checksum(raw)))
            out += raw
        }
        return Data(out)
    }

    /// The same packets on pages of at most `segments` segments, so that packets
    /// of more than `segments * 255` bytes run over several pages.
    func repaginated(segments: Int) throws -> OggFile {
        let packets = try packets().packets
        let serial = pages[0].serial
        let end = pages.last!.granule
        var result: [Page] = []
        func add(_ page: Page) {
            var page = page
            page.serial = serial
            page.sequence = UInt32(result.count)
            result.append(page)
        }
        func lacing(_ packet: [UInt8]) -> [UInt8] {
            [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
        }
        // Each header has pages of its own.
        for (index, packet) in packets.prefix(2).enumerated() {
            add(Page(flags: index == 0 ? 2 : 0, granule: 0, serial: 0, sequence: 0, lacing: lacing(packet), body: packet))
        }
        var page = Page(flags: 0, granule: -1, serial: 0, sequence: 0, lacing: [], body: [])
        for (index, packet) in packets.dropFirst(2).enumerated() {
            var at = 0
            for (part, size) in lacing(packet).enumerated() {
                if page.lacing.count == segments {
                    add(page)
                    page = Page(flags: part > 0 ? 1 : 0, granule: -1, serial: 0, sequence: 0, lacing: [], body: [])
                }
                page.lacing.append(size)
                page.body += packet[at..<at + Int(size)]
                at += Int(size)
            }
            // The position of the last packet that ends on the page: 20 ms each.
            page.granule = min(Int64(index + 1) * 960, end)
        }
        page.flags |= 4
        page.granule = end
        add(page)
        return OggFile(pages: result)
    }

    static func integer<Integer: FixedWidthInteger>(_ bytes: [UInt8], _ at: Int) -> Integer {
        bytes[at..<at + MemoryLayout<Integer>.size].reversed().reduce(0) { $0 << 8 | Integer(truncatingIfNeeded: $1) }
    }

    private static func littleEndian<Integer: FixedWidthInteger>(_ value: Integer) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { value, _ in value << 1 ^ (value >> 31 == 1 ? 0x04C1_1DB7 : 0) }
    }

    private static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.reduce(0) { $0 << 8 ^ table[Int($0 >> 24) ^ Int($1)] }
    }
}
