import Foundation

struct OwnedThingDraft: Identifiable {
    let id: UUID
    let original: OwnedThing?
    var isNew: Bool
    var name: String
    var value: Decimal?
    var currencyCode: String

    init(currencyCode: String) {
        id = UUID()
        original = nil
        isNew = true
        name = ""
        value = nil
        self.currencyCode = currencyCode
    }

    init(thing: OwnedThing) {
        id = thing.id
        original = thing
        isNew = false
        name = thing.name
        value = thing.value.decimalValue
        currencyCode = thing.value.currencyCode
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && checkedValue != nil
    }

    private var checkedValue: Money? {
        guard let money = value.flatMap({ Money.checked(major: $0, currencyCode: currencyCode) }),
              money.minorUnits >= 0 else { return nil }
        return money
    }

    func makeThing() -> OwnedThing? {
        guard canSave, let value = checkedValue else { return nil }
        return OwnedThing(id: id, name: name.trimmingCharacters(in: .whitespaces), value: value)
    }
}
