import AVCore
import AVModels
import Foundation
import Observation
import SwiftUI
import Testing
@testable import AvaNevis

/// How often whoever read this would have to draw again. It reads anew after each change.
@MainActor
final class Redraws {
    private(set) var count = 0
    private let read: @MainActor () -> Void

    init(_ read: @escaping @MainActor () -> Void) {
        self.read = read
        watch()
    }

    private func watch() {
        withObservationTracking { read() } onChange: { [weak self] in
            // Everything here is written on the main actor.
            MainActor.assumeIsolated {
                self?.count += 1
                self?.watch()
            }
        }
    }
}

private let parakeet = ModelCatalogue.parakeetV3
private let community = ModelCatalogue.speakers
private let nemotron = ModelCatalogue.speakersNemotron

private func arriving(_ bytes: Int64, _ fraction: Double) -> ModelSetupState {
    .downloading(receivedBytes: bytes, totalBytes: 600_000_000, fraction: fraction)
}

@Suite @MainActor struct DownloadRedrawTests {
    @Test func theLanguagePagesAndRowsHearOfAWholePercentAndNotOfBytes() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let assets = AssetStates()
        let following = Task { await assets.follow([.parakeet], services: script.services, speech: script.speech) }
        defer { following.cancel() }
        await script.models.set(arriving(252_600_000, 0.421), of: parakeet)
        #expect(await eventually { assets.states[.parakeet] == arriving(252_600_000, 0.421) })
        let redraws = Redraws { _ = assets.states; _ = assets.partly }
        for step in 2...4 { await script.models.set(arriving(252_600_000 + Int64(step) * 100_000, 0.42 + Double(step) / 10_000), of: parakeet) }
        await script.models.set(arriving(258_000_000, 0.43), of: parakeet)
        #expect(await eventually { assets.progress(of: .parakeet) == 0.43 })
        #expect(redraws.count == 1)
        for (count, state) in [
            (2, ModelSetupState.waiting(.waitingForWiFi)), (3, .verifying),
            (4, .failed(code: "X", message: "No.")), (5, .failed(code: "X", message: "Still no.")), (6, .ready),
        ] {
            await script.models.set(state, of: parakeet)
            #expect(await eventually { assets.states[.parakeet] == state })
            #expect(redraws.count == count)
        }
    }

    /// Before anything is measured the words are without a number; the first one is news.
    @Test func theFirstMeasureIsHeardOfAlthoughItStillReadsZero() async {
        let script = SettingsScript(models: ScriptedModelStore(separate: [:]))
        let assets = AssetStates()
        let following = Task { await assets.follow([.parakeet], services: script.services, speech: script.speech) }
        defer { following.cancel() }
        await script.models.set(arriving(0, 0), of: parakeet)
        #expect(await eventually { assets.states[.parakeet] == arriving(0, 0) })
        await script.models.set(arriving(1_000_000, 0.001), of: parakeet)
        #expect(await eventually { assets.progress(of: .parakeet) == 0.001 })
    }
}
