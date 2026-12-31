/// The steps of the first setup, in their order. The names are stored.
enum SetupStep: String, CaseIterable, Hashable, Sendable {
    case language, speech, speakers, tryOut, summaries

    var next: SetupStep? {
        let all = Self.allCases
        return all.firstIndex(of: self).flatMap { $0 + 1 < all.count ? all[$0 + 1] : nil }
    }

    /// From 1.
    var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }
}
