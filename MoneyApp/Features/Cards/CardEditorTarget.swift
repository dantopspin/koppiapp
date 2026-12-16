import Foundation

/// What the card editor sheet is open for.
enum CardEditorTarget: Identifiable, Hashable {
    case new
    case edit(Card)

    var id: String {
        switch self {
        case .new: "new"
        case .edit(let card): card.id.uuidString
        }
    }

    var card: Card? {
        switch self {
        case .new: nil
        case .edit(let card): card
        }
    }
}
