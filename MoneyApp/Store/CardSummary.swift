import Foundation

/// What a card tile in the Today stack shows, including the virtual "To spend".
struct CardSummary: Identifiable, Hashable, Sendable {
    let id: CardFilter
    let name: String
    let balance: Money
    let tint: Card.Tint
    let lastFour: String?
    /// Overrides "Money you have", e.g. "Across your cards, at today's rate".
    var caption: String? = nil
    var isSpendable: Bool = true
    /// The numeric field is only a layout fallback when this is false.
    var isBalanceAvailable = true
}
