import Foundation

/// Duration of the opportunity to undo a committed financial action.
/// Independent of the destination's visual design system.
enum FinancialInteractionTiming {
    static let undoWindow = Duration.seconds(5)
    static let quickLogUndoWindow = Duration.seconds(4)
}
