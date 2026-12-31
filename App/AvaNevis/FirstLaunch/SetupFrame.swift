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
    @State private var reveal = SetupReveal()
    @State private var download = SetupDownload()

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
                    }
                    content
                    if footerScrolls { footer }
                }
                .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .environment(reveal)
            .environment(download)
            .onChange(of: reveal.count) {
                // Otherwise its beginning and the button are in view already, and nothing moves.
                guard isLarge, let model = reveal.model else { return }
                // From its start: the size comes before the button. After the layout that has it.
                Task { withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(model, anchor: .top) } }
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
                if let action = action ?? download.action {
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

/// The button of the consent on a step. At the usual text sizes it stands at the page's lower
/// edge, above "Skip this step", and the card keeps the facts.
@MainActor
@Observable
final class SetupDownload {
    private(set) var action: SetupAction?
    @ObservationIgnored private var owner: UUID?

    func offer(_ action: SetupAction, by card: UUID) { (self.action, owner) = (action, card) }

    /// One card can come up before the one it replaces is gone.
    func withdraw(by card: UUID) { if owner == card { (action, owner) = (nil, nil) } }
}

extension EnvironmentValues {
    /// Where a step of the setup has the button of its own consent. `nil`: in the card.
    @Entry var consentFooter: SetupDownload?
}

/// Only for the consent on the step itself. A sheet opened from the step takes the surroundings
/// along, and its button would stand on the page behind it.
private struct ConsentInFooter: ViewModifier {
    @Environment(SetupDownload.self) private var download: SetupDownload?
    func body(content: Content) -> some View { content.environment(\.consentFooter, download) }
}

extension View {
    func consentInFooter() -> some View { modifier(ConsentInFooter()) }
}

/// Asks the page to bring the start of a `SetupConsent` into view.
@MainActor
@Observable
private final class SetupReveal {
    private(set) var model: ModelID?
    private(set) var count = 0

    func show(_ model: ModelID) { (self.model, count) = (model, count + 1) }
}

/// The consent for the model that was just chosen on the page, and then its progress.
struct SetupConsent: View {
    let model: ModelID
    var onAgree: () -> Void = {}
    @Environment(SetupReveal.self) private var reveal: SetupReveal?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.section) {
            DownloadSetup(
                model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences),
                showsHeading: false, showsPurpose: false, onConsent: { reveal?.show(model) }, onAgree: onAgree
            )
            .consentInFooter()
        }
        // Clear of the bar when the page goes there.
        .padding(.top, typeSize.isAccessibilitySize ? AvaTheme.inset : 0)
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
                // The circle says that the row can be chosen.
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? AvaTheme.accent : AvaTheme.secondary)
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
