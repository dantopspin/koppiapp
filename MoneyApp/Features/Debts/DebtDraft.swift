import Foundation

/// Editable copy of a debt for the editor sheet. Identifiable so `sheet(item:)` works.
struct DebtDraft: Identifiable {
    let id: UUID
    let original: Debt?
    var isNew: Bool
    var person: String
    var amount: Decimal?
    var currencyCode: String
    var direction: Debt.Direction
    var hasDueDate: Bool
    var dueDate: Date
    var note: String
    var createdOn: Date

    init(direction: Debt.Direction, currencyCode: String) {
        id = UUID()
        original = nil
        isNew = true
        person = ""
        amount = nil
        self.currencyCode = currencyCode
        self.direction = direction
        hasDueDate = false
        dueDate = Calendar.current.date(byAdding: .day, value: 14, to: .now) ?? .now
        note = ""
        createdOn = .now
    }

    init(debt: Debt) {
        id = debt.id
        original = debt
        isNew = false
        person = debt.person
        amount = debt.amount.decimalValue
        currencyCode = debt.amount.currencyCode
        direction = debt.direction
        hasDueDate = debt.dueDate != nil
        dueDate = debt.dueDate ?? Calendar.current.date(byAdding: .day, value: 14, to: .now) ?? .now
        note = debt.note
        createdOn = debt.createdOn
    }

    var canSave: Bool {
        !person.trimmingCharacters(in: .whitespaces).isEmpty && (checkedAmount?.minorUnits ?? 0) > 0
    }

    private var checkedAmount: Money? {
        amount.flatMap { Money.checked(major: $0, currencyCode: currencyCode) }
    }

    func makeDebt() -> Debt? {
        guard canSave, let amount = checkedAmount else { return nil }
        return Debt(
            id: id,
            person: person.trimmingCharacters(in: .whitespaces),
            amount: amount,
            direction: direction,
            dueDate: hasDueDate ? dueDate : nil,
            note: note.trimmingCharacters(in: .whitespaces),
            createdOn: createdOn
        )
    }
}
