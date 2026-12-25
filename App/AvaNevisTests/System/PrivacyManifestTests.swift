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
}
