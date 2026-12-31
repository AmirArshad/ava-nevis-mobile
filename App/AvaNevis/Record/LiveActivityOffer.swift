import SwiftUI
import UIKit

/// Before a recording with Live Activities switched off for AvaNevis: a locked device then
/// shows only the system's microphone dot. It is information, and holds up nothing.
struct LiveActivityOffer: View {
    @Environment(\.openURL) private var openURL

    /// The sentence and the way to turn them on are one button, no taller than the least
    /// touch target at the standard text size.
    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            VStack(spacing: 0) {
                Text("The Lock Screen won’t show this recording.")
                    .fontWeight(.regular)
                    .foregroundStyle(AvaTheme.secondary)
                Text("Turn on Live Activities")
            }
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.center)
        }
        .contentButton(.quiet)
        .font(.footnote)
        .accessibilityHint("Opens the AvaNevis page in Settings")
    }
}
