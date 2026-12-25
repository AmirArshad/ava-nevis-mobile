import CryptoKit
import Foundation
import Testing
@testable import AVEncoding

@Suite struct VendoredLibraryTests {
    @Test func everyLibraryHasItsNotice() throws {
        let notices = try VendoredLibraryNotice.all()
        #expect(notices.map(\.name) == ["libopus", "libogg", "libopusenc", "opusfile"])
        for notice in notices {
            #expect(notice.text.contains("Redistribution and use in source and binary forms"))
            #expect(notice.text.contains("Xiph.Org") || notice.text.contains("Xiph.org"))
        }
    }

    #if os(macOS)
    private struct Manifest: Decodable {
        struct Library: Decodable {
            var name: String
            var version: String
            var path: String
            var files: [String: String]
        }
        var libraries: [Library]
    }

    @Test func vendoredFilesAreUnmodifiedAndMatchTheNotices() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpusKit")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: package.appendingPathComponent("VENDORED.json")))
        let notices = try VendoredLibraryNotice.all()
        #expect(manifest.libraries.map(\.name).sorted() == notices.map(\.name).sorted())
        for library in manifest.libraries {
            let root = package.appendingPathComponent(library.path)
            for (file, expected) in library.files {
                let digest = SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(file)))
                #expect(digest.map { String(format: "%02x", $0) }.joined() == expected, "\(library.path)/\(file)")
            }
            let notice = try #require(notices.first { $0.name == library.name })
            #expect(notice.version == library.version)
            let licence = try String(contentsOf: root.appendingPathComponent("COPYING"), encoding: .utf8)
            #expect(notice.text.hasPrefix(licence.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }
    #endif
}
