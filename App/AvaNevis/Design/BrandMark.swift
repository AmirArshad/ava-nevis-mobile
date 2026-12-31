import SwiftUI

/// The star with the sound wave cut through it, without the tile it has on the Home Screen.
/// Decoration: a name or a heading always stands with it.
///
/// Only where the app speaks as itself: page titles, the steps of the first setup, an empty Library, the
/// cover of the lock, About. Never on a control, a row, a notice or behind the trace.
struct BrandMark: View {
    /// At the default text size.
    let size: CGFloat
    private let limit: CGFloat
    @ScaledMetric private var scale: CGFloat = 1

    /// - Parameter limit: the most it grows to with the text.
    init(size: CGFloat, limit: CGFloat? = nil, relativeTo style: Font.TextStyle = .body) {
        self.size = size
        self.limit = limit ?? size * 1.25
        _scale = ScaledMetric(wrappedValue: 1, relativeTo: style)
    }

    var body: some View {
        let side = min(limit, size * scale)
        // The facets and the thin wave are lost at the size of a line of text.
        Image(side <= 28 ? .markCompact : .mark)
            .resizable()
            .interpolation(.high)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The title of a tab, with the mark before it. The system places, collapses and speaks
    /// it like any other.
    /// - Parameters:
    ///   - spaceBelow: more room before what the bar itself has below a large title.
    ///   - inline: in the bar also where the window is narrow.
    func brandedTitle(
        _ title: LocalizedStringResource, spaceBelow: CGFloat = 0, inline: Bool = false
    ) -> some View {
        modifier(BrandedTitleBar(title: title, spaceBelow: spaceBelow, inline: inline))
    }
}

/// A large title sits at the window's edge, away from a centred column. On a wide screen the
/// title goes into the bar.
private struct BrandedTitleBar: ViewModifier {
    let title: LocalizedStringResource
    let spaceBelow: CGFloat
    let inline: Bool
    @Environment(\.horizontalSizeClass) private var width

    func body(content: Content) -> some View {
        let isInline = inline || width == .regular
        content
            .navigationTitle(Text(title))
            .navigationBarTitleDisplayMode(isInline ? .inline : .automatic)
            .toolbar {
                // An item for the small title is shown beside a large one too. So under a
                // large title, the small one that follows it on scrolling is the system's.
                if isInline {
                    ToolbarItem(placement: .title) { BrandedTitle(title: title, isLarge: false) }
                } else {
                    ToolbarItem(placement: .largeTitle) {
                        BrandedTitle(title: title, isLarge: true).padding(.bottom, spaceBelow)
                    }
                }
            }
    }
}

private struct BrandedTitle: View {
    let title: LocalizedStringResource
    let isLarge: Bool

    var body: some View {
        HStack(spacing: isLarge ? 10 : 6) {
            BrandMark(size: isLarge ? 34 : 20, limit: isLarge ? 44 : 24, relativeTo: isLarge ? .largeTitle : .headline)
            Text(title)
                .font(isLarge ? AvaTheme.pageTitle : AvaTheme.smallPageTitle)
                .foregroundStyle(AvaTheme.ink)
                .lineLimit(1)
        }
        .frame(maxWidth: isLarge ? .infinity : nil, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
