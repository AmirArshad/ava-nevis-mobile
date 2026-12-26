/// Passes on whether the app is on screen, one change after the other.
///
/// Every change comes in a task of its own, and what it is passed on to can take a while. Side
/// by side, a late "off screen" could overtake the "on screen" after it, and the work would
/// stand still in front of the user; the other way round it would run where the system forbids it.
@MainActor
final class AppActivity {
    private let pass: (Bool) async -> Void
    private var next: Bool?
    private var isPassing = false

    init(pass: @escaping (Bool) async -> Void) { self.pass = pass }

    /// Only the latest state counts: one that was over before its turn is left out.
    func changed(to isActive: Bool) async {
        next = isActive
        guard !isPassing else { return }
        isPassing = true
        defer { isPassing = false }
        while let state = next {
            next = nil
            await pass(state)
        }
    }
}
