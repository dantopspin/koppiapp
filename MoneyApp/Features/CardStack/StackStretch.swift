import Observation
import CoreGraphics

/// How far Today is pulled down past its top, in points. Written by Today's scroll
/// view every frame of a pull; read only by the card stack, so a pull reruns the
/// stack's body and nothing else on the page.
@MainActor
@Observable
final class StackStretch {
    var offset: CGFloat = 0
    var isInteracting = false
}
