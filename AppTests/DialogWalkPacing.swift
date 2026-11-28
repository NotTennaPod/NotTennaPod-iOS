import UIKit

/// A dialog walk's pacing (the pattern of `GlobalDownloadSettingsViewTests`): its first presentation and dismissal run
/// as a person sees them, animated; every later round trip checks the same choices, saved values and callbacks without
/// UIKit's animation time. `restore()` (in a `defer`) puts the process's animation setting back, also when the walk throws.
@MainActor final class DialogWalkPacing {
    private let animations = UIView.areAnimationsEnabled
    private var firstEnded = false
    /// The first round trip has ended (presented and dismissed, animated): the rest go without animation time.
    func firstRoundTripEnded() {
        guard !firstEnded else { return }
        firstEnded = true
        UIView.setAnimationsEnabled(false)
    }
    func restore() { UIView.setAnimationsEnabled(animations) }
}
