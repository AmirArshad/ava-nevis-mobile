import SwiftUI

/// The buttons in the app's own content: rectangles, drawn by the system's styles, which
/// also show pressing, focus and the disabled state. Not for tabs, toolbars, menus,
/// alerts, swipe actions or the player.
struct ContentButtonStyle: PrimitiveButtonStyle {
    enum Role: Equatable {
        /// The one filled action of a place.
        case primary
        /// Starts a recording.
        case record
        case recordingStop
        case secondary
        /// Asks before it deletes, or removes what can be fetched again.
        case destructive
        /// No fill and no edge.
        case quiet
        /// Quiet, and less than the action beside it.
        case quietest
    }

    let role: Role
    var minSize = leastSize
    var maxWidth: CGFloat?

    static let leastSize = CGSize(width: AvaTheme.target, height: AvaTheme.target)
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let button = Button(role: configuration.role, action: configuration.trigger) {
            configuration.label.modifier(ContentButtonLabel(role: role, minSize: minSize, maxWidth: maxWidth))
        }
        Group {
            if role == .primary, !isEnabled {
                // The system's fill for this can look enabled in one sheet and vanish in another.
                button.buttonStyle(DisabledPrimaryStyle())
            } else if role.isFilled {
                button.buttonStyle(.borderedProminent)
            } else if role.isQuiet {
                button.buttonStyle(.borderless)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .modifier(ContentButtonShape(role: role))
    }
}

private struct DisabledPrimaryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, ContentButtonLabel.insets.width / 2)
            .padding(.vertical, ContentButtonLabel.insets.height / 2)
            .background(AvaTheme.elevated, in: .rect(cornerRadius: AvaTheme.buttonRadius))
    }
}

extension ContentButtonStyle.Role {
    fileprivate var isFilled: Bool { self == .primary || self == .record || self == .recordingStop }
    fileprivate var isQuiet: Bool { self == .quiet || self == .quietest }

    fileprivate var tint: Color {
        switch self {
        case .primary, .quiet: AvaTheme.accent
        case .record: AvaTheme.recordStart
        case .recordingStop: AvaTheme.recording
        case .destructive: AvaTheme.destructiveWash
        case .secondary, .quietest: AvaTheme.secondary
        }
    }

    fileprivate var ink: Color {
        switch self {
        case .primary, .record, .recordingStop: AvaTheme.background
        case .secondary: AvaTheme.ink
        case .destructive: AvaTheme.recording
        case .quiet: AvaTheme.accent
        case .quietest: AvaTheme.secondary
        }
    }
}

/// The colour, weight and room of a label. Its size counts what the system's style adds.
private struct ContentButtonLabel: ViewModifier {
    let role: ContentButtonStyle.Role
    let minSize: CGSize
    var maxWidth: CGFloat?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor

    /// What the system's bordered styles add around a label at the regular size.
    static let insets = CGSize(width: 24, height: 14)

    /// A disabled button keeps the system's own ink, but where its fill is the app's.
    private var ink: AnyShapeStyle {
        if isEnabled { return AnyShapeStyle(role.ink) }
        return role == .primary ? AnyShapeStyle(AvaTheme.secondary) : AnyShapeStyle(.foreground)
    }

    func body(content: Content) -> some View {
        let insets = role.isQuiet ? .zero : Self.insets
        content
            .fontWeight(role.isFilled ? .semibold : .medium)
            .foregroundStyle(ink)
            .underline(role == .quiet && withoutColor)
            .frame(minWidth: max(0, minSize.width - insets.width), maxWidth: maxWidth,
                   minHeight: minSize.height - insets.height)
            .contentShape(.rect)
    }
}

private struct ContentButtonShape: ViewModifier {
    let role: ContentButtonStyle.Role

    func body(content: Content) -> some View {
        content
            .buttonBorderShape(.roundedRectangle(radius: AvaTheme.buttonRadius))
            .controlSize(.regular)
            .tint(role.tint)
    }
}

extension View {
    /// - Parameter maxWidth: for a button that takes the width it is given, up to this.
    func contentButton(
        _ role: ContentButtonStyle.Role, minSize: CGSize = ContentButtonStyle.leastSize, maxWidth: CGFloat? = nil
    ) -> some View {
        buttonStyle(ContentButtonStyle(role: role, minSize: minSize, maxWidth: maxWidth))
    }

    /// The same look for a `Menu` or a `NavigationLink`, which get the system's style
    /// directly: this goes on the label, and `contentLink()` on the control.
    func contentLinkLabel(maxWidth: CGFloat? = nil) -> some View {
        modifier(ContentButtonLabel(role: .secondary, minSize: ContentButtonStyle.leastSize, maxWidth: maxWidth))
    }

    func contentLink() -> some View {
        menuStyle(.button).buttonStyle(.bordered).modifier(ContentButtonShape(role: .secondary))
    }
}
