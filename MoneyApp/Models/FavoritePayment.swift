import Foundation

/// An independent reusable expense template, not a ledger record.
struct FavoritePayment: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var note: String
    var amount: Money
    var category: SpendCategory

    init(id: UUID = UUID(), note: String, amount: Money, category: SpendCategory) {
        self.id = id
        self.note = note
        self.amount = amount
        self.category = category
    }

    func payment(cardID: Card.ID, date: Date) -> Payment {
        Payment(kind: .moneyOut, amount: amount, category: category, cardID: cardID, note: note, date: date)
    }

    static func canSave(_ payment: Payment) -> Bool {
        payment.kind == .moneyOut && payment.billID == nil && payment.addedBy == nil && payment.categoryAllocations == nil && payment.amount.minorUnits > 0
    }

    func matches(_ payment: Payment) -> Bool {
        QuickLogRanking.Key(self.payment(cardID: payment.cardID, date: payment.date)) == QuickLogRanking.Key(payment)
    }
}
