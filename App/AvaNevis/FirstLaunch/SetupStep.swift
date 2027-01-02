/// The steps of the first setup, in their order. The names are stored.
enum SetupStep: String, CaseIterable, Hashable, Sendable {
    case language, speech, speakers, tryOut, summaries

    /// The three steps shown during first launch.
    static let firstLaunchSteps: [SetupStep] = [.language, .speech, .tryOut]

    var next: SetupStep? {
        let all = Self.allCases
        return all.firstIndex(of: self).flatMap { $0 + 1 < all.count ? all[$0 + 1] : nil }
    }

    /// From 1 across all five setup pages.
    var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// The next step in `firstLaunchSteps`, or `nil` at the end or outside first launch.
    var nextFirstLaunch: SetupStep? {
        guard let index = Self.firstLaunchSteps.firstIndex(of: self),
              index + 1 < Self.firstLaunchSteps.count
        else { return nil }
        return Self.firstLaunchSteps[index + 1]
    }

    /// From 1 within `firstLaunchSteps`, or `nil` for optional steps outside first launch.
    var firstLaunchNumber: Int? {
        Self.firstLaunchSteps.firstIndex(of: self).map { $0 + 1 }
    }
}
