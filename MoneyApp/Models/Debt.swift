import Foundation

/// Money lent or borrowed. Never money in or out: only interest and fees are.
struct Debt: Identifiable, Hashable, Codable, Sendable {
    enum Direction: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
        case owedToMe
        case iOwe

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .owedToMe: "Owed to me"
            case .iOwe: "I owe"
            }
        }
    }

    let id: UUID
    var person: String
    var amount: Money
    var direction: Direction
    var dueDate: Date?
    var note: String
    var createdOn: Date
    /// Set when paid back. Settled debts stay for history.
    var settledOn: Date?

    init(
        id: UUID = UUID(),
        person: String,
        amount: Money,
        direction: Direction,
        dueDate: Date? = nil,
        note: String = "",
        createdOn: Date = .now,
        settledOn: Date? = nil
    ) {
        self.id = id
        self.person = person
        self.amount = amount
        self.direction = direction
        self.dueDate = dueDate
        self.note = note
        self.createdOn = createdOn
        self.settledOn = settledOn
    }

    var isOpen: Bool { settledOn == nil }
}
