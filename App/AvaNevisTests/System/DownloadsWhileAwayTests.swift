import SwiftUI
import Testing
@testable import AvaNevis

@MainActor @Suite struct DownloadsWhileAwayTests {
    @MainActor private final class Store {
        var left: [Int: Bool] = [:]
        var goneOn = 0
        func downloads() -> DownloadsWhileAway {
            DownloadsWhileAway(setLeft: { self.left[$1] = $0 }, goOn: { self.goneOn += 1 })
        }
    }

    @Test func itGoesOnOnceWhenTheAppIsOnScreenAndTheLaunchIsSettled() async {
        for isActiveFirst in [true, false] {
            let store = Store()
            let downloads = store.downloads()
            if isActiveFirst { downloads.phaseChanged(to: .active) } else { downloads.launchIsSettled() }
            await Task.yield()
            #expect(store.goneOn == 0)
            if isActiveFirst { downloads.launchIsSettled() } else { downloads.phaseChanged(to: .active) }
            #expect(await eventually { store.goneOn == 1 })
            downloads.phaseChanged(to: .background)
            downloads.phaseChanged(to: .active)
            #expect(await eventually { store.left.count == 3 })
            #expect(store.goneOn == 1)
        }
    }

    @Test func aStartInTheBackgroundGoesOnWithNothing() async {
        let store = Store()
        let downloads = store.downloads()
        downloads.phaseChanged(to: .background)
        downloads.launchIsSettled()
        downloads.phaseChanged(to: .inactive)
        #expect(await eventually { store.left == [1: true] })
        #expect(store.goneOn == 0)
    }

    @Test func eachChangeHasItsPlaceInTheOrder() async {
        let store = Store()
        let downloads = store.downloads()
        for phase in [ScenePhase.active, .inactive, .background, .inactive, .active] { downloads.phaseChanged(to: phase) }
        #expect(await eventually { store.left == [1: false, 2: true, 3: false] })
    }
}
