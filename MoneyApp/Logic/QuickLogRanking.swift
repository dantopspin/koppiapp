import Foundation

/// One Log again pill on Today: a payment you make often, ready to log again in one tap.
struct QuickLogItem: Identifiable, Hashable, Sendable {
    /// The latest payment of its kind. A tap copies its amount, category and note.
    let template: Payment
    /// How many times it was made in the window; the ranking's first key.
    let count: Int

    /// The habit, not the payment: the same after another one is logged, so a pill
    /// keeps its identity (and its place) when you tap it.
    var id: String { QuickLogRanking.identity(of: template) }
}

/// Which payments Log again offers: the most frequent spending of the last 30 days.
///
/// Two payments are "the same" when their note (ignoring case and surrounding
/// spaces), category and exact amount match. The card is not part of it: the card
/// a pill logs to is chosen in Log again's header, so "Coffee £4.50" paid from two
/// cards is one habit, not two pills.
///
/// Left out: money in and moves (they aren't spending), bill payments (Mark paid
/// owns those), payments someone else added to a shared plan, anything in the
/// future, and amounts in another currency than the card being logged to.
enum QuickLogRanking {
    static let windowDays = 30

    /// A string form of `Key`, for SwiftUI identity and pinned order.
    static func identity(of payment: Payment) -> String {
        let key = Key(payment)
        return "\(key.note)|\(key.category.rawValue)|\(key.amount.minorUnits)|\(key.amount.currencyCode)"
    }

    struct Key: Hashable {
        let note: String
        let category: SpendCategory
        let amount: Money

        init(_ payment: Payment) {
            note = payment.note.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            category = payment.category
            amount = payment.amount
        }
    }

    /// Most frequent first; a tie goes to the one made most recently.
    static func items(from payments: [Payment], currencyCode: String, now: Date, calendar: Calendar, limit: Int = 3) -> [QuickLogItem] {
        guard limit > 0, let start = calendar.date(byAdding: .day, value: -windowDays, to: now) else { return [] }
        var groups: [Key: (latest: Payment, count: Int)] = [:]
        for payment in payments where isCandidate(payment, currencyCode: currencyCode, from: start, to: now) {
            let key = Key(payment)
            if let group = groups[key] {
                let latest = isLater(payment, than: group.latest) ? payment : group.latest
                groups[key] = (latest, group.count + 1)
            } else {
                groups[key] = (payment, 1)
            }
        }
        func precedes(_ a: QuickLogItem, _ b: QuickLogItem) -> Bool {
            if a.count != b.count { return a.count > b.count }
            return isLater(a.template, than: b.template)
        }
        let candidates = groups.values.lazy.map { QuickLogItem(template: $0.latest, count: $0.count) }
        // Today displays three pills. Keep only the leaders for small requests.
        guard limit <= 8 else { return Array(candidates.sorted(by: precedes).prefix(limit)) }
        var leaders: [QuickLogItem] = []
        for item in candidates {
            if leaders.count == limit, let last = leaders.last, !precedes(item, last) { continue }
            let position = leaders.firstIndex { precedes(item, $0) } ?? leaders.endIndex
            leaders.insert(item, at: position)
            if leaders.count > limit { leaders.removeLast() }
        }
        return leaders
    }

    static func isCandidate(_ payment: Payment, currencyCode: String, from start: Date, to now: Date) -> Bool {
        payment.kind == .moneyOut
            && payment.billID == nil
            && payment.categoryAllocations == nil
            && payment.addedBy == nil
            && payment.amount.currencyCode == currencyCode
            && payment.amount.minorUnits > 0
            && payment.date > start
            && payment.date <= now
    }

    /// Later date first; the id settles exact ties so the order never flickers.
    private static func isLater(_ a: Payment, than b: Payment) -> Bool {
        if a.date != b.date { return a.date > b.date }
        return a.id.uuidString > b.id.uuidString
    }
}
