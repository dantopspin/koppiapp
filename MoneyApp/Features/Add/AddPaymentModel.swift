import Foundation
import Observation

/// State for the Add sheet. Logic lives here so it can be tested without views.
@MainActor
@Observable
final class AddPaymentModel {
    var kind: Payment.Kind {
        didSet {
            guard kind != oldValue else { return }
            // Retain the inactive direction's choice, but re-evaluate any
            // automatic selection when that direction becomes active again.
            restoreAutomaticCategory(for: kind)
            merchantSuggestion = nil
        }
    }
    private var manualCategoryKinds: Set<Payment.Kind> = []
    private var categoryBeforeSuggestion: [Payment.Kind: SpendCategory] = [:]
    var input: AmountInput
    private(set) var amountCurrencyCode: String
    private(set) var pendingAmountCurrency: String?
    var needsCurrencyReview: Bool { pendingAmountCurrency != nil }

    /// Called for actual account currency changes, not just decimal changes.
    /// Preserve the previous input until the user explicitly starts a new amount.
    func reviewCurrencyChange(to code: String) {
        if code == amountCurrencyCode {
            pendingAmountCurrency = nil
            return
        }
        if input.text.isEmpty && !input.isCalculating {
            amountCurrencyCode = code
            pendingAmountCurrency = nil
            matchCurrency(code)
        } else {
            pendingAmountCurrency = code
        }
    }

    func clearAmountForNewCurrency() {
        guard let code = pendingAmountCurrency else { return }
        input = AmountInput(fractionDigits: CurrencyInfo.fractionDigits(for: code))
        amountCurrencyCode = code
        pendingAmountCurrency = nil
        resetTransferQuote()
    }

    var category: SpendCategory
    /// What money in was: pay, a refund, a gift. Kept apart so switching back and
    /// forth between Expense and Income doesn't lose either choice.
    var incomeCategory: SpendCategory
    /// Picked from the note (a past payment with the same note). Marked on its chip.
    private(set) var suggestedCategory: SpendCategory?
    @ObservationIgnored private var foldedNoteIndexKey: (count: Int, firstID: UUID?, lastID: UUID?, revision: Int?) = (0, nil, nil, nil)
    private(set) var merchantSuggestion: Payment?
    @ObservationIgnored private var foldedNoteIndex: [(index: Int, foldedNote: String)] = []
    @ObservationIgnored private var exactNotes: [Payment.Kind: [String: Int]] = [:]
    var cardID: Card.ID? {
        didSet {
            if cardID != oldValue {
                if cardID == destinationCardID { destinationCardID = nil }
                resetTransferQuote()
            }
        }
    }
    var destinationCardID: Card.ID? {
        didSet { if destinationCardID != oldValue { resetTransferQuote() } }
    }
    var receivedMajor: Decimal?
    private(set) var receivedIsManual = false
    private(set) var transferRate: Decimal?
    private(set) var transferRateDate: Date?

    func resetTransferQuote() {
        receivedIsManual = false
        receivedMajor = nil
        transferRate = nil
        transferRateDate = nil
    }

    func setReceivedManually(_ value: Decimal?) {
        receivedIsManual = value != nil
        receivedMajor = value
    }

    func updateTransferQuote(from source: String, to destination: String, rates: RateTable?) {
        guard !needsCurrencyReview, kind == .move, source != destination else { return }
        transferRate = rates?.rate(from: source, to: destination)
        transferRateDate = transferRate == nil ? nil : rates?.updatedAt
        guard !receivedIsManual else { return }
        let amount = Money(minorUnits: input.minorUnits, currencyCode: source)
        receivedMajor = input.canCommit ? rates?.convert(amount, to: destination)?.decimalValue : nil
    }
    var note: String
    var date: Date
    var attachmentFilename: String?
    private(set) var followsToday = true

    func selectDate(_ value: Date) {
        followsToday = false
        date = value
    }

    func selectToday(_ value: Date) {
        followsToday = !isEditing
        date = value
    }

    func updateToday(_ value: Date) {
        guard !isEditing, followsToday else { return }
        date = value
    }
    /// Set when editing an existing payment (or fixing a caught one).
    let editingID: UUID?
    let billID: Bill.ID?
    /// The payment being edited, so its old amount isn't counted twice.
    private let original: Payment?
    @ObservationIgnored private var hasStarted = false
    /// Bumped on every accepted key, for a light haptic.
    private(set) var keyTicks = 0
    /// Bumped when a key is refused, for an error haptic.
    private(set) var refusedTicks = 0
    /// The amount came from a saved payment and hasn't been touched: the first
    /// digit replaces it, so typing 5 over $10 is $5 and not $105.
    private(set) var amountIsLoaded = false

    init(editing payment: Payment?, currencyCode: String) {
        kind = payment?.kind ?? .moneyOut
        amountCurrencyCode = payment?.amount.currencyCode ?? currencyCode
        input = payment.map { AmountInput(money: $0.amount) } ?? AmountInput(fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode))
        category = payment.flatMap { saved -> SpendCategory? in saved.kind == .moneyIn ? nil : saved.category } ?? .groceries
        incomeCategory = payment.flatMap { saved -> SpendCategory? in saved.kind == .moneyIn ? saved.category : nil } ?? .income
        cardID = payment?.cardID
        destinationCardID = payment?.destinationCardID
        receivedMajor = payment?.destinationAmount?.decimalValue
        receivedIsManual = payment?.destinationAmount != nil
        note = payment?.note ?? ""
        date = payment?.date ?? .now
        attachmentFilename = payment?.attachmentFilename
        editingID = payment?.id
        billID = payment?.billID
        original = payment
        amountIsLoaded = payment != nil
    }

    /// A new payment with its amount already typed: What if I spend → Add as payment.
    convenience init(amount: Money) {
        self.init(editing: nil, currencyCode: amount.currencyCode)
        input = AmountInput(money: amount)
        amountIsLoaded = true
    }

    /// A new payment that starts as a copy of `template`: Today's Log again → Edit amount.
    /// Its amount, category, card and note are filled in; it is dated when the sheet
    /// starts and saved as a new payment, never over the one it was copied from.
    convenience init(template: Payment) {
        self.init(editing: nil, currencyCode: template.amount.currencyCode)
        kind = template.kind
        input = AmountInput(money: template.amount)
        amountIsLoaded = true
        if template.kind == .moneyIn {
            incomeCategory = template.category
        } else {
            category = template.category
        }
        manualCategoryKinds.insert(template.kind)
        cardID = template.cardID
        if template.kind == .move {
            destinationCardID = template.destinationCardID
            receivedMajor = template.destinationAmount?.decimalValue
            receivedIsManual = template.destinationAmount != nil
        }
        note = template.note
    }

    /// When the sheet appears. The store isn't known any earlier: a new payment takes
    /// its clock, its card, and that currency's decimals. One being edited keeps its own.
    func start(in store: MoneyStore) {
        guard !hasStarted else { return }
        hasStarted = true
        if cardID == nil { cardID = store.defaultCard?.id }
        guard !isEditing else { return }
        date = store.refreshLiveClock()
        reviewCurrencyChange(to: currencyCode(in: store))
    }

    /// Amounts are typed in the picked card's currency; the store converts them
    /// to the plan currency at today's rate when saving.
    func currencyCode(in store: MoneyStore) -> String {
        cardID.flatMap { store.card(id: $0) }?.currencyCode ?? store.currencyCode
    }

    var isEditing: Bool { editingID != nil }

    var canSave: Bool { !needsCurrencyReview && input.canCommit && cardID != nil }

    /// Avoid a confirmation for untouched forms or store-supplied defaults.
    /// Partial calculator input and staged attachments are meaningful too.
    var hasMeaningfulDraft: Bool {
        if let original {
            return kind != original.kind ||
                input != AmountInput(money: original.amount) ||
                (kind != .move && (kind == .moneyIn ? incomeCategory : category) != original.category) ||
                cardID != original.cardID || date != original.date || note != original.note ||
                attachmentFilename != original.attachmentFilename ||
                (kind == .move && (destinationCardID != original.destinationCardID ||
                                  receivedMajor != original.destinationAmount?.decimalValue))
        }
        return !input.text.isEmpty || input.isCalculating ||
            !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            attachmentFilename != nil || !followsToday ||
            (kind == .move && (destinationCardID != nil || receivedIsManual))
    }

    func press(_ key: AmountInput.Key) {
        guard !needsCurrencyReview else { return }
        var next = input
        if amountIsLoaded {
            switch key {
            case .digit, .decimal: next = AmountInput(fractionDigits: input.fractionDigits)
            default: break
            }
        }
        if next.press(key) {
            input = next
            amountIsLoaded = false
            keyTicks += 1
        } else {
            refusedTicks += 1
        }
    }

    var canApplyRepeatTemplate: Bool {
        !isEditing && kind == .moneyOut && !hasMeaningfulDraft &&
            !needsCurrencyReview && !manualCategoryKinds.contains(.moneyOut) && cardID != nil
    }

    /// Explicit reuse on an untouched new expense. Account, date and
    /// reviewed currency stay as selected; no receipt, bill or provenance is copied.
    @discardableResult
    func applyRepeatTemplate(_ payment: Payment) -> Bool {
        guard canApplyRepeatTemplate, payment.kind == .moneyOut, payment.billID == nil,
              payment.categoryAllocations == nil, payment.addedBy == nil,
              payment.amount.currencyCode == amountCurrencyCode, payment.amount.minorUnits > 0 else { return false }
        input = AmountInput(money: payment.amount)
        amountIsLoaded = true
        selectCategory(payment.category)
        note = payment.note
        return true
    }

    /// A tap is explicit even when the chip is already selected.
    func selectCategory(_ selection: SpendCategory) {
        switch kind {
        case .moneyOut: category = selection
        case .moneyIn: incomeCategory = selection
        case .move: return
        }
        manualCategoryKinds.insert(kind)
        categoryBeforeSuggestion.removeValue(forKey: kind)
        suggestedCategory = nil
    }

    private func restoreAutomaticCategory(for direction: Payment.Kind) {
        if let previous = categoryBeforeSuggestion.removeValue(forKey: direction) {
            if direction == .moneyIn { incomeCategory = previous }
            else if direction == .moneyOut { category = previous }
        }
        suggestedCategory = nil
    }

    /// Picks "what for" from the note when it matches a past payment's note.
    func suggestCategory(from payments: [Payment], rules: [MerchantRule] = [], revision: Int? = nil) {
        let query = MerchantRule.normalized(note)
        merchantSuggestion = nil
        guard !query.isEmpty, !isEditing, kind != .move else {
            restoreAutomaticCategory(for: kind)
            return
        }
        let key = (payments.count, payments.first?.id, payments.last?.id, revision)
        if revision == nil || foldedNoteIndexKey != key {
            foldedNoteIndexKey = key
            // Keep the newest entry for each exact note before sorting and folding.
            // A repeated merchant costs one substring comparison per keystroke.
            struct Key: Hashable {
                let kind: Payment.Kind
                let note: String
            }
            var latest: [Key: Int] = [:]
            for (index, payment) in payments.enumerated() where !payment.note.isEmpty && payment.kind != .move && payment.addedBy == nil {
                let item = Key(kind: payment.kind, note: payment.note)
                if let old = latest[item], payments[old].date > payment.date { continue }
                latest[item] = index
            }
            foldedNoteIndex = latest.values.sorted { lhs, rhs in
                let left = payments[lhs].date
                let right = payments[rhs].date
                return left != right ? left > right : lhs > rhs
            }.map { index in
                (index, MerchantRule.normalized(payments[index].note))
            }
            exactNotes = [:]
            for item in foldedNoteIndex.reversed() {
                exactNotes[payments[item.index].kind, default: [:]][item.foldedNote] = item.index
            }
        }
        let exact = exactNotes[kind]?[query]
        let prefix = exact ?? foldedNoteIndex.first {
            payments[$0.index].kind == kind && $0.foldedNote.hasPrefix(query)
        }?.index
        if kind == .moneyOut, query.count >= 2 {
            // A typo is only ever offered for explicit completion. Limit fuzzy
            // matching to recent short notes so typing stays predictable.
            let completion = prefix ?? foldedNoteIndex.prefix(64).first {
                payments[$0.index].kind == kind && MerchantRule.closeSpelling(query, $0.foldedNote)
            }?.index
            if let completion, payments[completion].isEveryday { merchantSuggestion = payments[completion] }
        }
        guard !manualCategoryKinds.contains(kind) else { return }
        let category = MerchantRule.match(note: note, kind: kind, rules: rules) ?? (prefix ??
            foldedNoteIndex.first { payments[$0.index].kind == kind && $0.foldedNote.contains(query) }?.index)
            .map { payments[$0].category }
        guard let category else {
            restoreAutomaticCategory(for: kind)
            return
        }
        if categoryBeforeSuggestion[kind] == nil {
            categoryBeforeSuggestion[kind] = kind == .moneyIn ? incomeCategory : self.category
        }
        if kind == .moneyIn { incomeCategory = category } else { self.category = category }
        suggestedCategory = category
    }

    /// Completing a merchant never copies an old amount, date or attachment.
    func merchantChoice(in store: MoneyStore) -> (name: String, account: Card?)? {
        guard let item = merchantSuggestion, kind == .moneyOut, !isEditing,
              foldedNoteIndexKey.revision == store.paymentsRevision else { return nil }
        let account = store.activeCards.first {
            $0.id == item.cardID && $0.id != cardID && $0.isSpendable &&
                $0.currencyCode == item.amount.currencyCode && $0.currencyCode == currencyCode(in: store)
        }
        guard item.note != note || account != nil else { return nil }
        return (item.note, account)
    }

    /// Cards can have their own currency. When the picked card's currency has
    /// different decimals (JPY vs GBP), keep the whole units rather than wiping to 0.
    func matchCurrency(_ code: String) {
        let digits = CurrencyInfo.fractionDigits(for: code)
        guard digits != input.fractionDigits else { return }
        if !input.isEmpty && !input.isCalculating {
            let major = Decimal(input.minorUnits) / Money.scale(input.fractionDigits)
            if let preserved = Money.checked(major: major, currencyCode: code), preserved.minorUnits > 0 {
                input = AmountInput(money: preserved)
                return
            }
        }
        input = AmountInput(fractionDigits: digits)
    }

    /// Never project a balance from unknown cash or a protected historical edit.
    func availableBalanceBefore(_ card: Card, in store: MoneyStore) -> Money? {
        guard let balance = store.availableBalance(of: card),
              original.map({ !store.protectsBalanceHistory($0) }) ?? true else { return nil }
        guard let original, original.date < store.effectiveDateCutoff else { return balance }
        let removed: Int
        if original.kind == .move, original.destinationCardID == card.id,
           let received = original.destinationAmount, received.currencyCode == card.currencyCode {
            guard received.minorUnits > 0 else { return nil }
            removed = -received.minorUnits
        } else if original.cardID == card.id, original.amount.currencyCode == card.currencyCode {
            guard original.amount.minorUnits > 0 else { return nil }
            removed = original.kind == .moneyIn ? -original.amount.minorUnits : original.amount.minorUnits
        } else { return balance }
        let sum = balance.minorUnits.addingReportingOverflow(removed)
        guard !sum.overflow, sum.partialValue != Int.min, sum.partialValue != Int.max else { return nil }
        return Money(minorUnits: sum.partialValue, currencyCode: card.currencyCode)
    }

    /// What today's number does after this payment, in plan-currency minor units.
    enum Meter: Equatable {
        case moneyIn
        case goesTo(cardName: String)
        case left(Int)
        case over(Int)
        case countsOn(Date)
        /// Dated before today, so today's spending doesn't include it.
        case recorded(Date)
        /// An edit that moves what is left today.
        case changed(from: Int, to: Int)
        /// `converted` is set when the amount is typed in another currency.
        case leftAfter(Int, converted: Money?)
        case overAfter(Int, converted: Money?)
    }

    /// Hidden for bill payments, which don't come out of today.
    func meter(in store: MoneyStore) -> Meter? {
        guard !needsCurrencyReview, billID == nil else { return nil }
        if kind == .moneyIn {
            guard !input.isEmpty, let card = cardID.flatMap({ store.card(id: $0) }) else { return .moneyIn }
            return .goesTo(cardName: card.name)
        }
        guard kind == .moneyOut else { return nil }

        guard let allowance = store.availableAllowance else { return nil }
        let remaining = allowance.remainingToday
        if let original, !input.isEmpty { return editMeter(of: original, remaining: remaining, in: store) }
        if input.isEmpty {
            return remaining >= 0 ? .left(remaining) : .over(0.subtractingClamped(remaining))
        }
        guard store.calendar.isDate(date, inSameDayAs: store.now) else {
            return date > store.now ? .countsOn(date) : .recorded(date)
        }
        let typed = Money(minorUnits: input.minorUnits, currencyCode: currencyCode(in: store))
        guard let inPlan = store.toPlanCurrency(typed) else { return nil }
        let converted = typed.currencyCode == store.currencyCode ? nil : inPlan
        let left = remaining.subtractingClamped(inPlan.minorUnits)
        return left >= 0
            ? .leftAfter(left, converted: converted)
            : .overAfter(0.subtractingClamped(left), converted: converted)
    }

    /// Today's number already holds the saved payment: take that out, put the edit in.
    private func editMeter(of original: Payment, remaining: Int, in store: MoneyStore) -> Meter? {
        func todays(_ money: Money, on day: Date, from card: Card.ID?) -> Int? {
            guard store.calendar.isDate(day, inSameDayAs: store.now),
                  card.flatMap({ store.card(id: $0) })?.skipsDailyNumber != true else { return 0 }
            return store.toPlanCurrency(money)?.minorUnits
        }
        let typed = Money(minorUnits: input.minorUnits, currencyCode: currencyCode(in: store))
        guard let before = original.kind == .moneyOut
                  ? todays(original.amount, on: original.date, from: original.cardID) : 0,
              let after = todays(typed, on: date, from: cardID) else { return nil }
        let left = remaining.addingClamped(before).subtractingClamped(after)
        if left < 0 { return .overAfter(0.subtractingClamped(left), converted: nil) }
        if left == remaining { return .left(left) }
        return remaining >= 0 ? .changed(from: remaining, to: left) : .leftAfter(left, converted: nil)
    }

    func makePayment(currencyCode: String, destinationCurrency: String? = nil) -> Payment? {
        guard canSave, (!hasStarted || amountCurrencyCode == currencyCode), let cardID else { return nil }
        let amount = Money(minorUnits: input.minorUnits, currencyCode: currencyCode)
        var destinationAmount: Money?
        if kind == .move {
            guard let destinationCardID, destinationCardID != cardID, let destinationCurrency else { return nil }
            if destinationCurrency == currencyCode { destinationAmount = amount }
            else {
                guard let receivedMajor, let received = Money.checked(major: receivedMajor, currencyCode: destinationCurrency), received.minorUnits > 0 else { return nil }
                destinationAmount = received
            }
        }
        var payment = Payment(
            id: editingID ?? UUID(),
            kind: kind,
            amount: amount,
            category: kind == .moneyIn ? incomeCategory : category,
            cardID: cardID,
            note: note.trimmingCharacters(in: .whitespaces),
            date: date,
            billID: billID,
            destinationCardID: kind == .move ? destinationCardID : nil,
            destinationAmount: destinationAmount
        )
        payment.attachmentFilename = attachmentFilename
        return payment
    }
}
