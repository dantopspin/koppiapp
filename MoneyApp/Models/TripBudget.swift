import Foundation

/// A reporting group, not a new account or reservation. Membership references existing expenses.
struct TripBudget: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var limit: Money?
    var paymentIDs: Set<UUID> = []

    struct Summary: Equatable {
        var spent: Int = 0
        var unvalued: Int = 0
    }

    func summary(payments: [Payment], currency: String) -> Summary {
        var result = Summary()
        var seen = Set<UUID>()
        for payment in payments where paymentIDs.contains(payment.id) && payment.isSpending && payment.addedBy == nil {
            guard seen.insert(payment.id).inserted else { continue }
            if let amount = EverydayInsights.frozenValue(payment, currency: currency) {
                result.spent = result.spent.addingClamped(amount)
            } else {
                result.unvalued += 1
            }
        }
        return result
    }
}
