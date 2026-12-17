import Foundation
import Observation

/// Draft of a card being created or edited. The preview tile reads it live.
@MainActor
@Observable
final class CardEditorModel {
    var name: String
    let originalCard: Card?
    var changingCurrency: Bool { originalCard.map { $0.currencyCode != currencyCode } ?? false }
    var currencyCode: String {
        didSet {
            guard oldValue != currencyCode else { return }
            if let originalCard, !changingCurrency {
                openingBalance = Money(minorUnits: originalCard.openingBalance, currencyCode: currencyCode).decimalValue
            } else if originalCard == nil {
                openingBalance = nil
            }
        }
    }
    var tint: Card.Tint
    var symbol: String?
    var pattern: String?
    var lastFour: String {
        didSet {
            let digits = String(lastFour.filter(\.isNumber).prefix(4))
            if digits != lastFour { lastFour = digits }
        }
    }
    var openingBalance: Decimal?
    /// Whether the daily number is shared out from this card.
    var isSpendable: Bool
    /// "Spending counts against today", for a card outside the daily number.
    var countsSpending: Bool
    let editingID: Card.ID?
    private let draftID = UUID()

    init(card: Card?, defaultCurrency: String) {
        originalCard = card
        name = card?.name ?? ""
        currencyCode = card?.currencyCode ?? defaultCurrency
        tint = card?.tint ?? .violet
        symbol = card?.symbol
        pattern = card?.pattern
        lastFour = card?.lastFour ?? ""
        isSpendable = card?.isSpendable ?? true
        countsSpending = card?.countsSpending ?? true
        editingID = card?.id
        if let card {
            openingBalance = Money(minorUnits: card.openingBalance, currencyCode: card.currencyCode).decimalValue
        }
    }

    var isEditing: Bool { editingID != nil }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var canSave: Bool { !trimmedName.isEmpty && checkedOpeningBalance != nil }

    private var checkedOpeningBalance: Money? {
        let value = Money.checked(major: openingBalance ?? 0, currencyCode: currencyCode)
        if changingCurrency && (openingBalance == nil || value?.decimalValue != openingBalance) { return nil }
        return value
    }

    var openingMinorUnits: Int {
        checkedOpeningBalance?.minorUnits ?? 0
    }

    /// What the live preview shows while typing.
    func preview(balance: Money?) -> CardSummary {
        CardSummary(
            id: .card(editingID ?? draftID),
            name: trimmedName.isEmpty ? AppLanguage.localized("Card name") : trimmedName,
            balance: (changingCurrency ? nil : balance) ?? Money(minorUnits: openingMinorUnits, currencyCode: currencyCode),
            tint: tint,
            lastFour: lastFour.count == 4 ? lastFour : nil,
            caption: isSpendable ? nil : AppLanguage.localized("Tracked, not spent from")
        )
    }

    func makeCard(existing: Card? = nil) -> Card {
        var card = Card(
            id: editingID ?? UUID(),
            name: trimmedName,
            currencyCode: currencyCode,
            tint: tint,
            lastFour: lastFour.count == 4 ? lastFour : nil,
            openingBalance: openingMinorUnits,
            isSpendable: isSpendable,
            countsSpending: countsSpending ? nil : false
        )
        card.symbol = symbol
        card.pattern = pattern
        if let existing {
            if existing.currencyCode == currencyCode { card.openingBalance = existing.openingBalance }
            card.balanceAdjustments = existing.balanceAdjustments
        }
        return card
    }
}
