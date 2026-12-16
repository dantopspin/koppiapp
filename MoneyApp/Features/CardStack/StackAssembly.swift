import Foundation
import SwiftUI

/// Keyframe tracks only. A new renderer chooses how to apply translation and opacity.
enum StackAssembly {
    struct Values: Equatable {
        var y: CGFloat = 0
        var opacity: Double = 1
    }

    static func wait(index: Int) -> TimeInterval {
        // 60, 50, 40, 35 ms between cards, then 30: the deck gathers pace as it fills,
        // rather than ticking in even steps.
        let gaps: [TimeInterval] = [0.06, 0.05, 0.04, 0.035]
        let total = (0..<max(0, index)).reduce(0.0) { sum, step in sum + (step < gaps.count ? gaps[step] : 0.03) }
        return max(1.0 / 120, total)
    }

    @KeyframesBuilder<Values>
    static func keyframes(index: Int, reduceMotion: Bool, initialTravel: CGFloat = 120, travelPerCard: CGFloat = 24) -> some Keyframes<Values> {
        let rise: CGFloat = reduceMotion ? 0 : initialTravel + CGFloat(index) * travelPerCard
        KeyframeTrack(\.y) {
            MoveKeyframe(rise)
            LinearKeyframe(rise, duration: wait(index: index))
            SpringKeyframe(0, duration: 0.45, spring: Spring(duration: 0.45, bounce: 0.12))
        }
        KeyframeTrack(\.opacity) {
            MoveKeyframe(0)
            LinearKeyframe(0, duration: wait(index: index))
            LinearKeyframe(1, duration: 0.2)
        }
    }
}
