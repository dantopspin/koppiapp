import Foundation

/// Session-stable conveniences. Bounded by recorded insertion order, not a
/// promise of the most frequent merchant across the entire ledger.
/// No financial mutation, store cache, task or per-keypress history scan.
struct AddEntrySuggestions {
    static let empty = Self(expenseCategories: [], incomeCategories: [],
                            expenseMerchants: [], incomeMerchants: [], templates: [])
    let expenseCategories: [SpendCategory]
    let incomeCategories: [SpendCategory]
    let expenseMerchants: [String]
    let incomeMerchants: [String]
    let templates: [Payment]

    static func make(from payments: [Payment], now: Date) -> Self {
        let cutoff = now.addingTimeInterval(-30 * 86_400)
        let recent = payments.suffix(128).reversed().filter {
            $0.kind != .move && $0.billID == nil && $0.categoryAllocations == nil &&
            $0.addedBy == nil && $0.amount.minorUnits > 0 &&
            $0.date >= cutoff && $0.date <= now
        }
        func categories(_ kind: Payment.Kind) -> [SpendCategory] {
            var counts: [SpendCategory: Int] = [:]
            var order: [SpendCategory] = []
            for payment in recent where payment.kind == kind {
                if counts[payment.category] == nil { order.append(payment.category) }
                counts[payment.category, default: 0] += 1
            }
            let positions = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
            return Array(order.sorted {
                let a = counts[$0, default: 0], b = counts[$1, default: 0]
                return a == b ? positions[$0, default: 0] < positions[$1, default: 0] : a > b
            }.prefix(4))
        }
        func merchants(_ kind: Payment.Kind) -> [String] {
            var seen = Set<String>()
            var result: [String] = []
            for payment in recent where payment.kind == kind {
                let name = payment.note.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
                result.append(name)
                if result.count == 3 { break }
            }
            return result
        }
        var templateKeys = Set<QuickLogRanking.Key>()
        var templates: [Payment] = []
        for payment in recent where payment.kind == .moneyOut {
            guard !payment.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  templateKeys.insert(QuickLogRanking.Key(payment)).inserted else { continue }
            templates.append(payment)
            if templates.count == 8 { break }
        }
        return Self(expenseCategories: categories(.moneyOut), incomeCategories: categories(.moneyIn),
                    expenseMerchants: merchants(.moneyOut), incomeMerchants: merchants(.moneyIn),
                    templates: templates)
    }

    func merchants(for kind: Payment.Kind) -> [String] {
        kind == .moneyIn ? incomeMerchants : (kind == .moneyOut ? expenseMerchants : [])
    }

    static func visibleCategories(options: [SpendCategory], preferred: [SpendCategory],
                                  selection: SpendCategory) -> [SpendCategory] {
        let allowed = Set(options)
        var seen = Set<SpendCategory>()
        var defaults: [SpendCategory] = []
        for category in preferred + options where allowed.contains(category) && seen.insert(category).inserted {
            defaults.append(category)
            if defaults.count == 2 { break }
        }
        return defaults + (allowed.contains(selection) && !defaults.contains(selection) ? [selection] : [])
    }
}
