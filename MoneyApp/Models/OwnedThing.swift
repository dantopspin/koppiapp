import Foundation

/// Something you own that isn't a card: a car, a deposit, crypto, a flat.
/// Counts toward "Your total" (net worth) only.
struct OwnedThing: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var value: Money
    var updatedOn: Date

    init(id: UUID = UUID(), name: String, value: Money, updatedOn: Date = .now) {
        self.id = id
        self.name = name
        self.value = value
        self.updatedOn = updatedOn
    }
}
