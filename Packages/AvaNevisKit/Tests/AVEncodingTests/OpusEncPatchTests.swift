import COpusKit
import Foundation
import Testing

// libopusenc's page writer, which its public header leaves out.
@_silgen_name("oggp_create") private func oggp_create(_ serial: Int32) -> OpaquePointer?
@_silgen_name("oggp_destroy") private func oggp_destroy(_ packer: OpaquePointer)
@_silgen_name("oggp_get_packet_buffer")
private func oggp_get_packet_buffer(_ packer: OpaquePointer, _ bytes: Int32) -> UnsafeMutablePointer<UInt8>?

/// What the local patches to libopusenc are for, and what was left unpatched.
@Suite struct OpusEncPatchTests {
    /// Asked for as much as it holds after growing, the packer must grow again.
    @Test func packetBufferEndsInsideItsAllocation() throws {
        let headerRoom = 27 + 255
        let packer = try #require(oggp_create(1))
        defer { oggp_destroy(packer) }
        // The packer allocates half as much again as it needs. This request makes
        // that a whole number of memory pages, so nothing is added to it.
        let allocation = 12 * 16_384
        _ = oggp_get_packet_buffer(packer, Int32(allocation / 3 * 2 - headerRoom))
        let buffer = try #require(oggp_get_packet_buffer(packer, Int32(allocation)))
        #expect(malloc_size(buffer - headerRoom) >= headerRoom + allocation)
    }

    private static let callbacks = OpusEncCallbacks(
        write: { context, bytes, count in
            context!.assumingMemoryBound(to: Data.self).pointee.append(bytes!, count: Int(count))
            return 0
        },
        close: { _ in 0 }
    )

    /// Without the patch this frees whatever the memory held before. Apple's
    /// allocator clears memory, so only the address sanitizer notices.
    @Test func failedAllocationIsReported() {
        // The library's own layout, with a length no allocation can satisfy.
        struct Comments {
            var text: UnsafeMutablePointer<CChar>?
            var length: Int32 = -1
            var icons: Int32 = 0
        }
        var comments = Comments()
        var callbacks = Self.callbacks
        var error: Int32 = 0
        let encoder = withUnsafeMutablePointer(to: &comments) {
            ope_encoder_create_callbacks(&callbacks, nil, OpaquePointer($0), 48_000, 1, 0, &error)
        }
        #expect(encoder == nil)
        #expect(error == OPE_ALLOC_FAIL)
    }

    /// A page holds 65,025 bytes. Longer packets go over several.
    @Test(arguments: [64_000, 65_100, 131_000, 400_000])
    func packetsLongerThanAPageAreWrittenWhole(length: Int) throws {
        let comments = try #require(ope_comments_create())
        defer { ope_comments_destroy(comments) }
        let text = String((0..<length).map { Character(UnicodeScalar(UInt8(97 + $0 % 23))) })
        #expect(ope_comments_add(comments, "TEXT", text) == OPE_OK)
        var output = Data()
        try withUnsafeMutablePointer(to: &output) { context in
            var callbacks = Self.callbacks
            var error: Int32 = 0
            let encoder = try #require(ope_encoder_create_callbacks(&callbacks, context, comments, 48_000, 1, 0, &error))
            defer { ope_encoder_destroy(encoder) }
            #expect(ope_encoder_write(encoder, [Int16](repeating: 0, count: 4_800), 4_800) == OPE_OK)
            #expect(ope_encoder_drain(encoder) == OPE_OK)
        }
        // Reading checks the checksum and the size of every page.
        let (packets, longestSpan) = try OggFile(output).packets()
        #expect(String(decoding: packets[1], as: UTF8.self).contains("TEXT=" + text))
        #expect(longestSpan >= length / 65_025)
    }
}
