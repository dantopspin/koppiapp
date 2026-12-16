import Foundation
import CoreMotion
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class DeviceTilt {
    /// Right edge down is positive.
    private(set) var x: Double = 0
    /// Top edge toward you is positive.
    private(set) var y: Double = 0
    /// A finger on the pile, −1…1 from its centre; zero when nothing touches it.
    private(set) var press = SIMD2<Double>(0, 0)

    /// Centered contact is still contact. Do not treat a zero vector as release.
    private(set) var hasContact = false
    private(set) var acceptsTouch = false

    /// One light/pose shared by all surfaces. Touch takes precedence without
    /// adding a second full-strength tilt or saturating either axis.
    private var lean: SIMD2<Double> {
        CardLean.blend(sensor: SIMD2(x, y), contact: press, engaged: hasContact)
    }
    var leanX: Double { lean.x }
    var leanY: Double { lean.y }
    var isLive: Bool { isRunning || hasContact }

    /// How strongly a press leans the pile; less than a full tilt, like a fingertip.
    static let pressStrength = 0.8

    /// Animate initial contact, then update directly with a small movement dead band.
    func press(at location: CGPoint, in size: CGSize) {
        guard acceptsTouch,
              let target = CardLean.contactTarget(location: location, size: size, strength: Self.pressStrength) else { return }
        if !hasContact {
            withAnimation(.spring(duration: 0.10, bounce: 0)) {
                hasContact = true
                press = target
            }
        } else if abs(target.x - press.x) >= 0.015 || abs(target.y - press.y) >= 0.015 {
            press = target
        }
    }

    /// Clear contact when the finger lifts or scrolling takes ownership.
    func release() {
        guard hasContact || press != .zero else { return }
        hasContact = false
        press = .zero
    }

    @ObservationIgnored private let manager = CMMotionManager()
    @ObservationIgnored private var rest: SIMD2<Double>?
    @ObservationIgnored private var smoothed = SIMD2<Double>(0, 0)
    @ObservationIgnored private var wantsRunning = false
    @ObservationIgnored private var isScrolling = false
    @ObservationIgnored private var powerTask: Task<Void, Never>?
    @ObservationIgnored private var motionLease = UUID()
    private(set) var isRunning = false

    init() {}

    deinit {
        powerTask?.cancel()
    }

    /// Pauses motion updates during scroll without mutating view `@State`.
    func setScrolling(_ scrolling: Bool) {
        guard isScrolling != scrolling else { return }
        isScrolling = scrolling
        updateRunningState()
    }

    /// Starts or stops the updates; calling it again with the same value does nothing.
    func setRunning(_ running: Bool) {
        wantsRunning = running
        // A stopped surface may disappear before a final idle scroll callback.
        // Start a later visible session without the previous scroll's gate.
        if !running {
            isScrolling = false
            powerTask?.cancel()
            powerTask = nil
        } else if powerTask == nil {
            powerTask = Task { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange) {
                    guard let self else { break }
                    self.setRunning(self.wantsRunning)
                }
            }
        }
        updateRunningState()
    }

    private func updateRunningState() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let interactive = CardLean.allowsTouch(wantsRunning: wantsRunning, scrolling: isScrolling, lowPower: lowPower)
        if acceptsTouch != interactive { acceptsTouch = interactive }
        // Also clear a held touch when no motion hardware is available: this
        // path must run even when isRunning was already false.
        if !interactive { release() }
        let allowed = interactive && manager.isDeviceMotionAvailable
        guard allowed != isRunning else { return }
        motionLease = UUID()
        let lease = motionLease
        isRunning = allowed
        if allowed {
            manager.deviceMotionUpdateInterval = 1.0 / 30
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let gravity = motion?.gravity else { return }
                let sample = SIMD2(gravity.x, gravity.y)
                MainActor.assumeIsolated { self?.take(sample, lease: lease) }
            }
        } else {
            manager.stopDeviceMotionUpdates()
            rest = nil
            smoothed = .zero
            if x != 0 || y != 0 {
                if lowPower || UIAccessibility.isReduceMotionEnabled || !wantsRunning {
                    x = 0; y = 0
                } else {
                    withAnimation(.spring(duration: 0.35, bounce: 0.12)) { x = 0; y = 0 }
                }
            }
        }
    }

    private func take(_ gravity: SIMD2<Double>, lease: UUID) {
        guard isRunning, motionLease == lease, gravity.x.isFinite, gravity.y.isFinite else { return }
        let step = Self.step(gravity: gravity, rest: rest, smoothed: smoothed)
        rest = step.rest
        smoothed = step.smoothed
        if step.shown.x != x { x = step.shown.x }
        if step.shown.y != y { y = step.shown.y }
    }

    /// One update, pure so it can be tested: the rest position drifts toward the
    /// hand (about 7 s to settle on a new grip), the offset from it is scaled so
    /// ±0.25 g is a full tilt and clamped, then low-passed. `shown` is rounded to
    /// 1/50 so tiny tremors don't redraw.
    static func step(gravity: SIMD2<Double>, rest: SIMD2<Double>?, smoothed: SIMD2<Double>)
        -> (rest: SIMD2<Double>, smoothed: SIMD2<Double>, shown: SIMD2<Double>) {
        let start = rest ?? gravity
        let newRest = start + (gravity - start) * 0.005
        let offset = (gravity - newRest) / 0.25
        let target = SIMD2(min(1, max(-1, offset.x)), min(1, max(-1, offset.y)))
        let newSmoothed = smoothed + (target - smoothed) * 0.25
        let shown = SIMD2((newSmoothed.x * 50).rounded() / 50, (newSmoothed.y * 50).rounded() / 50)
        return (newRest, newSmoothed, shown)
    }
}

/// Pure, independently testable input composition. All values are normalized
/// before they reach projection, shadow or a gradient's coordinate space.
enum CardLean {
    /// Tracking is merely a finger resting on the scroll surface. A long press
    /// must still be able to lift the card before a pan actually takes ownership.
    static func blocksMotion(for phase: ScrollPhase) -> Bool {
        phase != .idle && phase != .tracking
    }

    static func allowsTouch(wantsRunning: Bool, scrolling: Bool, lowPower: Bool) -> Bool {
        wantsRunning && !scrolling && !lowPower
    }

    static func contactTarget(location: CGPoint, size: CGSize, strength: Double) -> SIMD2<Double>? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              location.x.isFinite, location.y.isFinite, strength.isFinite, strength >= 0, strength <= 1 else { return nil }
        let point = SIMD2(Double(location.x / size.width) * 2 - 1, Double(location.y / size.height) * 2 - 1)
        return normalized(point) * strength
    }

    static func blend(sensor: SIMD2<Double>, contact: SIMD2<Double>, engaged: Bool) -> SIMD2<Double> {
        let ambient = normalized(sensor)
        guard engaged else { return ambient }
        // Convex blend: no full-strength addition, even at the same corner.
        return ambient * 0.25 + normalized(contact) * 0.75
    }

    private static func normalized(_ value: SIMD2<Double>) -> SIMD2<Double> {
        func unit(_ axis: Double) -> Double { axis.isFinite ? min(1, max(-1, axis)) : 0 }
        return SIMD2(unit(value.x), unit(value.y))
    }
}

struct CardProjection {
    let angle: Double
    let axisX: Double
    let axisY: Double
    let perspective: CGFloat

    static func tilt(x: Double, y: Double, depth: Int) -> CardProjection {
        let k = max(0.3, 1 - Double(max(0, depth)) * 0.18)
        let pitch = (y.isFinite ? min(1, max(-1, y)) : 0) * 5 * k
        let yaw = (x.isFinite ? min(1, max(-1, x)) : 0) * 7 * k
        let angle = (pitch * pitch + yaw * yaw).squareRoot()
        return CardProjection(angle: angle, axisX: angle > 0 ? pitch / angle : 0,
                              axisY: angle > 0 ? yaw / angle : 1, perspective: 0.35)
    }

    static func turn(_ angle: Double) -> CardProjection {
        CardProjection(angle: angle.isFinite ? angle : 0, axisX: 0, axisY: 1, perspective: 0.45)
    }
}
