import Foundation

/// A target for an existing account, never an additional ledger balance.
struct SavingsGoal: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let cardID: Card.ID
    var name: String
    var target: Money
    var deadline: Date?

    init(id: UUID = UUID(), cardID: Card.ID, name: String, target: Money, deadline: Date? = nil) {
        self.id = id
        self.cardID = cardID
        self.name = name
        self.target = target
        self.deadline = deadline
    }

    func progress(balance: Money) -> Double? {
        guard target.minorUnits > 0, balance.currencyCode == target.currencyCode else { return nil }
        if isComplete(balance: balance) { return 1 }
        return min(0.99, Double(max(0, balance.minorUnits)) / Double(target.minorUnits))
    }

    func isComplete(balance: Money) -> Bool {
        target.minorUnits > 0 && balance.currencyCode == target.currencyCode && balance.minorUnits >= target.minorUnits
    }
}
