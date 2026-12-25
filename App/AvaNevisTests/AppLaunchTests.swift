import Foundation
import Testing
@testable import AvaNevis

@Suite struct AppLaunchTests {
    @Test func theBundleIdentifierIsTheProofOfConceptOne() {
        #expect(Bundle.main.bundleIdentifier == "com.avanevis.app.poc")
    }

    @MainActor @Test func theLaunchIsMeasuredUpToTheFirstScreen() async {
        #expect(await eventually { FirstFrame.isMeasured })
    }
}
