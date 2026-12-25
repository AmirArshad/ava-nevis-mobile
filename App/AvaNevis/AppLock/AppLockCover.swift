import AVCore
import SwiftUI

extension View {
    /// Put once on the root of every window. Covers the window while the app is
    /// locked, and while the window is inactive (the app switcher) when the lock
    /// is on. Needs `AppServices` and `SettingsDependencies` in the environment.
    func appLock() -> some View { modifier(AppLockModifier()) }
}

private struct AppLockModifier: ViewModifier {
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @State private var presenter = AppLockPresenter()

    func body(content: Content) -> some View {
        let lock = dependencies.appLock
        content
            // The cover window stands above. This keeps a locked app's content out
            // of the first frame of a launch and out of VoiceOver.
            .opacity(lock.isLocked ? 0 : 1)
            .accessibilityHidden(lock.isLocked)
            .background(WindowSceneReader { presenter.attach(to: $0, lock: lock) })
            .onChange(of: lock.isLocked) { presenter.update() }
            .task {
                for await status in await services.recorder.statusStream() { lock.recorderStatus = status }
            }
    }
}

/// Shows the cover in a window of its own: a view inside the app's window would
/// lie under sheets, dialogs and the share sheet, and leave their content
/// readable. It listens to the scene directly because the system takes the app
/// switcher's picture right after these calls.
@MainActor
final class AppLockPresenter: NSObject {
    private weak var scene: UIWindowScene?
    private weak var previousKeyWindow: UIWindow?
    private var lock: AppLockController?
    private var window: UIWindow?
    /// The window is inactive, for example in the app switcher.
    private var isAway = false

    func attach(to scene: UIWindowScene, lock: AppLockController) {
        guard self.scene !== scene else { return }
        detach()
        self.scene = scene
        self.lock = lock
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willDeactivate), name: UIScene.willDeactivateNotification, object: scene)
        center.addObserver(self, selector: #selector(didActivate), name: UIScene.didActivateNotification, object: scene)
        center.addObserver(self, selector: #selector(didEnterBackground), name: UIScene.didEnterBackgroundNotification, object: scene)
        center.addObserver(self, selector: #selector(willEnterForeground), name: UIScene.willEnterForegroundNotification, object: scene)
        center.addObserver(self, selector: #selector(didDisconnect), name: UIScene.didDisconnectNotification, object: scene)
        if scene.activationState != .background { lock.windowEntered(ObjectIdentifier(scene)) }
        update()
        if scene.activationState == .foregroundActive { didActivate() }
    }

    func update() {
        guard let lock, let scene else { return }
        guard lock.isLocked || isAway else { return hide() }
        if window == nil {
            let cover = UIWindow(windowScene: scene)
            cover.windowLevel = .alert + 1
            let host = UIHostingController(rootView: AppLockCover(lock: lock))
            host.view.backgroundColor = UIColor(resource: .background)
            cover.rootViewController = host
            cover.accessibilityViewIsModal = true
            window = cover
        }
        window?.isHidden = false
        if lock.isLocked, window?.isKeyWindow == false {
            // Takes the keyboard and keyboard shortcuts away from the app below.
            previousKeyWindow = scene.keyWindow
            for other in scene.windows where other !== window { other.endEditing(true) }
            window?.makeKey()
        }
    }

    private func hide() {
        guard let window else { return }
        let wasKey = window.isKeyWindow
        window.isHidden = true
        window.rootViewController = nil
        self.window = nil
        if wasKey { previousKeyWindow?.makeKey() }
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        if let scene { lock?.windowLeft(ObjectIdentifier(scene)) }
        hide()
        scene = nil
    }

    @objc private func willDeactivate() {
        guard let lock, lock.isEnabled else { return }
        isAway = true
        update()
    }

    @objc private func didActivate() {
        isAway = false
        update()
        guard let lock else { return }
        Task { await lock.promptOnce() }
    }

    @objc private func didEnterBackground() {
        if let scene { lock?.windowLeft(ObjectIdentifier(scene)) }
    }

    @objc private func willEnterForeground() {
        if let scene { lock?.windowEntered(ObjectIdentifier(scene)) }
        update()
    }

    @objc private func didDisconnect() { detach() }
}

/// Reports the window scene as soon as the view is in a window.
private struct WindowSceneReader: UIViewRepresentable {
    let found: @MainActor (UIWindowScene) -> Void

    final class Reader: UIView {
        var found: (@MainActor (UIWindowScene) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { found?(scene) }
        }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.found = found
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Reader, context: Context) { view.found = found }
}

struct AppLockCover: View {
    let lock: AppLockController

    var body: some View {
        ScrollView {
            VStack(spacing: AvaTheme.section) {
                Image(systemName: "lock.fill")
                    .font(.largeTitle).foregroundStyle(AvaTheme.accent)
                    .accessibilityHidden(true)
                Text(lock.isLocked ? "AvaNevis is locked" : "AvaNevis")
                    .font(.title2.bold()).foregroundStyle(AvaTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                if let recording = CoverRecordingStatus(lock.recorderStatus) {
                    VStack(spacing: AvaTheme.gap) {
                        StatusLine(text: recording.text, tone: recording.tone, symbol: recording.symbol).font(.headline)
                        RecordingTimer(seconds: recording.elapsed)
                        if lock.isLocked {
                            Text("Unlock to stop or change it.").foregroundStyle(AvaTheme.secondary)
                        }
                    }
                }
                if lock.isLocked {
                    if let message = lock.message { StatusLine(text: message, tone: .warning) }
                    Button { Task { await lock.unlock() } } label: {
                        Label("Unlock", systemImage: "lock.open")
                            .frame(maxWidth: 280, minHeight: AvaTheme.target)
                            .foregroundStyle(AvaTheme.background)
                    }
                    .buttonStyle(.borderedProminent).tint(AvaTheme.accent)
                    .disabled(lock.isAuthenticating)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 540).padding()
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .background(AvaTheme.background)
    }
}
