import AVCore
import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// The waveform follows the levels only while it can be seen, and nobody can tell.
@MainActor
@Suite struct WaveformFollowingTests {
    private func bars(_ model: RecordModel) -> [Float] { (0..<model.waveform.count).map { model.waveform[$0] } }

    private func send(_ count: Int, from first: Int = 1, to recorder: ScriptedRecorder) {
        for index in first..<first + count { recorder.levels.send(AudioLevel(peak: Float(index) / 1_000, rms: 0)) }
    }

    /// Two screens on one recorder: one never leaves, the other does.
    private func pair() async -> (stays: RecordBench, stayer: LevelScreen, leaves: RecordBench) {
        let stays = RecordBench()
        await stays.follow()
        let stayer = await stays.showLevels()
        let leaves = RecordBench(recorder: stays.recorder)
        await leaves.model.activate()
        #expect(await eventually { await stays.recorder.statusStreams == 2 })
        await stays.model.startTapped()
        // The one without a screen asks where the new recording's levels begin.
        #expect(await eventually { leaves.model.display.waveform == .live && stays.recorder.levels.reads == 1 })
        return (stays, stayer, leaves)
    }

    @Test func nothingFollowsWhileTheScreenIsAwayAndStatusAndEventsStillArrive() async {
        let bench = await RecordBench.recording()
        #expect(bench.recorder.levels.followers == 0)
        let screen = await bench.showLevels()
        #expect(bench.recorder.levels.followers == 1)
        await screen.leave()
        #expect(await eventually { bench.recorder.levels.followers == 0 })

        var status = await bench.recorder.status()
        status.capturedDuration = 77
        status.audioArriving = false
        status.warnings = [.noAudioArriving]
        await bench.recorder.set(status)
        #expect(await eventually { bench.model.display.waveform == .noAudio && bench.model.shownStatus.capturedDuration == 77 })
        #expect(bench.model.display.line.text == "No audio arriving")
        #expect(bench.model.haptic.kind == .warning)
        bench.recorder.events.send(.interrupted)
        #expect(await eventually { bench.spoken.texts.contains { $0.hasPrefix("Recording interrupted") } })
        #expect(bench.recorder.levels.followers == 0)
    }

    @Test(arguments: [0, 3, 40, 100, 300])
    func afterComingBackItShowsWhatOneThatNeverLeftShows(missed: Int) async {
        let (stays, stayer, leaves) = await pair()
        var screen = await leaves.showLevels()
        send(30, to: stays.recorder)
        #expect(await eventually { bars(leaves.model)[0] == 0.03 && bars(stays.model)[0] == 0.03 })
        await screen.leave()
        send(missed, from: 31, to: stays.recorder)
        screen = await leaves.showLevels()
        send(5, from: 31 + missed, to: stays.recorder)
        let last = Float(35 + missed) / 1_000
        #expect(await eventually { bars(leaves.model)[0] == last && bars(stays.model)[0] == last })
        #expect(bars(leaves.model) == bars(stays.model))
        await screen.leave()
        await stayer.leave()
    }

    @Test func barsFromBeforeAPauseDoNotComeBackWithTheScreen() async throws {
        let (stays, stayer, leaves) = await pair()
        send(20, to: stays.recorder)
        #expect(await eventually { bars(stays.model)[0] == 0.02 })
        // Paused and resumed while the second screen is away.
        let reads = stays.recorder.levels.reads
        try await stays.recorder.pause()
        #expect(await eventually { leaves.model.display.waveform == .paused && stays.model.display.waveform == .paused })
        #expect(await eventually { stays.recorder.levels.reads > reads })
        try await stays.recorder.resume()
        #expect(await eventually { leaves.model.display.waveform == .live && stays.model.display.waveform == .live })
        send(4, from: 500, to: stays.recorder)
        let screen = await leaves.showLevels()
        #expect(await eventually { bars(leaves.model)[0] == 0.503 && bars(stays.model)[0] == 0.503 })
        #expect(bars(leaves.model) == bars(stays.model))
        #expect(bars(leaves.model).count { $0 > 0 } == 4)

        // The same while both look.
        try await stays.recorder.pause()
        #expect(await eventually { bars(leaves.model)[0] == 0 && bars(stays.model)[0] == 0 })
        await screen.leave()
        let again = await leaves.showLevels()
        #expect(bars(leaves.model).allSatisfy { $0 == 0 })
        try await stays.recorder.resume()
        send(2, from: 600, to: stays.recorder)
        #expect(await eventually { bars(leaves.model)[0] == 0.601 && bars(stays.model)[0] == 0.601 })
        #expect(bars(leaves.model) == bars(stays.model))
        #expect(bars(leaves.model).count { $0 > 0 } == 2)
        await again.leave()
        await stayer.leave()
    }

    @Test func aNewRecordingDoesNotShowTheLastOnesBars() async throws {
        let bench = await RecordBench.recording()
        send(50, to: bench.recorder)
        await bench.model.stop()
        let reads = bench.recorder.levels.reads
        await bench.model.startTapped()
        #expect(await eventually { bench.recorder.levels.reads > reads })
        let screen = await bench.showLevels()
        #expect(bars(bench.model).allSatisfy { $0 == 0 })
        send(1, from: 700, to: bench.recorder)
        #expect(await eventually { bars(bench.model)[0] == 0.7 })
        #expect(bars(bench.model).count { $0 > 0 } == 1)
        await screen.leave()
    }

    /// Its session is told only after the first sound, as on a busy device.
    @Test func theFirstLevelsOfANewRecordingAreShown() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdStart()
        let start = Task { await bench.model.startTapped() }
        #expect(await eventually { await bench.recorder.isHolding })
        #expect(bench.recorder.levels.reads == 1, "asked before the recorder starts")
        send(5, to: bench.recorder)
        await bench.recorder.release()
        await start.value
        #expect(await eventually { bench.model.display.waveform == .live })
        let screen = await bench.showLevels()
        #expect(bars(bench.model).count { $0 > 0 } == 5)
        await screen.leave()
    }

    /// The first view ends a little after the second one began.
    @Test func aQuickReturnDrawsEachLevelOnce() async {
        let bench = await RecordBench.recording()
        let first = Task { await bench.model.followLevels() }
        #expect(await eventually { bench.model.levelsDrawn != nil })
        first.cancel()
        let second = Task { await bench.model.followLevels() }
        await first.value
        #expect(await eventually { bench.recorder.levels.followers == 1 })
        send(3, to: bench.recorder)
        #expect(await eventually { bars(bench.model)[0] == 0.003 })
        #expect(Array(bars(bench.model).prefix(4)) == [0.003, 0.002, 0.001, 0])
        second.cancel()
        await second.value
    }

    // MARK: On the real screen

    @MainActor @Observable
    final class Stage {
        var tab = AppTab.record
        var phase = ScenePhase.active
    }

    private struct Tabs: View {
        @Bindable var stage: Stage
        let model: RecordModel
        var body: some View {
            TabView(selection: $stage.tab) {
                Tab("Record", systemImage: "waveform", value: AppTab.record) { RecordScreen(model: model) }
                Tab("Settings", systemImage: "gearshape", value: AppTab.settings) { Text(verbatim: "Other") }
            }
            .environment(\.scenePhase, stage.phase)
        }
    }

    @Test(.oneAtATimeOnScreen) func theScreenFollowsOnlyWhileItIsVisibleAndActive() async throws {
        let bench = await RecordBench.recording()
        let levels = bench.recorder.levels
        let stage = Stage()
        let script = SettingsScript(authenticator: ScriptedAuthenticator(answers: [.success])) { $0.appLockEnabled = true }
        let hosted = try Hosted(
            Tabs(stage: stage, model: bench.model)
                .environment(NeedsAttentionModel(services: bench.services))
                .environment(bench.services).environment(bench.preferences)
                .environment(script.dependencies)
        )
        // The app lock covers it.
        #expect(script.dependencies.appLock.isLocked)
        try await Task.sleep(for: .milliseconds(200))
        #expect(levels.followers == 0)
        await script.dependencies.appLock.unlock()
        #expect(!script.dependencies.appLock.isLocked)
        #expect(await eventually { levels.followers == 1 })

        for away in [ScenePhase.inactive, .background] {
            stage.phase = away
            #expect(await eventually { levels.followers == 0 })
            stage.phase = .active
            #expect(await eventually { levels.followers == 1 })
        }
        stage.tab = .settings
        #expect(await eventually { levels.followers == 0 })
        // Coming to the front on another tab is no reason either.
        stage.phase = .background
        stage.phase = .active
        try await Task.sleep(for: .milliseconds(200))
        #expect(levels.followers == 0)
        send(10, to: bench.recorder)
        stage.tab = .record
        #expect(await eventually { levels.followers == 1 && bars(bench.model)[0] == 0.01 })
        #expect(bars(bench.model).count { $0 > 0 } == 10)
        withExtendedLifetime(hosted) {}
    }
}
