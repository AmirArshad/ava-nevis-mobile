import AVCore
import SwiftUI

/// The button at the bottom of a step.
struct SetupAction {
    let title: String
    var isEnabled = true
    /// It only goes on, as "Skip this step" would.
    var onlyGoesOn = false
    let run: @MainActor () -> Void
}

/// Where the parts of a page's lower end stand. Pure, for the tests.
enum SetupFooter {
    /// Below the content instead of over it: the largest text needs the room, and a footer that
    /// takes half the page hides what it is about.
    static func scrolls(isLargeText: Bool, footer: CGFloat, page: CGFloat) -> Bool {
        isLargeText || page > 0 && footer > page / 2
    }
}

/// Where the page goes when a consent comes up, so that its button is in view and the bar does
/// not cut through the title. Pure, for the tests.
enum SetupPlace: Equatable {
    /// All of it is in view.
    case stays
    /// The end of the consent stands at the lower edge.
    case end
    /// The page begins below its title. `extra`: room it needs at its end for that.
    case belowTitle(extra: CGFloat)

    /// - Parameters:
    ///   - title: the lower edge of the title, like `end` from the top of the content.
    ///   - end: of the consent.
    ///   - content: the height of everything that scrolls, without extra room.
    ///   - page: the height in which it is seen.
    init(title: CGFloat, end: CGFloat, content: CGFloat, page: CGFloat) {
        let hidden = end - page
        if hidden <= 0 { self = .stays } else if hidden >= title { self = .end } else {
            self = .belowTitle(extra: max(0, title - (content - page)))
        }
    }
}

/// One step: a scrolling column, and at the bottom its one main button and the way past it. In
/// the first setup with the count and "Skip setup"; opened from Settings, alone, with neither.
struct SetupFrame<Content: View, Controls: View>: View {
    private let step: SetupStep
    private let title: String
    private let isOptional: Bool
    private let action: SetupAction?
    private let isLocked: Bool
    private let content: Content
    private let controls: Controls

    /// The first setup. `nil`: opened from Settings.
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var isTitleFocused: Bool
    @State private var pageHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    /// Of all that stays at the lower edge.
    @State private var lowerHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var titleEnd: CGFloat = 0
    @State private var reveal = SetupReveal()

    /// - Parameters:
    ///   - action: `nil` where the page's own button is in its content.
    ///   - isLocked: a recording is open. Nothing leads away from the page.
    ///   - controls: stay above the footer and never scroll.
    init(
        _ step: SetupStep, title: String, isOptional: Bool = false, action: SetupAction? = nil, isLocked: Bool = false,
        @ViewBuilder content: () -> Content, @ViewBuilder controls: () -> Controls
    ) {
        self.step = step
        self.title = title
        self.isOptional = isOptional
        self.action = action
        self.isLocked = isLocked
        self.content = content()
        self.controls = controls()
    }

    private var isLarge: Bool { typeSize.isAccessibilitySize }
    private var footerScrolls: Bool { SetupFooter.scrolls(isLargeText: isLarge, footer: footerHeight, page: pageHeight) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: AvaTheme.section) {
                    if flow != nil {
                        // The bar has no room for them at these sizes.
                        if isLarge, !isLocked {
                            ViewThatFits(in: .horizontal) {
                                HStack { count; Spacer(minLength: AvaTheme.gap); skipSetup.contentButton(.quiet) }
                                VStack(alignment: .leading, spacing: AvaTheme.gap) { count; skipSetup.contentButton(.quiet) }
                            }
                        }
                        heading
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SetupReveal.space)).maxY } action: { titleEnd = $0 }
                            .overlay(alignment: .bottom) {
                                Color.clear.frame(height: 1).alignmentGuide(.bottom) { $0[.top] }.id(SetupReveal.belowTitle)
                            }
                    }
                    content
                    if footerScrolls { footer }
                }
                .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                .padding()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .coordinateSpace(.named(SetupReveal.space))
                .padding(.bottom, reveal.extra)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .environment(reveal)
            .onChange(of: reveal.count) {
                guard let model = reveal.model else { return }
                // After the layout that has it.
                Task {
                    let place = SetupPlace(title: titleEnd, end: reveal.end, content: contentHeight, page: pageHeight - lowerHeight)
                    if case .belowTitle(let extra) = place {
                        reveal.extra = extra
                        // Its room has to be there before the page can go so far.
                        await Task.yield()
                    } else {
                        reveal.extra = 0
                    }
                    withAnimation(reduceMotion ? nil : .default) {
                        switch place {
                        case .stays: break
                        case .end: proxy.scrollTo(model, anchor: .bottom)
                        case .belowTitle: proxy.scrollTo(SetupReveal.belowTitle, anchor: .top)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                controls
                if !footerScrolls {
                    footer.frame(maxWidth: AvaTheme.columnWidth).padding().frame(maxWidth: .infinity)
                }
            }
            .background(AvaTheme.background)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { lowerHeight = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        .background(AvaTheme.background)
        // Also the name in the menu of the back button.
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isLocked)
        .toolbar {
            if flow != nil {
                ToolbarItem(placement: .principal) {
                    if isLarge || isLocked { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) } else { count }
                }
                if !isLarge, !isLocked { ToolbarItem(placement: .primaryAction) { skipSetup } }
            }
        }
        .onAppear { if flow != nil { isTitleFocused = true } }
    }

    private var count: some View {
        Text("\(step.number) of \(SetupStep.allCases.count)")
            .font(AvaTheme.metadata)
            .foregroundStyle(AvaTheme.secondary)
            .accessibilityLabel("Step \(step.number) of \(SetupStep.allCases.count)")
    }

    private var skipSetup: some View { Button("Skip setup") { flow?.finish() } }

    private var heading: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            // The largest text needs the whole width for its words.
            let line = isLarge
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: AvaTheme.gap)) : AnyLayout(HStackLayout(spacing: AvaTheme.groupGap))
            line {
                BrandMark(size: 34, limit: 44, relativeTo: .largeTitle)
                Text(verbatim: title)
                    .font(AvaTheme.pageTitle)
                    // Any larger, "transcription" would break inside the word on a small phone.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .foregroundStyle(AvaTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
            }
            if isOptional { Text("Optional").font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary) }
        }
    }

    @ViewBuilder private var footer: some View {
        // Its room stays while a recording is open, so that Stop comes where Record was.
        if !isLocked || !isLarge {
            VStack(spacing: AvaTheme.gap) {
                if let action {
                    main(action, .primary)
                } else if flow == nil {
                    // The card above has the main button, or there is nothing left to do.
                    main(SetupAction(title: String(localized: "Done")) { dismiss() }, .secondary)
                }
                if let flow, action?.onlyGoesOn != true {
                    Button("Skip this step") { flow.next(from: step) }
                        .contentButton(.quietest, maxWidth: .infinity)
                }
            }
            .opacity(isLocked ? 0 : 1)
            .disabled(isLocked)
            .accessibilityHidden(isLocked)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
    }

    private func main(_ action: SetupAction, _ role: ContentButtonStyle.Role) -> some View {
        Button(action: action.run) { Text(verbatim: action.title) }
            .contentButton(role, minSize: RecordControls.soleSize, maxWidth: .infinity)
            .disabled(!action.isEnabled)
    }
}

extension SetupFrame where Controls == EmptyView {
    init(
        _ step: SetupStep, title: String, isOptional: Bool = false, action: SetupAction? = nil, @ViewBuilder content: () -> Content
    ) {
        self.init(step, title: title, isOptional: isOptional, action: action, content: content) { EmptyView() }
    }
}

/// Asks the page to bring the end of a `SetupConsent` into view.
@MainActor
@Observable
private final class SetupReveal {
    nonisolated static let space = "setup"
    nonisolated static let belowTitle = "belowTitle"

    private(set) var model: ModelID?
    private(set) var count = 0
    /// The lower edge of the consent, from the top of the content.
    var end: CGFloat = 0
    /// Room at the end of the page, only while the consent is there.
    var extra: CGFloat = 0

    func show(_ model: ModelID) { (self.model, count) = (model, count + 1) }
}

/// The consent for the model that was just chosen on the page, and then its progress. The end
/// of its card has the button, and comes into view with it.
struct SetupConsent: View {
    let model: ModelID
    var onAgree: () -> Void = {}
    @Environment(SetupReveal.self) private var reveal: SetupReveal?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.section) {
            DownloadSetup(
                model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences),
                showsHeading: false, showsPurpose: false, onConsent: { reveal?.show(model) }, onAgree: onAgree
            )
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SetupReveal.space)).maxY } action: { reveal?.end = $0 }
        .onDisappear { reveal?.extra = 0 }
        .id(model)
    }
}

/// Goes on to the next step, or back to Settings from a step that was opened alone.
struct SetupAdvance {
    let flow: SetupFlow?
    let dismiss: DismissAction

    @MainActor func callAsFunction(from step: SetupStep) {
        if let flow { flow.next(from: step) } else { dismiss() }
    }

    /// The button of a step with nothing left to do.
    @MainActor func action(from step: SetupStep) -> SetupAction {
        let isEnd = flow == nil || step.next == nil
        return SetupAction(title: isEnd ? String(localized: "Done") : String(localized: "Continue"), onlyGoesOn: true) { self(from: step) }
    }
}

/// Rows of one choice in a card.
struct SetupCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap, content: content)
            .padding(AvaTheme.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .noticeShell()
            .accessibilityElement(children: .contain)
    }
}

/// A row that is chosen with a tap and stays where it is.
struct SetupChoice<Mark: View>: View {
    let title: String
    var detail: String?
    let isSelected: Bool
    let choose: () -> Void
    @ViewBuilder let mark: () -> Mark

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).foregroundStyle(AvaTheme.ink)
                    if let detail { Text(verbatim: detail).font(.footnote).foregroundStyle(AvaTheme.secondary) }
                    mark().font(AvaTheme.metadata)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: AvaTheme.gap)
                // Keeps its room, so that no name wraps differently once it is chosen.
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(AvaTheme.accent)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension SetupChoice where Mark == EmptyView {
    init(title: String, detail: String? = nil, isSelected: Bool, choose: @escaping () -> Void) {
        self.init(title: title, detail: detail, isSelected: isSelected, choose: choose) { EmptyView() }
    }
}
