import Foundation
import CoreGraphics

enum CardStackPhysics {
    enum GestureAxis: Equatable {
        case horizontal
        case vertical
    }

    static func gestureAxis(dx: CGFloat, dy: CGFloat) -> GestureAxis? {
        guard dx.isFinite, dy.isFinite else { return nil }
        if abs(dx) >= 8 && abs(dx) > abs(dy) * 1.35 {
            return .horizontal
        }
        if dy >= 10 && dy > abs(dx) * 1.25 {
            return .vertical
        }
        return nil
    }

    static func dismissProgress(dragY: CGFloat, travel: CGFloat = 220) -> CGFloat {
        guard dragY.isFinite, travel > 0 else { return 1 }
        return min(1, max(0, 1 - max(0, dragY) / travel))
    }

    static func shouldDismiss(dragY: CGFloat, predictedEndY: CGFloat) -> Bool {
        predictedEndY > 90 || dismissProgress(dragY: dragY) < 0.62
    }

    static func panelReveal(progress: CGFloat) -> CGFloat {
        min(1, max(0, (progress - 0.25) / 0.75))
    }

    static func heroOpacity(progress: CGFloat) -> Double {
        max(0, 1 - Double(progress) * 1.4)
    }

    static func isBackFace(angle: Double) -> Bool {
        guard angle.isFinite else { return false }
        let normalized = angle.truncatingRemainder(dividingBy: 360)
        let positive = normalized < 0 ? normalized + 360 : normalized
        return positive > 90 && positive < 270
    }

    static func nearestRestingAngle(_ angle: Double) -> Double {
        guard angle.isFinite else { return 0 }
        return (angle / 180).rounded() * 180
    }

    /// Toggle the committed face, choosing its nearest equivalent angle to the
    /// actual presentation. A second tap during a turn reverses rather than
    /// queuing another half revolution.
    static func oppositeFaceTarget(settled: Double, presentation: Double) -> Double {
        let candidate = nearestRestingAngle(settled) + 180
        guard presentation.isFinite else { return candidate }
        // Nearest whole revolution; an exact half rounds toward zero (no extra turn).
        let turns = (presentation - candidate) / 360
        let revolutions = abs(turns.truncatingRemainder(dividingBy: 1)) == 0.5 ? turns.rounded(.towardZero) : turns.rounded()
        return candidate + revolutions * 360
    }

    /// A short flick may finish the turn, but a slow shallow drag returns to rest.
    /// Projected translation includes momentum; the base is the nearest resting face
    /// at the beginning of this gesture (which may interrupt an earlier spring).
    static func snappedFlipAngle(current: Double, predictedEndWidth: CGFloat, baseAngle: Double) -> Double {
        guard current.isFinite, predictedEndWidth.isFinite, baseAngle.isFinite else {
            return nearestRestingAngle(baseAngle)
        }
        if predictedEndWidth > 72 { return baseAngle + 180 }
        if predictedEndWidth < -72 { return baseAngle - 180 }
        return nearestRestingAngle(current)
    }
}
