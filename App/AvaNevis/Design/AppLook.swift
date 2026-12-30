import SwiftUI

/// Light or dark, as the person chose in Settings. The Lock Screen and Control Center belong to
/// the system and follow its setting.
enum AppLook: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: Self { self }

    var name: LocalizedStringResource {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

extension View {
    /// For the whole window, so that sheets, alerts and menus follow too. SwiftUI's own way leaves an
    /// open sheet in the old look on the way back to the system's.
    func windowLook(_ look: AppLook) -> some View { background(WindowLook(look: look).accessibilityHidden(true)) }
}

private struct WindowLook: UIViewRepresentable {
    let look: AppLook

    func makeUIView(context: Context) -> Holder { Holder() }
    func updateUIView(_ view: Holder, context: Context) { view.style = look.style }

    final class Holder: UIView {
        var style = UIUserInterfaceStyle.unspecified { didSet { apply() } }

        // Before the window draws for the first time.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }
    }
}
