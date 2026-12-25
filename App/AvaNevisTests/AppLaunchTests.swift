import Foundation
import Testing
@testable import AvaNevis

@Suite struct AppLaunchTests {
    @Test func theBundleIdentifierIsTheProofOfConceptOne() {
        #expect(Bundle.main.bundleIdentifier == "com.avanevis.app.poc")
    }
}
