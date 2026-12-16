import Foundation
import Observation
import SwiftUI

/// Renderer-independent deck interaction state. Selection and transforms update
/// together; the new UI supplies the card faces, sizes, spacing and accessibility.
@MainActor @Observable
final class CardStackInteraction<ID: Hashable> {
    private(set) var raised: ID?
    private(set) var dismissDragY: CGFloat = 0
    private(set) var flipAngle: Double = 0
    private(set) var flipBaseAngle: Double = 0
    private(set) var activeGestureAxis: CardStackPhysics.GestureAxis?
    @ObservationIgnored private var dragOriginAngle: Double = 0
    @ObservationIgnored let flipPresentation = CardTurnPresentation()
    private(set) var assembly = 0
    private(set) var hits: [ID: Int] = [:]
    private(set) var frontHits = 0
    var reduceMotion = false {
        didSet {
            if reduceMotion && !oldValue {
                withoutAnimation {
                    let rest = CardStackPhysics.nearestRestingAngle(flipAngle)
                    flipAngle = rest
                    flipBaseAngle = rest
                    flipPresentation.record(rest)
                    dismissDragY = 0
                    activeGestureAxis = nil
                    dragOriginAngle = 0
                }
            }
        }
    }

    var raiseProgress: CGFloat {
        raised == nil ? 0 : CardStackPhysics.dismissProgress(dragY: dismissDragY)
    }

    func select(_ target: ID?) {
        guard raised != target else { return }
        settle {
            resetInteraction()
            raised = target
        }
    }

    func tap(_ id: ID) {
        guard activeGestureAxis == nil else { return }
        select(raised == id ? nil : id)
    }

    func toggleFlip() {
        guard raised != nil, activeGestureAxis == nil else { return }
        settleFlip(at: CardStackPhysics.oppositeFaceTarget(settled: flipBaseAngle,
                                                          presentation: flipPresentation.angle))
    }

    func handlePan(_ event: RaisedCardPan.Event, for id: ID, canFlip: Bool) {
        guard raised == id else { return }
        switch event {
        case .began(let axis, let translation):
            guard activeGestureAxis == nil else { return }
            guard axis != .horizontal || (canFlip && !reduceMotion) else { return }
            activeGestureAxis = axis
            if axis == .horizontal {
                dragOriginAngle = flipPresentation.angle
                trackFlip(translation.width)
            } else { dismissDragY = max(0, translation.height) }
        case .changed(let translation):
            switch activeGestureAxis {
            case .horizontal where canFlip && !reduceMotion: trackFlip(translation.width)
            case .vertical: dismissDragY = max(0, translation.height)
            default: break
            }
        case .ended(let translation, let projected):
            let axis = activeGestureAxis
            activeGestureAxis = nil
            switch axis {
            case .horizontal where canFlip && !reduceMotion:
                let current = dragOriginAngle + Double(translation.width)
                let base = CardStackPhysics.nearestRestingAngle(dragOriginAngle)
                settleFlip(at: CardStackPhysics.snappedFlipAngle(current: current,
                    predictedEndWidth: projected.width, baseAngle: base))
            case .vertical:
                if CardStackPhysics.shouldDismiss(dragY: translation.height, predictedEndY: projected.height) {
                    select(nil)
                } else { settle { dismissDragY = 0 } }
            default: settle { dismissDragY = 0 }
            }
        case .cancelled:
            let axis = activeGestureAxis
            activeGestureAxis = nil
            if axis == .horizontal { settleFlip(at: flipBaseAngle) }
            settle { dismissDragY = 0 }
        }
    }

    /// Renderer records the current interpolated angle through flipPresentation.
    /// A new drag interrupts the actual rendered angle, not the old spring target.
    private func trackFlip(_ width: CGFloat) {
        guard width.isFinite else { return }
        withoutAnimation { flipAngle = dragOriginAngle + Double(width) }
        flipPresentation.record(flipAngle)
    }

    private func settleFlip(at angle: Double) {
        settle {
            flipAngle = angle
            flipBaseAngle = angle
        }
        if reduceMotion { flipPresentation.record(angle) }
    }

    func resetInteraction() {
        dismissDragY = 0
        flipAngle = 0
        flipBaseAngle = 0
        activeGestureAxis = nil
        dragOriginAngle = 0
        flipPresentation.record(0)
    }

    func assemble() { assembly &+= 1 }

    func registerImpact(on id: ID) {
        hits[id, default: 0] &+= 1
        frontHits &+= 1
    }

    func raisedOffset(restTop: CGFloat) -> CGFloat {
        max(0, dismissDragY * 0.45 - restTop * (1 - raiseProgress))
    }

    var raisedScale: CGFloat { 1 - (1 - raiseProgress) * 0.03 }

    private func settle(_ changes: () -> Void) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.12), changes)
    }

    private func withoutAnimation(_ changes: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, changes)
    }
}
