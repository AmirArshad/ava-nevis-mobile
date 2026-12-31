import Foundation
import Testing
@testable import AvaNevis

@Suite struct AppLaunchTests {
    /// What the App Store entry was made for. The identifiers can never change after that.
    @Test func theAppIsTheOneOfTheStore() {
        let info = Bundle.main.infoDictionary
        #expect(Bundle.main.bundleIdentifier == "com.avanevis.app")
        #expect(info?["AvaNevisAppGroup"] as? String == "group.com.avanevis.app")
        #expect(info?["BGTaskSchedulerPermittedIdentifiers"] as? [String] == ["com.avanevis.app.work.*"])
        #expect(info?["UIDeviceFamily"] as? [Int] == [1])
    }

    @Test func thePagesOnTheWebAreTheOnesInTheStoreEntry() {
        #expect(WebPages.privacy.absoluteString == "https://avanevis.com/privacy.html")
        #expect(WebPages.support.absoluteString == "https://avanevis.com/support.html")
    }

    @MainActor @Test func theLaunchIsMeasuredUpToTheFirstScreen() async {
        #expect(await eventually { FirstFrame.isMeasured })
    }
}
