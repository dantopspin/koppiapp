import Foundation

/// Why a payment wasn't saved, said in the sheet that tried.
enum PaymentProblem: Equatable, Sendable {
    case cardOrCurrency
    case settlesBill
    case billPaidInFuture
    case addedBySomeoneElse
    case changesKind
    case needsRate
    case unavailable
    case allocatedExpense

    var message: LocalizedStringResource {
        switch self {
        case .cardOrCurrency: "Check the card and currency."
        case .settlesBill: "This payment settles a bill, so its amount and type can't change. Delete it to mark the bill unpaid, then add it again."
        case .billPaidInFuture: "A bill can't be paid on a day that hasn't come yet."
        case .addedBySomeoneElse: "Someone else added this payment. Only they can change it."
        case .changesKind: "A move between cards can't become a payment, or the other way round."
        case .needsRate: "There's no exchange rate for this yet. Try again when you're online."
        case .unavailable: "Your saved data is unavailable right now."
        case .allocatedExpense: "Remove the category split before changing the amount, category or payment type."
        }
    }
}
