import Foundation

final class CardTurnPresentation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0

    var angle: Double { lock.withLock { value } }
    func record(_ angle: Double) { lock.withLock { value = angle } }
}
