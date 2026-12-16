import CoreGraphics
import SwiftUI
import Testing
@testable import MoneyApp

struct CardStackPhysicsTests {
    @Test("Resting deck order remains below Today for very large ledgers")
    func restingLayerOrder() {
        for count in [1, 2, 12, 59, 60, 61, 100, 1000] {
            let layers = (0..<count).map { CardStackLayout.restingZ(index: $0, count: count) }
            #expect(layers.allSatisfy { $0 >= 0 && $0 < 60 })
            #expect(zip(layers, layers.dropFirst()).allSatisfy { $0.0 < $0.1 })
            if count <= 60 {
                #expect(layers == (0..<count).map { Double($0) })
            }
        }
    }





    @Test("Touch and ambient tilt blend without saturation; centered contact remains engaged")
    func touchAndTiltBlend() {
        let ambient = SIMD2<Double>(1, -1)
        let touch = SIMD2<Double>(0.8, -0.8)
        let blended = CardLean.blend(sensor: ambient, contact: touch, engaged: true)
        #expect(abs(blended.x - 0.85) < 0.0001)
        #expect(abs(blended.y + 0.85) < 0.0001)
        #expect(CardLean.blend(sensor: ambient, contact: .zero, engaged: true) == SIMD2(0.25, -0.25))
        #expect(CardLean.blend(sensor: ambient, contact: touch, engaged: false) == ambient)
        #expect(CardLean.blend(sensor: SIMD2(.nan, .infinity), contact: .zero, engaged: false) == .zero)
        #expect(CardLean.blend(sensor: SIMD2(10, -10), contact: SIMD2(-10, 10), engaged: true) == SIMD2(-0.5, 0.5))
    }

    @Test("Contact normalization rejects invalid geometry")
    func touchGeometry() {
        let size = CGSize(width: 100, height: 200)
        #expect(CardLean.contactTarget(location: CGPoint(x: 50, y: 100), size: size, strength: 0.8) == .zero)
        #expect(CardLean.contactTarget(location: CGPoint(x: 150, y: -20), size: size, strength: 0.8) == SIMD2(0.8, -0.8))
        #expect(CardLean.contactTarget(location: .zero, size: .zero, strength: 0.8) == nil)
        #expect(CardLean.contactTarget(location: CGPoint(x: CGFloat.nan, y: 0), size: size, strength: 0.8) == nil)
    }

    @Test("Scroll tracking preserves long press, but actual scrolling suspends card motion")
    func scrollPhaseDoesNotCancelLongPressPrematurely() {
        #expect(!CardLean.blocksMotion(for: .idle))
        #expect(!CardLean.blocksMotion(for: .tracking))
        #expect(CardLean.blocksMotion(for: .interacting))
        #expect(CardLean.blocksMotion(for: .decelerating))
        #expect(CardLean.blocksMotion(for: .animating))
    }

    @Test("Touch is disabled during scroll, low power and an inactive surface")
    func touchEligibility() {
        #expect(CardLean.allowsTouch(wantsRunning: true, scrolling: false, lowPower: false))
        #expect(!CardLean.allowsTouch(wantsRunning: false, scrolling: false, lowPower: false))
        #expect(!CardLean.allowsTouch(wantsRunning: true, scrolling: true, lowPower: false))
        #expect(!CardLean.allowsTouch(wantsRunning: true, scrolling: false, lowPower: true))
    }

    @Test("A card has one finite normalized projection throughout tilt and turning")
    func singleProjection() {
        let neutral = CardProjection.tilt(x: 0, y: 0, depth: 0)
        #expect(neutral.angle == 0)
        #expect(neutral.axisX == 0 && neutral.axisY == 1)
        let front = CardProjection.tilt(x: 1, y: -1, depth: 0)
        let deeper = CardProjection.tilt(x: 1, y: -1, depth: 3)
        #expect(front.angle > deeper.angle && deeper.angle > 0)
        #expect(front.axisX < 0 && front.axisY > 0)
        #expect(abs(front.axisX * front.axisX + front.axisY * front.axisY - 1) < 0.0001)
        #expect(CardProjection.tilt(x: .nan, y: .infinity, depth: 0).angle == 0)
        #expect(CardProjection.turn(-180).angle == -180)
        #expect(CardProjection.turn(180).axisY == 1)
        #expect(CardProjection.turn(.nan).angle == 0)
    }

    @Test("Interactive dismissal moves deck height and tucked cards continuously")
    func interactiveDeckGeometry() {
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: 0) == 200)
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: 0.5) == 350)
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: 1) == 500)
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: -1) == 200)
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: 2) == 500)
        #expect(StackDeckGeometry.interpolate(rest: 200, expanded: 500, progress: .nan) == 500)
    }

    @Test("Linear tucked ranks preserve aggregate-last and account order")
    func tuckedRankEquivalence() {
        for count in [1, 2, 3, 4, 5, 8, 12, 24, 40] {
            for aggregateIndex in -1..<count {
                let flags = (0..<count).map { $0 == aggregateIndex }
                for selected in 0..<count {
                    let ranks = CardStackLayout.tuckedRanks(isAggregate: flags, selectedIndex: selected)
                    let oldOrder = (0..<count).filter { $0 != selected && !flags[$0] }
                    let expected = (0..<count).map { index in
                        if index == selected { return 0 }
                        return flags[index] ? oldOrder.count : (oldOrder.firstIndex(of: index) ?? 0)
                    }
                    #expect(ranks == expected)
                }
            }
        }
        #expect(CardStackLayout.tuckedRanks(isAggregate: [], selectedIndex: 0).isEmpty)
        #expect(CardStackLayout.tuckedRanks(isAggregate: [false, true], selectedIndex: -1) == [0, 0])
    }

    @Test("Tucked card depth remains bounded and follows interactive dismissal")
    func walletDepthScale() {
        for selected in 0..<12 {
            for index in 0..<12 where index != selected {
                let rest = CardStackLayout.restScale(index: index, count: 12, isAggregate: index == 0, flat: false)
                let settled = CardStackLayout.tuckedScale(index: index, selectedIndex: selected, restScale: rest, progress: 1, flat: false)
                #expect(settled >= 0.94 && settled <= 1)
                #expect(index < selected ? settled < 0.976 : settled > 0.976)
                #expect(CardStackLayout.tuckedScale(index: index, selectedIndex: selected, restScale: rest, progress: 0, flat: false) == rest)
                #expect(CardStackLayout.tuckedScale(index: index, selectedIndex: selected, restScale: rest, progress: 0.5, flat: true) == 1)
                let half = CardStackLayout.tuckedScale(index: index, selectedIndex: selected, restScale: rest, progress: 0.5, flat: false)
                #expect(abs(half - (rest + settled) / 2) < 0.0001)
            }
        }
        #expect(CardStackLayout.tuckedScale(index: 0, selectedIndex: 1, restScale: .nan, progress: .nan, flat: false).isFinite)
        #expect(CardStackLayout.tuckedScale(index: 1, selectedIndex: 1, restScale: 0.97, progress: 1, flat: false) == 1)
    }

    @Test("Normal scrolling never changes the stack's internal layout")
    func overscrollOnly() {
        let offsets: [CGFloat] = [0, 1, 20, 399, 400, 1000, .infinity, .nan]
        for offset in offsets {
            #expect(CardStackLayout.overscrollOffset(offset) == 0)
        }
        #expect(CardStackLayout.overscrollOffset(-25) == -25)
        #expect(CardStackLayout.overscrollOffset(-200) == -200)
    }

    @Test("Gesture axis arbitration locks horizontal flip, downward dismiss, and leaves upward scroll free")
    func gestureAxisArbitration() {
        #expect(CardStackPhysics.gestureAxis(dx: 5, dy: 5) == nil)
        #expect(CardStackPhysics.gestureAxis(dx: 8, dy: 1) == .horizontal)
        #expect(CardStackPhysics.gestureAxis(dx: 10, dy: 10) == nil)
        #expect(CardStackPhysics.gestureAxis(dx: .nan, dy: 10) == nil)
        #expect(CardStackPhysics.gestureAxis(dx: 0, dy: -80) == nil)
        #expect(CardStackPhysics.gestureAxis(dx: 40, dy: 10) == .horizontal)
        #expect(CardStackPhysics.gestureAxis(dx: -40, dy: -8) == .horizontal)
        #expect(CardStackPhysics.gestureAxis(dx: 10, dy: 40) == .vertical)
        // Upward drag must not lock as dismiss so ScrollView keeps scrolling naturally
        #expect(CardStackPhysics.gestureAxis(dx: 5, dy: -50) == nil)
    }

    @Test("Dismiss progress is monotonic in [0, 1] and handles edge values safely")
    func dismissProgressBounds() {
        #expect(CardStackPhysics.dismissProgress(dragY: 0) == 1)
        #expect(CardStackPhysics.dismissProgress(dragY: -30) == 1)
        #expect(CardStackPhysics.dismissProgress(dragY: 110) == 0.5)
        #expect(CardStackPhysics.dismissProgress(dragY: 220) == 0)
        #expect(CardStackPhysics.dismissProgress(dragY: 500) == 0)
        #expect(CardStackPhysics.dismissProgress(dragY: .nan) == 1)
    }

    @Test("Velocity-projected dismiss triggers on fast flicks or deep drags and snaps back on shallow drags")
    func dismissDecision() {
        #expect(!CardStackPhysics.shouldDismiss(dragY: 30, predictedEndY: 45))
        #expect(CardStackPhysics.shouldDismiss(dragY: 25, predictedEndY: 120))
        #expect(CardStackPhysics.shouldDismiss(dragY: 100, predictedEndY: 100))
    }

    @Test("Panel reveal and hero opacity follow unified 0...1 curve without bleed-through")
    func panelAndHeroCurves() {
        #expect(CardStackPhysics.panelReveal(progress: 0) == 0)
        #expect(CardStackPhysics.panelReveal(progress: 0.25) == 0)
        #expect(CardStackPhysics.panelReveal(progress: 1) == 1)

        #expect(CardStackPhysics.heroOpacity(progress: 0) == 1)
        #expect(CardStackPhysics.heroOpacity(progress: 0.8) == 0)
        #expect(CardStackPhysics.heroOpacity(progress: 1) == 0)
    }

    @Test("3D flip face detection and velocity-driven 180-degree snapping work across positive and negative angles")
    func flipAngleAndBackFace() {
        #expect(!CardStackPhysics.isBackFace(angle: 0))
        #expect(!CardStackPhysics.isBackFace(angle: 89))
        #expect(CardStackPhysics.isBackFace(angle: 91))
        #expect(CardStackPhysics.isBackFace(angle: 180))
        #expect(CardStackPhysics.isBackFace(angle: -180))
        #expect(!CardStackPhysics.isBackFace(angle: 360))
        #expect(!CardStackPhysics.isBackFace(angle: -360))

        // Fast right flick advances +180
        #expect(CardStackPhysics.snappedFlipAngle(current: 40, predictedEndWidth: 200, baseAngle: 0) == 180)
        // Fast left flick advances -180
        #expect(CardStackPhysics.snappedFlipAngle(current: -40, predictedEndWidth: -200, baseAngle: 0) == -180)
        // Slow shallow drag snaps back to 0
        #expect(CardStackPhysics.snappedFlipAngle(current: 45, predictedEndWidth: 50, baseAngle: 0) == 0)
        // Slow deep drag past 90 snaps to 180
        #expect(CardStackPhysics.snappedFlipAngle(current: 110, predictedEndWidth: 110, baseAngle: 0) == 180)
        // A short intentional flick finishes; a shallow slow motion returns.
        #expect(CardStackPhysics.snappedFlipAngle(current: 22, predictedEndWidth: 80, baseAngle: 0) == 180)
        #expect(CardStackPhysics.snappedFlipAngle(current: -22, predictedEndWidth: -80, baseAngle: 0) == -180)
        #expect(CardStackPhysics.snappedFlipAngle(current: 22, predictedEndWidth: 30, baseAngle: 0) == 0)
        #expect(CardStackPhysics.nearestRestingAngle(150) == 180)
        #expect(CardStackPhysics.nearestRestingAngle(-150) == -180)
        #expect(CardStackPhysics.nearestRestingAngle(.nan) == 0)
        #expect(!CardStackPhysics.isBackFace(angle: .infinity))
        #expect(CardStackPhysics.snappedFlipAngle(current: .nan, predictedEndWidth: .nan, baseAngle: 180) == 180)
        // Repeated turns stay on the correct face, including backwards turns.
        #expect(CardStackPhysics.snappedFlipAngle(current: 200, predictedEndWidth: 90, baseAngle: 180) == 360)
        #expect(!CardStackPhysics.isBackFace(angle: 360))
        #expect(CardStackPhysics.snappedFlipAngle(current: 155, predictedEndWidth: -90, baseAngle: 180) == 0)
        // The header control reverses a turn already in flight, rather than
        // accumulating a second 180-degree rotation.
        #expect(CardStackPhysics.oppositeFaceTarget(settled: 0, presentation: 0) == 180)
        #expect(CardStackPhysics.oppositeFaceTarget(settled: 180, presentation: 60) == 0)
        #expect(CardStackPhysics.oppositeFaceTarget(settled: -180, presentation: -60) == 0)
        #expect(CardStackPhysics.oppositeFaceTarget(settled: 180, presentation: 180) == 360)
        #expect(CardStackPhysics.oppositeFaceTarget(settled: 360, presentation: 300) == 180)
    }
}
