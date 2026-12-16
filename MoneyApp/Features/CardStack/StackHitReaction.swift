import Foundation

struct StackHitReaction {
    private(set) var ticket: UUID?
    var amount: Double { ticket == nil ? 0 : 1 }

    mutating func begin(_ next: UUID) { ticket = next }

    mutating func finish(_ completed: UUID) {
        guard ticket == completed else { return }
        reset()
    }

    mutating func reset() { ticket = nil }
}
