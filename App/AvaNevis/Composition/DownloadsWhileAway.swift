import AVModels
import SwiftUI

/// Tells the model store whether the app is on screen, and goes on once with the downloads that
/// an earlier run of the app left.
@MainActor
final class DownloadsWhileAway {
    private let setLeft: (_ isLeft: Bool, _ order: Int) async -> Void
    private let goOn: () async -> Void
    /// Tasks do not start in the order in which they were made, so each change has a number.
    private var changes = 0
    private var isOnScreen = false
    private var mayGoOn = false
    private var hasGoneOn = false

    init(setLeft: @escaping (_ isLeft: Bool, _ order: Int) async -> Void, goOn: @escaping () async -> Void) {
        self.setLeft = setLeft
        self.goOn = goOn
    }

    convenience init(models: PinnedModelStore) {
        self.init(setLeft: { await models.setAppLeft($0, order: $1) }, goOn: { await models.continueWanted() })
    }

    /// The launch has done everything a recording needs.
    func launchIsSettled() {
        mayGoOn = true
        goOnOnce()
    }

    /// Only `.background` is leaving: an inactive app is still on screen, for example under Control Center.
    func phaseChanged(to phase: ScenePhase) {
        isOnScreen = phase == .active
        switch phase {
        case .active:
            tell(isLeft: false)
            goOnOnce()
        case .background:
            // Long enough to hand over what is missing.
            let time = BackgroundTime("Hand over downloads")
            tell(isLeft: true) { time.end() }
        default: break
        }
    }

    private func tell(isLeft: Bool, then done: @escaping () -> Void = {}) {
        changes += 1
        let order = changes
        Task {
            await setLeft(isLeft, order)
            done()
        }
    }

    /// Never at a start in the background: what is missing is checked and asked for on screen.
    private func goOnOnce() {
        guard mayGoOn, isOnScreen, !hasGoneOn else { return }
        hasGoneOn = true
        // Can take hours. Nothing waits for it.
        Task { await goOn() }
    }
}
