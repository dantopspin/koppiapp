import SwiftUI
import UIKit

struct RaisedCardPan: UIGestureRecognizerRepresentable {
    enum Event {
        case began(CardStackPhysics.GestureAxis, CGSize)
        case changed(CGSize)
        case ended(CGSize, CGSize)
        case cancelled
    }

    var isEnabled: Bool
    var allowsHorizontal: Bool
    let onEvent: @MainActor (Event) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator
        context.coordinator.allowsHorizontal = allowsHorizontal
        pan.isEnabled = isEnabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.allowsHorizontal = allowsHorizontal
        if pan.isEnabled != isEnabled { pan.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // The card itself rotates, so measuring in its local transformed frame
        // creates feedback jitter. Window coordinates remain stationary.
        let space = pan.view?.window
        let p = pan.translation(in: space)
        let delta = CGSize(width: p.x, height: p.y)
        switch pan.state {
        case .began:
            if let axis = context.coordinator.axis { onEvent(.began(axis, delta)) }
        case .changed:
            onEvent(.changed(delta))
        case .ended:
            let velocity = pan.velocity(in: space)
            let projected = CGSize(width: p.x + velocity.x * 0.12, height: p.y + velocity.y * 0.12)
            onEvent(.ended(delta, projected))
            context.coordinator.axis = nil
        case .cancelled, .failed:
            onEvent(.cancelled)
            context.coordinator.axis = nil
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var allowsHorizontal = true
        var axis: CardStackPhysics.GestureAxis?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let p = pan.translation(in: pan.view?.window)
            let v = pan.velocity(in: pan.view?.window)
            // UIKit has already passed its movement threshold. Velocity supplies
            // direction if translation is still just below our intent threshold.
            let candidate = CardStackPhysics.gestureAxis(dx: p.x, dy: p.y)
                ?? (max(abs(p.x), abs(p.y)) < 8
                    ? CardStackPhysics.gestureAxis(dx: v.x, dy: v.y) : nil)
            guard let candidate, candidate != .horizontal || allowsHorizontal else {
                axis = nil
                return false
            }
            axis = candidate
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            // Give the card first refusal only against an enclosing scroll pan.
            // If this is an upward scroll or ambiguous movement, shouldBegin fails.
            guard let scroll = other.view as? UIScrollView,
                  other === scroll.panGestureRecognizer,
                  let cardView = gestureRecognizer.view else { return false }
            return cardView.isDescendant(of: scroll)
        }
    }
}

struct TouchLean: UIGestureRecognizerRepresentable {
    /// Contact feedback is immediate through the card Button; this brief hold
    /// distinguishes intentional material manipulation from taps and scrolling.
    static let liftDelay = 0.18
    var isEnabled = true
    let onLift: @MainActor () -> Void
    let onChange: @MainActor (CGPoint?) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = Self.liftDelay
        recognizer.allowableMovement = 10
        recognizer.cancelsTouchesInView = true
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        if recognizer.isEnabled != isEnabled { recognizer.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began:
            onLift()
            onChange(context.converter.localLocation)
        case .changed:
            onChange(context.converter.localLocation)
        default:
            onChange(nil)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Alongside everything while waiting (taps, the press scale, the scroll).
        /// Once lifted, not alongside a pan: the page holds still while you tilt.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(gestureRecognizer.state == .began || gestureRecognizer.state == .changed) || !(other is UIPanGestureRecognizer)
        }
    }
}
