import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Puts the words of a recording on the clipboard. Only this device's: another device of
/// the person does not get them. Nothing is copied while the app lock hides the app.
@MainActor
struct TextCopier {
    /// Said when the app is open again.
    struct Refused: LocalizedError {
        var errorDescription: String? { String(localized: "AvaNevis was locked or not on screen. Try again.") }
    }

    /// Whoever shows the words says when they are open.
    var isLocked: () -> Bool = { true }
    var write: (String) -> Void = { text in
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
    }
    var speak: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    func copy(saying done: String, _ text: () async throws -> String) async throws {
        let text = try await text()
        // Asked now: the lock can have come while the text was read.
        guard !isLocked() else { throw Refused() }
        write(text)
        speak(done)
    }
}

/// The error itself, for whoever wants to pass it on. Closed until somebody asks.
struct TechnicalDetails: View {
    let text: String
    #if DEBUG
    /// `-DetailsOpen YES`, to look at them.
    @State private var isOpen = UserDefaults.standard.bool(forKey: "DetailsOpen")
    #else
    @State private var isOpen = false
    #endif

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            Text(verbatim: text)
                .font(.footnote.monospaced())
                .foregroundStyle(AvaTheme.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Details").font(.subheadline).foregroundStyle(AvaTheme.ink)
                .frame(minHeight: AvaTheme.target)
        }
        .tint(AvaTheme.accent)
    }
}
