import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite struct TextStateTests {
    @Test func aDownloadNobodyAgreedToNeverSoundsUnderWay() {
        for state in [nil, ModelSetupState.notInstalled] {
            let shown = TextState(asset: state, language: "en-GB", bytes: 632_169_729)
            #expect(shown == .setUp(language: "en-GB", bytes: 632_169_729, isUpdate: false))
            #expect(shown?.needsPerson == true && shown?.isDownload == false)
            let line = shown?.line(device: "iPhone") ?? ""
            #expect(line.contains("English") && line.contains("632") && !line.contains("Parakeet"))
        }
    }

    @Test func aDownloadUnderWayIsShownForAWaitingJob() {
        let download = TextState(asset: .downloading(receivedBytes: 3, totalBytes: 10, fraction: 0.3), language: "en", bytes: 10)
        #expect(TextState(job: .waiting(.needsModelSetup), wait: nil, download: download) == .downloading(language: "en", fraction: 0.3))
        // The queue names the missing model as its own reason too.
        #expect(TextState(job: .waiting(.queued), wait: .needsModel(nil), download: download) == .downloading(language: "en", fraction: 0.3))
        // Its files have just come: nobody has to do anything.
        #expect(TextState(job: .waiting(.needsModelSetup), wait: nil, download: nil) == .waiting(.checkingModel))
    }

    @Test func aJobSaysWhyItWaits() {
        #expect(TextState(job: .waiting(.deviceBusy), wait: .lowPower, download: nil) == .waiting(.lowPower))
        #expect(TextState(job: .waiting(.queued), wait: nil, download: nil) == .waiting(.turn))
        #expect(TextState(job: .waiting(.appNotActive), wait: nil, download: nil) == .waiting(.leftApp))
        #expect(TextState(job: .running(fraction: 0.38), wait: nil, download: nil).fraction == 0.38)
    }

    @Test func aFinishedDownloadStandsInTheWayOfNothing() {
        #expect(TextState(asset: .ready, language: "en", bytes: 1) == nil)
        #expect(TextState(asset: .preparing, language: "en", bytes: 1) == nil)
    }

    @Test func theStepsKeepTheirOrder() {
        #expect(SetupStep.allCases.map(\.rawValue) == ["language", "speech", "speakers", "tryOut", "summaries"])
        #expect(SetupStep.tryOut.next == .summaries && SetupStep.summaries.next == nil && SetupStep.tryOut.number == 4)
    }
}
