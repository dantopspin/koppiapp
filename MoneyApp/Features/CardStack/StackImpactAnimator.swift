import Foundation
import Observation
import SwiftUI

/// Interruption-safe impact animation. No card view or style is supplied.
@MainActor @Observable
final class StackImpactAnimator {
    private var reaction = StackHitReaction()
    var amount: Double { reaction.amount }

    func trigger(reduceMotion: Bool) {
        guard !reduceMotion else { reset(); return }
        let ticket = UUID()
        withAnimation(.spring(duration: 0.15, bounce: 0)) {
            reaction.begin(ticket)
        } completion: {
            guard self.reaction.ticket == ticket else { return }
            withAnimation(.spring(duration: 0.35, bounce: 0.12)) {
                self.reaction.finish(ticket)
            }
        }
    }

    func reset() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { reaction.reset() }
    }

    /// Original impact displacement and compression, supplied independently to a renderer.
    var dipOffset: CGFloat { CGFloat(amount) * 3 }
    var compressionScale: CGFloat { 1 - CGFloat(amount) * 0.025 }
}
