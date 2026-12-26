import Foundation
import Testing

@Suite struct PrivacyManifestTests {
    private struct Manifest: Decodable {
        struct Access: Decodable {
            var NSPrivacyAccessedAPIType: String
            var NSPrivacyAccessedAPITypeReasons: [String]
        }
        var NSPrivacyTracking: Bool
        var NSPrivacyAccessedAPITypes: [Access]
    }

    /// Free space is checked before writing and shown as recording time that is left.
    /// Apple has a reason for each.
    @Test func theBuiltAppDeclaresBothUsesOfDiskSpace() throws {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        let disk = try #require(manifest.NSPrivacyAccessedAPITypes.first {
            $0.NSPrivacyAccessedAPIType == "NSPrivacyAccessedAPICategoryDiskSpace"
        })
        #expect(Set(disk.NSPrivacyAccessedAPITypeReasons) == ["85F4.1", "E174.1"])
        #expect(!manifest.NSPrivacyTracking)
    }

    /// An extension is a program of its own, and carries its own manifest.
    @Test func everyExtensionBringsTheSameManifest() throws {
        let app = try Data(contentsOf: #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")))
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        let extensions = try FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "appex" }
        #expect(extensions.count == 2)
        for url in extensions {
            #expect(try Data(contentsOf: url.appending(path: "PrivacyInfo.xcprivacy")) == app, "\(url.lastPathComponent)")
        }
    }
}
