import Testing
@testable import AvaNevis

@Suite struct ShareKeptTextTests {
    @Test func withoutANotificationItNamesTheFileAndSaysHowToFinish() {
        let text = ShareKeptText(title: "Planning call", hasBanner: false)
        #expect(text.heading == "File copied")
        #expect(text.name == "Planning call")
        #expect(text.next == "Open AvaNevis and tap Import to save it in Library.")
        #expect(text.spoken == "File copied. Planning call. Open AvaNevis and tap Import to save it in Library.")
    }

    @Test func withANotificationItSaysToTapIt() {
        let text = ShareKeptText(title: "Planning call", hasBanner: true)
        #expect(text.heading == "Ready to import" && text.name == nil)
        #expect(text.spoken == "Ready to import. Tap the notification to finish importing.")
    }
}
