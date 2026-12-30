#if BACKGROUND_TRIAL
import AVCore
import Foundation

/// The summary models of the background trial. See `TrialEngine`.
public enum SummaryTrial {
    /// - Parameter text: a transcript made for the trial.
    public static func apple(text: String) -> TrialEngine { engine("Apple’s summary model", AppleSummaryModel(), text) }

    public static func downloaded(models: any ModelSetupService, text: String) -> [TrialEngine] {
        DownloadedModelProfile.all.map { engine($0.name, DownloadedSummaryModel($0, files: models), text) }
    }

    private static func engine(_ name: String, _ model: any SummaryModel, _ text: String) -> TrialEngine {
        TrialEngine(
            name: name,
            missing: {
                let answer = await model.availability()
                return answer == .ready ? nil : "\(answer)"
            },
            load: { try await model.open() },
            round: { try await model.overview(of: [text], language: "en", as: .meeting, answerTokens: 200) },
            close: { await model.close() }
        )
    }
}
#endif
