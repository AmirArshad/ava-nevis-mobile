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
            /// The hash of every file as upstream has it.
            var files: [String: String]
            var patches: [Patch]?
        }
        /// A file that differs from upstream's, with every line that does.
        struct Patch: Decodable {
            var file: String
            var sha256: String
            var what: String
            var why: String
            var edits: [Edit]
        }
        struct Edit: Decodable {
            /// Where `patched` starts in the file as it is here, from 1.
            var line: Int
            var upstream: [String]
            var patched: [String]
        }
        var libraries: [Library]
    }

    private let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("OpusKit")

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// `data` with the changes of `patch` taken back out.
    private func reverting(_ patch: Manifest.Patch, in data: Data) throws -> Data {
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        for edit in patch.edits.sorted(by: { $0.line > $1.line }) {
            let range = edit.line - 1..<edit.line - 1 + edit.patched.count
            try #require(range.lowerBound >= 0 && range.upperBound <= lines.count)
            #expect(Array(lines[range]) == edit.patched, "\(patch.file):\(edit.line)")
            lines.replaceSubrange(range, with: edit.upstream)
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    @Test func vendoredFilesAreUpstreamsExceptForTheListedPatches() throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: package.appendingPathComponent("VENDORED.json")))
        let notices = try VendoredLibraryNotice.all()
        #expect(manifest.libraries.map(\.name).sorted() == notices.map(\.name).sorted())
        for library in manifest.libraries {
            let root = package.appendingPathComponent(library.path)
            let patches = library.patches ?? []
            #expect(Set(patches.map(\.file)).count == patches.count)
            #expect(patches.allSatisfy { library.files[$0.file] != nil && !$0.edits.isEmpty && !$0.what.isEmpty && !$0.why.isEmpty })
            for (file, upstream) in library.files {
                var data = try Data(contentsOf: root.appendingPathComponent(file))
                if let patch = patches.first(where: { $0.file == file }) {
                    #expect(sha256(data) == patch.sha256, "\(library.path)/\(file), patched")
                    data = try reverting(patch, in: data)
                }
                #expect(sha256(data) == upstream, "\(library.path)/\(file)")
            }
            let notice = try #require(notices.first { $0.name == library.name })
            #expect(notice.version == library.version)
            let licence = try String(contentsOf: root.appendingPathComponent("COPYING"), encoding: .utf8)
            #expect(notice.text.hasPrefix(licence.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }

    /// Binary distribution has to repeat every copyright notice, and `COPYING`
    /// does not name everyone the source files do.
    @Test func everyCopyrightHolderInTheSourcesIsNamed() throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: package.appendingPathComponent("VENDORED.json")))
        let line = /(?i)copyright\s*(?:\(c\))?\s*[0-9][-0-9, ]*(?:by )?(.*)/
        for library in manifest.libraries {
            let notice = try #require(try VendoredLibraryNotice.all().first { $0.name == library.name }).text
            var holders: Set<String> = []
            for file in library.files.keys {
                let source = try String(contentsOf: package.appendingPathComponent("\(library.path)/\(file)"), encoding: .utf8)
                for text in source.split(whereSeparator: \.isNewline) {
                    guard let match = text.firstMatch(of: line) else { continue }
                    let names = match.1.prefix { $0 != "<" }
                        .replacing("All rights reserved", with: "").replacing(" and contributors", with: "").replacing(" Inc.", with: "")
                        .replacing(" and ", with: ",").split(separator: ",")
                    holders.formUnion(names.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .*/\t")) })
                }
            }
            holders.remove("")
            #expect(!holders.isEmpty)
            for holder in holders { #expect(notice.contains(holder), "\(library.name): \(holder)") }
        }
    }
    #endif
}
