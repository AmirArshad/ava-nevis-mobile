import SwiftUI
import Testing
@testable import AvaNevis

@MainActor
@Suite struct AppLookTests {
    @Test func theChoiceIsKept() throws {
        let suite = "AppLookTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppPreferences(defaults: defaults).look == .system)
        AppPreferences(defaults: defaults).look = .dark
        #expect(AppPreferences(defaults: defaults).look == .dark)
        // What a later version may have written.
        defaults.set("sepia", forKey: "appearance")
        #expect(AppPreferences(defaults: defaults).look == .system)
    }

    @Observable final class Choice { var look = AppLook.dark }

    private struct Page: View {
        let choice: Choice
        var body: some View { Text(verbatim: "Page").windowLook(choice.look) }
    }

    @Test(.oneAtATimeOnScreen) func theWholeWindowFollowsAtOnceAndGoesBackToTheSystem() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let choice = Choice(), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Page(choice: choice))
        window.isHidden = false
        defer { window.isHidden = true }
        for look in [AppLook.dark, .light, .system] {
            choice.look = look
            #expect(await becomesTrue { window.overrideUserInterfaceStyle == look.style })
        }
    }
}
