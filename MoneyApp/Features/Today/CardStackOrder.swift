import Foundation
import Observation

/// Which card is in front of the Today stack, and the order behind it.
/// One shared place, saved on the device, so Today, the All cards sheet and
/// Settings always agree and the order survives a relaunch.
@MainActor
@Observable
final class CardStackOrder {
    static let shared = CardStackOrder()
    private static let key = "today.cardStackOrder"

    /// Back to front. Cards not listed sit behind, in their saved order.
    private(set) var ids: [UUID]

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        ids = saved.compactMap(UUID.init(uuidString:))
    }

    /// Back to front: the last card is the one in front.
    func stack(of cards: [Card]) -> [Card] {
        let listed = ids.compactMap { id in cards.first { $0.id == id } }
        return cards.filter { !ids.contains($0.id) } + listed
    }

    /// The three cards you see on Today, front card first.
    func inStack(of cards: [Card]) -> [Card] {
        Array(stack(of: cards).suffix(3).reversed())
    }

    /// The cards behind the stack, nearest first.
    func notInStack(of cards: [Card]) -> [Card] {
        Array(stack(of: cards).dropLast(3).reversed())
    }

    /// Every card, front card first: the order Settings shows.
    func frontFirst(of cards: [Card]) -> [Card] {
        Array(stack(of: cards).reversed())
    }

    func bringForward(_ id: Card.ID, in cards: [Card]) {
        ids = stack(of: cards).map(\.id).filter { $0 != id } + [id]
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: Self.key)
    }
}
