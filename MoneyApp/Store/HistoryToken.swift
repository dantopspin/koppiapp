import Foundation

/// A search token in History: "Eating out" + "Everyday card" instead of typing.
enum HistoryToken: Hashable, Identifiable, Sendable {
    case category(SpendCategory)
    case card(Card.ID, name: String)

    var id: Self { self }

    var title: String {
        switch self {
        case .category(let category): AppLanguage.localized(category.title)
        case .card(_, let name): name
        }
    }

    var systemImage: String {
        switch self {
        case .category(let category): category.systemImage
        case .card: "creditcard"
        }
    }

    /// Tokens of one kind widen the search (Groceries or Eating out);
    /// tokens of different kinds narrow it (Groceries on the Everyday card).
    static func matches(_ payment: Payment, all tokens: [HistoryToken]) -> Bool {
        var categories: Set<SpendCategory> = []
        var cards: Set<Card.ID> = []
        for token in tokens {
            switch token {
            case .category(let category): categories.insert(category)
            case .card(let id, _): cards.insert(id)
            }
        }
        return (categories.isEmpty || categories.contains(payment.category))
            && (cards.isEmpty || cards.contains(where: { payment.touchesCard($0) }))
    }
}
