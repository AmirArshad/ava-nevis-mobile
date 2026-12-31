import AVCore
import Testing
@testable import AvaNevis

/// Record says before the recording that the Lock Screen will not show it.
@MainActor
@Suite struct LiveActivityOfferTests {
    private func bench(_ enabled: Bool?) async -> RecordBench {
        let bench = RecordBench(liveActivitiesEnabled: enabled)
        await bench.follow()
        return bench
    }

    @Test(arguments: [(false, true), (true, false), (nil, false)] as [(Bool?, Bool)])
    func itIsShownOnlyWhenTheyAreKnownToBeOff(enabled: Bool?, shown: Bool) async {
        #expect(await bench(enabled).model.showsLiveActivityOffer == shown)
    }

    @Test func itIsGoneWhileRecordingAndPausedAndBackAfterwards() async {
        let bench = await bench(false)
        await bench.model.startTapped()
        #expect(await eventually { bench.model.display.waveform == .live })
        #expect(!bench.model.showsLiveActivityOffer)
        await bench.model.togglePause()
        #expect(await eventually { bench.model.display.waveform == .paused })
        #expect(!bench.model.showsLiveActivityOffer)
        await bench.model.stop()
        #expect(await eventually { bench.model.showsLiveActivityOffer })
    }

    @Test func aRecordingStartsAllTheSame() async {
        let bench = await bench(false)
        await bench.model.startTapped()
        #expect(await bench.recorder.calls == ["start"])
        #expect(bench.model.startStep == nil)
    }

    /// The app is active again after a visit to Settings.
    @Test func itFollowsTheSwitchAfterComingBack() async {
        let bench = await bench(false)
        bench.liveActivities.isEnabled = true
        await bench.model.activate()
        #expect(!bench.model.showsLiveActivityOffer)
        bench.liveActivities.isEnabled = false
        await bench.model.activate()
        #expect(bench.model.showsLiveActivityOffer)
    }

    /// Settings beside the app, which stays active.
    @Test func itFollowsTheSwitchWhileTheAppStaysActive() async {
        let bench = await bench(false)
        let following = Task { await bench.model.followLiveActivities() }
        #expect(await eventually {
            bench.liveActivities.changes.send(true)
            return !bench.model.showsLiveActivityOffer
        })
        bench.liveActivities.changes.send(false)
        #expect(await eventually { bench.model.showsLiveActivityOffer })
        following.cancel()
        await following.value
    }
}
