import Foundation

/// Money is held as `Int` minor units. Adding two of them is a trap on overflow,
/// and the inputs are not all ours: a CSV row, a Shortcuts amount or a shared
/// record can carry anything. These saturate instead, so bad data shows as a
/// wrong number rather than a crash.
extension Int {
    func addingClamped(_ other: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(other)
        guard overflow else { return sum }
        return other > 0 ? Int.max : Int.min
    }

    func subtractingClamped(_ other: Int) -> Int {
        let (difference, overflow) = subtractingReportingOverflow(other)
        guard overflow else { return difference }
        return other < 0 ? Int.max : Int.min
    }

    func multipliedClamped(by other: Int) -> Int {
        let (product, overflow) = multipliedReportingOverflow(by: other)
        guard overflow else { return product }
        return (self > 0) == (other > 0) ? Int.max : Int.min
    }
}

extension Sequence where Element == Int {
    var clampedSum: Int {
        reduce(0) { $0.addingClamped($1) }
    }
}
