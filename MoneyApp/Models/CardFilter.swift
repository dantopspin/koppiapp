import Foundation

/// Which card the Today stack is showing. `all` is the virtual "To spend" card.
enum CardFilter: Hashable, Sendable {
    case all
    case card(Card.ID)

    func includes(_ payment: Payment) -> Bool {
        switch self {
        case .all: true
        case .card(let id): payment.touchesCard(id)
        }
    }
}
