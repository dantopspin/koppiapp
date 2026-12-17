import Foundation

/// The one change Undo can reverse: what was just saved, or a payment just deleted.
enum UndoableChange: Equatable, Sendable {
    case saved(Payment)
    /// A payment logged in one tap from Today's Log again row. Undone exactly like
    /// `saved`; it differs in what the accessory says ("Logged Coffee £4.50"), how
    /// long it stays (`FinancialInteractionTiming.quickLogUndoWindow`) and that the tab bar doesn't tick
    /// a second time: the pill's own press already gave the tap its one haptic.
    case quickLogged(Payment)
    /// One "Save all" from Say: its payments (never empty) and the repeating
    /// bills it created, undone together.
    case savedBatch([Payment], billSeries: Set<UUID>)
    /// Keeps the linked bill's paid date so Undo can mark it paid again, and where
    /// the payment sat, so it goes back among payments of the same time in its place.
    case deleted(Payment, billPaidOn: Date?, place: Place)

    /// Where a deleted payment sat in the store, by its neighbours. Payments that
    /// share a time are shown in store order, so this is what keeps Undo exact.
    /// Neighbours, not only an index: a shared sync may add or remove payments
    /// before Undo, and an index alone would then point somewhere else.
    struct Place: Equatable, Sendable {
        var tripIDs: Set<UUID> = []
        var previousID: UUID?
        var nextID: UUID?
        var index: Int

        init(of id: UUID, in payments: [Payment]) {
            let index = payments.firstIndex { $0.id == id } ?? payments.count
            self.index = index
            previousID = index > 0 && index - 1 < payments.count ? payments[index - 1].id : nil
            nextID = index + 1 < payments.count ? payments[index + 1].id : nil
        }

        /// Where to insert it again: before the payment that followed it, else after
        /// the one before it, else where it was, as far as the list now reaches.
        func index(in payments: [Payment]) -> Int {
            if let nextID, let next = payments.firstIndex(where: { $0.id == nextID }) { return next }
            if let previousID, let previous = payments.firstIndex(where: { $0.id == previousID }) { return previous + 1 }
            return min(max(0, index), payments.count)
        }
    }

    var payment: Payment {
        switch self {
        case .saved(let payment), .quickLogged(let payment), .deleted(let payment, _, _): payment
        case .savedBatch(let payments, _): payments[0]
        }
    }

    /// Named in the system's Undo alert. Preserve the original API for other
    /// callers, but omit merchant/note data when balance privacy is enabled.
    var actionName: String { actionName(masked: false) }

    func actionName(masked: Bool) -> String {
        let title = masked ? AppLanguage.localized("Payment") : payment.displayTitle
        switch self {
        case .saved, .quickLogged: return AppLanguage.localized("Add \(title)")
        case .savedBatch(let payments, _): return AppLanguage.localized("Add \(payments.count) payments")
        case .deleted: return AppLanguage.localized("Delete \(title)")
        }
    }

    /// The same redacted copy serves the visible toast and spoken announcement.
    /// Reuse existing localized templates; no amount or merchant is interpolated.
    func maskedFeedback(locale: Locale) -> String {
        let title = AppLanguage.localized("Payment", locale: locale)
        switch self {
        case .saved(let payment) where payment.billID != nil: return AppLanguage.localized("Paid \(title)", locale: locale)
        case .saved: return AppLanguage.localized("Saved \(title)", locale: locale)
        case .quickLogged: return AppLanguage.localized("Logged \(title)", locale: locale)
        case .savedBatch(let payments, _): return AppLanguage.localized("Saved \(payments.count) payments", locale: locale)
        case .deleted: return AppLanguage.localized("Deleted \(title)", locale: locale)
        }
    }
}
