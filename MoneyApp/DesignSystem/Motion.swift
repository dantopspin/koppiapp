import SwiftUI

/// Koppi motion tokens (iOS 18+). Calm: no bounce, no stagger, no competing transitions.
///
/// Page pushes and sheets: keep the system default. Do not apply these to navigation.
/// Card-to-Edit-card zoom is the only zoom in the app.
enum Motion {
    /// Balances and amounts. Pair with `.contentTransition(.numericText(value:))`.
    static let number = Animation.smooth(duration: 0.25)
    /// Content swaps. Pair with `.transition(.opacity)`.
    static let fade = Animation.easeInOut(duration: 0.2)
    /// Chart appearance, period and filter changes.
    static let chart = Animation.easeInOut(duration: 0.3)
    /// Expand and collapse, including the card stack.
    static let expand = Animation.smooth(duration: 0.3)
}

extension View {
    /// For custom movement: with Reduce Motion on, the change is applied without animating.
    /// Opacity fades (`Motion.fade`) can stay as they are.
    func calmAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(CalmAnimation(animation: animation, value: value))
    }
}

private struct CalmAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}
