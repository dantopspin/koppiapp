import Foundation

struct Payment: Identifiable, Hashable, Codable, Sendable {
    enum Kind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
        case moneyOut
        case moneyIn
        /// Moving money between your own cards is never money in or out.
        case move

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .moneyOut: "Money out"
            case .moneyIn: "Money in"
            case .move: "Move money"
            }
        }
    }

    let id: UUID
    var kind: Kind
    /// Actual account movement in its own currency; source instructed amounts are separate evidence.
    var amount: Money
    /// The amount in the plan's currency at the rate on the payment's date,
    /// so past months never change. Equal to `amount` for same-currency payments.
    var planAmount: Money
    var category: SpendCategory
    var cardID: Card.ID
    /// Both legs of a transfer live in one record. Nil denotes a legacy one-sided move.
    var destinationCardID: Card.ID?
    var destinationAmount: Money?
    /// Frozen plan-currency valuation of the credited leg, not an inferred exchange amount.
    var destinationPlanAmount: Money?
    var destinationPlanRate: Decimal?
    var note: String
    var date: Date
    /// Set when this payment pays a bill.
    var billID: Bill.ID?
    /// Plan-currency units per 1 unit of `amount`, fixed when the payment was saved.
    /// `nil` for same-currency payments, or while waiting for rates (see `isConversionPending`).
    var planRate: Decimal?
    /// Known publication provenance for newly valued historical expenses and credits.
    /// Older frozen rates are intentionally not assigned invented provenance.
    var historicalFX: HistoricalFXEvidence? = nil
    /// A missing past-day valuation must not use today's spot rate in allowance.
    var historicalFXPending: Bool? = nil

    var hasValidHistoricalFX: Bool {
        if historicalFXPending == true {
            return historicalFX == nil && kind != .move && planRate == nil &&
                amount.currencyCode != planAmount.currencyCode && planAmount.minorUnits == 0
        }
        guard let evidence = historicalFX else { return true }
        return kind != .move && evidence.isValid &&
            evidence.sourceCurrency == amount.currencyCode && evidence.targetCurrency == planAmount.currencyCode &&
            evidence.rate == planRate &&
            Money.checked(major: amount.decimalValue * evidence.rate, currencyCode: evidence.targetCurrency) == planAmount
    }

    /// Who added it in a shared plan. `nil` means you.
    var addedBy: String?
    /// Local private attachment filename stored in `AttachmentStore` (never inline blob).
    var attachmentFilename: String? = nil
    /// Optional user-reviewed receipt details; never raw OCR or extra movements.
    var receiptEvidence: ReceiptEvidence? = nil

    var hasValidReceiptEvidence: Bool {
        guard let receiptEvidence else { return true }
        return kind == .moneyOut && addedBy == nil && attachmentFilename?.isEmpty == false && receiptEvidence.isValid
    }
    /// Optional source evidence, independent of the internal payment UUID.
    var statementProvenance: StatementProvenance? = nil
    /// Additional independently reviewed statement evidence, optional for pre-v19 files.
    var additionalStatementProvenance: [StatementProvenance]? = nil

    var allStatementProvenance: [StatementProvenance] {
        (statementProvenance.map { [$0] } ?? []) + (additionalStatementProvenance ?? [])
    }

    var statementIdentities: [StatementIdentity] {
        allStatementProvenance.compactMap(\.identity)
    }

    /// One authoritative reference per format, even across different account scopes.
    var hasConsistentStatementEvidence: Bool {
        let identities = statementIdentities
        return allStatementProvenance.allSatisfy { evidence in
            (evidence.identity.map { $0.source == evidence.source } ?? true) &&
                (evidence.booking?.isValid ?? true)
        } && Set(identities.map(\.source)).count == identities.count &&
            (additionalStatementProvenance ?? []).allSatisfy { $0.identity != nil } &&
            ((additionalStatementProvenance ?? []).isEmpty || statementProvenance != nil)
    }

    func canAttachStatementEvidence(_ evidence: StatementProvenance) -> Bool {
        guard hasConsistentStatementEvidence, let identity = evidence.identity,
              identity.source == evidence.source,
              evidence.booking?.matches(amount: amount, incoming: kind == .moneyIn) ?? true else { return false }
        return !statementIdentities.contains { $0.source == identity.source }
    }

    /// Only call after explicit review. Preserve the first source and all financial fields.
    @discardableResult
    mutating func attachStatementEvidence(_ evidence: StatementProvenance) -> Bool {
        guard canAttachStatementEvidence(evidence) else { return false }
        if statementProvenance == nil {
            statementProvenance = evidence
        } else {
            additionalStatementProvenance = (additionalStatementProvenance ?? []) + [evidence]
        }
        return true
    }

    /// Original alert evidence, not an authoritative statement identity.
    var bankAlertEvidence: BankAlertEvidence? = nil

    /// Explicitly reviewed relationship to a separately booked transfer. The
    /// fee remains an independent expense even when the transfer is deleted.
    var linkedTransferID: UUID? = nil

    var hasValidTransferFeeLink: Bool {
        guard let linkedTransferID else { return true }
        return linkedTransferID != id && kind == .moneyOut && addedBy == nil && billID == nil
    }

    /// A retained historical link may be unresolved after deletion or edits.
    /// Never infer a replacement from a matching amount, note or date.
    func isFee(for transfer: Payment) -> Bool {
        guard hasValidTransferFeeLink, linkedTransferID == transfer.id,
              amount.minorUnits > 0, transfer.kind == .move, transfer.addedBy == nil,
              transfer.billID == nil, transfer.amount.minorUnits > 0,
              let destination = transfer.destinationCardID, destination != transfer.cardID,
              let received = transfer.destinationAmount, received.minorUnits > 0,
              received.currencyCode != transfer.amount.currencyCode || received == transfer.amount else { return false }
        return (cardID == transfer.cardID && amount.currencyCode == transfer.amount.currencyCode) ||
            (cardID == destination && amount.currencyCode == received.currencyCode)
    }

    /// Explicit association of a separately booked refund with its purchase.
    /// The credit keeps its own account, currency, amount and booking date.
    var refundedPurchaseID: UUID? = nil

    var hasValidRefundLink: Bool {
        guard let refundedPurchaseID else { return true }
        return refundedPurchaseID != id && kind == .moneyIn && category == .refund &&
            addedBy == nil && billID == nil && linkedTransferID == nil
    }

    func isRefund(for purchase: Payment) -> Bool {
        guard hasValidRefundLink, refundedPurchaseID == purchase.id,
              kind == .moneyIn, category == .refund, amount.minorUnits > 0,
              purchase.kind == .moneyOut, purchase.addedBy == nil,
              purchase.amount.minorUnits > 0, purchase.amount.currencyCode == amount.currencyCode,
              purchase.cardID == cardID, date.timeIntervalSinceReferenceDate.isFinite,
              purchase.date.timeIntervalSinceReferenceDate.isFinite, date >= purchase.date else { return false }
        return true
    }

    /// All supplied credits must be authoritative, compatible and distinct.
    /// Use subtraction from the purchase cap to avoid overflow on corrupt data.
    /// Nil means the association needs review, not a zero refund.
    func remainingRefundableUnits(linkedRefunds: [Payment]) -> Int? {
        guard kind == .moneyOut, addedBy == nil, amount.minorUnits > 0 else { return nil }
        var remaining = amount.minorUnits
        var seen = Set<UUID>()
        for refund in linkedRefunds {
            guard seen.insert(refund.id).inserted, refund.isRefund(for: self),
                  refund.amount.minorUnits <= remaining else { return nil }
            remaining -= refund.amount.minorUnits
        }
        return remaining
    }

    /// Explicit allocation of one account debit, not separate payments.
    var categoryAllocations: [CategoryAllocation]? = nil

    private enum CodingKeys: String, CodingKey {
        case id, kind, amount, planAmount, category, cardID
        case destinationCardID, destinationAmount, destinationPlanAmount, destinationPlanRate
        case note, date, billID, planRate, historicalFX, historicalFXPending
        case addedBy, attachmentFilename, receiptEvidence
        case statementProvenance, additionalStatementProvenance, bankAlertEvidence
        case linkedTransferID, refundedPurchaseID, categoryAllocations
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        amount = try container.decode(Money.self, forKey: .amount)
        planAmount = try container.decode(Money.self, forKey: .planAmount)
        category = try container.decode(SpendCategory.self, forKey: .category)
        cardID = try container.decode(Card.ID.self, forKey: .cardID)
        destinationCardID = try container.decodeIfPresent(Card.ID.self, forKey: .destinationCardID)
        destinationAmount = try container.decodeIfPresent(Money.self, forKey: .destinationAmount)
        destinationPlanAmount = try container.decodeIfPresent(Money.self, forKey: .destinationPlanAmount)
        destinationPlanRate = try ExactDecimalCoding.decodeIfPresent(from: container, forKey: .destinationPlanRate)
        note = try container.decode(String.self, forKey: .note)
        date = try container.decode(Date.self, forKey: .date)
        billID = try container.decodeIfPresent(Bill.ID.self, forKey: .billID)
        planRate = try ExactDecimalCoding.decodeIfPresent(from: container, forKey: .planRate)
        historicalFX = try container.decodeIfPresent(HistoricalFXEvidence.self, forKey: .historicalFX)
        historicalFXPending = try container.decodeIfPresent(Bool.self, forKey: .historicalFXPending)
        addedBy = try container.decodeIfPresent(String.self, forKey: .addedBy)
        attachmentFilename = try container.decodeIfPresent(String.self, forKey: .attachmentFilename)
        receiptEvidence = try container.decodeIfPresent(ReceiptEvidence.self, forKey: .receiptEvidence)
        statementProvenance = try container.decodeIfPresent(StatementProvenance.self, forKey: .statementProvenance)
        additionalStatementProvenance = try container.decodeIfPresent([StatementProvenance].self, forKey: .additionalStatementProvenance)
        bankAlertEvidence = try container.decodeIfPresent(BankAlertEvidence.self, forKey: .bankAlertEvidence)
        linkedTransferID = try container.decodeIfPresent(UUID.self, forKey: .linkedTransferID)
        refundedPurchaseID = try container.decodeIfPresent(UUID.self, forKey: .refundedPurchaseID)
        categoryAllocations = try container.decodeIfPresent([CategoryAllocation].self, forKey: .categoryAllocations)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(amount, forKey: .amount)
        try container.encode(planAmount, forKey: .planAmount)
        try container.encode(category, forKey: .category)
        try container.encode(cardID, forKey: .cardID)
        try container.encodeIfPresent(destinationCardID, forKey: .destinationCardID)
        try container.encodeIfPresent(destinationAmount, forKey: .destinationAmount)
        try container.encodeIfPresent(destinationPlanAmount, forKey: .destinationPlanAmount)
        try ExactDecimalCoding.encodeIfPresent(destinationPlanRate, to: &container, forKey: .destinationPlanRate)
        try container.encode(note, forKey: .note)
        try container.encode(date, forKey: .date)
        try container.encodeIfPresent(billID, forKey: .billID)
        try ExactDecimalCoding.encodeIfPresent(planRate, to: &container, forKey: .planRate)
        try container.encodeIfPresent(historicalFX, forKey: .historicalFX)
        try container.encodeIfPresent(historicalFXPending, forKey: .historicalFXPending)
        try container.encodeIfPresent(addedBy, forKey: .addedBy)
        try container.encodeIfPresent(attachmentFilename, forKey: .attachmentFilename)
        try container.encodeIfPresent(receiptEvidence, forKey: .receiptEvidence)
        try container.encodeIfPresent(statementProvenance, forKey: .statementProvenance)
        try container.encodeIfPresent(additionalStatementProvenance, forKey: .additionalStatementProvenance)
        try container.encodeIfPresent(bankAlertEvidence, forKey: .bankAlertEvidence)
        try container.encodeIfPresent(linkedTransferID, forKey: .linkedTransferID)
        try container.encodeIfPresent(refundedPurchaseID, forKey: .refundedPurchaseID)
        try container.encodeIfPresent(categoryAllocations, forKey: .categoryAllocations)
    }

    var allocatedCategories: [SpendCategory] {
        categoryAllocations?.map(\.category) ?? [category]
    }

    var hasValidCategoryAllocations: Bool {
        guard let allocations = categoryAllocations else { return true }
        guard kind == .moneyOut, billID == nil, addedBy == nil,
              (2...CategoryAllocation.maximumCount).contains(allocations.count),
              allocations.first?.category == category,
              Set(allocations.map(\.category)).count == allocations.count,
              amount.minorUnits > 0 else { return false }
        var remaining = amount.minorUnits
        for allocation in allocations {
            let validCategory: Bool
            if case .custom = allocation.category { validCategory = true }
            else { validCategory = SpendCategory.spending.contains(allocation.category) }
            guard allocation.minorUnits > 0, allocation.minorUnits <= remaining, validCategory else { return false }
            remaining -= allocation.minorUnits
        }
        return remaining == 0
    }

    /// Distribute the already-valued total, using full-width integer arithmetic
    /// and largest remainders. Never independently convert each portion.
    func categoryUnits(total: Int) -> [CategoryAllocation] {
        guard let allocations = categoryAllocations, hasValidCategoryAllocations, total >= 0 else {
            return [CategoryAllocation(category: category, minorUnits: total)]
        }
        let denominator = UInt(amount.minorUnits)
        var parts: [(category: SpendCategory, units: Int, remainder: UInt)] = allocations.map { item in
            let product = UInt(total).multipliedFullWidth(by: UInt(item.minorUnits))
            let division = denominator.dividingFullWidth(product)
            return (item.category, Int(division.quotient), division.remainder)
        }
        var remaining = total - parts.reduce(0) { $0 + $1.units }
        let order = parts.indices.sorted {
            if parts[$0].remainder != parts[$1].remainder { return parts[$0].remainder > parts[$1].remainder }
            return parts[$0].category.rawValue < parts[$1].category.rawValue
        }
        for index in order where remaining > 0 {
            parts[index].units += 1
            remaining -= 1
        }
        return parts.map { CategoryAllocation(category: $0.category, minorUnits: $0.units) }
    }

    /// Merge portions if custom-category deletion makes their categories equal.
    mutating func replaceAllocatedCategory(_ old: SpendCategory, with replacement: SpendCategory) {
        guard let allocations = categoryAllocations, hasValidCategoryAllocations else {
            if category == old { category = replacement }
            return
        }
        var next: [CategoryAllocation] = []
        for item in allocations {
            let target = item.category == old ? replacement : item.category
            if let index = next.firstIndex(where: { $0.category == target }) {
                next[index].minorUnits += item.minorUnits
            } else {
                next.append(CategoryAllocation(category: target, minorUnits: item.minorUnits))
            }
        }
        category = next[0].category
        categoryAllocations = next.count > 1 ? next : nil
    }

    /// Kind-specific typed payload eliminating contradictory transfer/bill/income combinations.
    enum Payload: Equatable, Hashable, Sendable {
        case expense(billID: Bill.ID?)
        case income
        case transfer(destinationCardID: Card.ID, destinationAmount: Money, destinationPlanAmount: Money?, destinationPlanRate: Decimal?)
        case legacyOneSidedTransfer

        var kind: Kind {
            switch self {
            case .expense: .moneyOut
            case .income: .moneyIn
            case .transfer, .legacyOneSidedTransfer: .move
            }
        }
    }

    /// Typed view of this payment's kind-specific payload.
    var payload: Payload {
        switch kind {
        case .moneyOut:
            .expense(billID: billID)
        case .moneyIn:
            .income
        case .move:
            if let destinationCardID, let destinationAmount {
                .transfer(
                    destinationCardID: destinationCardID,
                    destinationAmount: destinationAmount,
                    destinationPlanAmount: destinationPlanAmount,
                    destinationPlanRate: destinationPlanRate
                )
            } else {
                .legacyOneSidedTransfer
            }
        }
    }

    init(
        id: UUID = UUID(),
        payload: Payload,
        amount: Money,
        planAmount: Money? = nil,
        category: SpendCategory,
        cardID: Card.ID,
        note: String = "",
        date: Date = .now
    ) {
        self.id = id
        self.kind = payload.kind
        self.amount = amount
        self.planAmount = planAmount ?? amount
        self.category = category
        self.cardID = cardID
        self.note = note
        self.date = date
        switch payload {
        case .expense(let billID):
            self.billID = billID
            self.destinationCardID = nil
            self.destinationAmount = nil
            self.destinationPlanAmount = nil
            self.destinationPlanRate = nil
        case .income, .legacyOneSidedTransfer:
            self.billID = nil
            self.destinationCardID = nil
            self.destinationAmount = nil
            self.destinationPlanAmount = nil
            self.destinationPlanRate = nil
        case .transfer(let destCardID, let destAmount, let destPlanAmount, let destPlanRate):
            self.billID = nil
            self.destinationCardID = destCardID
            self.destinationAmount = destAmount
            self.destinationPlanAmount = destPlanAmount
            self.destinationPlanRate = destPlanRate
        }
    }

    init(
        id: UUID = UUID(),
        kind: Kind = .moneyOut,
        amount: Money,
        planAmount: Money? = nil,
        category: SpendCategory,
        cardID: Card.ID,
        note: String = "",
        date: Date = .now,
        billID: Bill.ID? = nil,
        destinationCardID: Card.ID? = nil,
        destinationAmount: Money? = nil
    ) {
        self.id = id
        self.kind = kind
        self.amount = amount
        self.planAmount = planAmount ?? amount
        self.category = category
        self.cardID = cardID
        self.note = note
        self.date = date
        self.billID = kind == .moneyOut ? billID : nil
        self.destinationCardID = kind == .move ? destinationCardID : nil
        self.destinationAmount = kind == .move ? destinationAmount : nil
    }

    func touchesCard(_ id: Card.ID) -> Bool {
        cardID == id || (kind == .move && destinationCardID == id)
    }

    /// Apply both legs to the same ledger pass. Legacy records retain their original behavior.
    func accumulateMovements(into totals: inout [Card.ID: Int]) {
        var overflowed = Set<Card.ID>()
        accumulateMovements(into: &totals, overflowed: &overflowed)
    }

    func accumulateMovements(into totals: inout [Card.ID: Int], overflowed: inout Set<Card.ID>) {
        let source = totals[cardID] ?? 0
        let (next, didOverflow) = kind == .moneyIn
            ? source.addingReportingOverflow(amount.minorUnits)
            : source.subtractingReportingOverflow(amount.minorUnits)
        if didOverflow {
            overflowed.insert(cardID)
            totals[cardID] = kind == .moneyIn ? source.addingClamped(amount.minorUnits) : source.subtractingClamped(amount.minorUnits)
        } else {
            totals[cardID] = next
        }
        if kind == .move, let destinationCardID, let destinationAmount {
            let destination = totals[destinationCardID] ?? 0
            let (next, didOverflow) = destination.addingReportingOverflow(destinationAmount.minorUnits)
            if didOverflow {
                overflowed.insert(destinationCardID)
                totals[destinationCardID] = destination.addingClamped(destinationAmount.minorUnits)
            } else {
                totals[destinationCardID] = next
            }
        }
    }

    func movement(on account: Card.ID) -> Int {
        if cardID == account {
            return kind == .moneyIn ? amount.minorUnits : 0.subtractingClamped(amount.minorUnits)
        }
        if kind == .move, destinationCardID == account { return destinationAmount?.minorUnits ?? 0 }
        return 0
    }

    /// Another currency with no frozen rate yet. Allowance calculation holds funds until valued.
    func isConversionPending(planCurrency: String) -> Bool {
        kind != .move && amount.currencyCode != planCurrency && planRate == nil
    }

    /// Mirrors the valuation path, including legacy frozen values stamped
    /// with the wrong plan currency. A rate alone is not a usable frozen amount.
    func hasUnresolvedAllowanceValue(in currency: String, rates: RateTable?) -> Bool {
        guard amount.currencyCode != currency else { return false }
        if !isConversionPending(planCurrency: currency), planAmount.currencyCode == currency { return false }
        if historicalFXPending == true { return true }
        return rates?.convert(amount, to: currency) == nil
    }

    func allowanceUnits(in currency: String, rates: RateTable?, unresolvedHold: Int) -> Int {
        if amount.currencyCode == currency { return amount.minorUnits }
        if !isConversionPending(planCurrency: currency), planAmount.currencyCode == currency { return planAmount.minorUnits }
        if historicalFXPending == true { return max(0, unresolvedHold) }
        return rates?.convert(amount, to: currency)?.minorUnits ?? max(0, unresolvedHold)
    }

    /// Counted spending: money out of any kind, bills included.
    var isSpending: Bool { kind == .moneyOut }

    /// Everyday spending: money out not linked to a bill.
    var isEveryday: Bool { kind == .moneyOut && billID == nil }

    /// What to show as the row title.
    var displayTitle: String {
        note.isEmpty ? AppLanguage.localized(kind == .move ? kind.title : category.title) : note
    }
}


struct CategoryAllocation: Codable, Hashable, Sendable {
    static let maximumCount = 12
    let category: SpendCategory
    var minorUnits: Int
}


/// The requested civil day is captured at valuation time. It does not shift
/// when the user later changes time zone. A previous publication is not
/// asserted to be a business-day close without provider calendar evidence.
struct HistoricalFXEvidence: Codable, Hashable, Sendable {
    enum MatchKind: String, Codable, Hashable, Sendable {
        case exact, priorPublication, staleEstimate
    }

    let sourceCurrency: String
    let targetCurrency: String
    let rate: Decimal
    let requestedDay: String
    let effectiveDay: String
    let matchKind: MatchKind

    private enum CodingKeys: String, CodingKey {
        case sourceCurrency, targetCurrency, rate, requestedDay, effectiveDay, matchKind
    }

    init(sourceCurrency: String, targetCurrency: String, rate: Decimal,
         requestedDay: String, effectiveDay: String, matchKind: MatchKind) {
        self.sourceCurrency = sourceCurrency
        self.targetCurrency = targetCurrency
        self.rate = rate
        self.requestedDay = requestedDay
        self.effectiveDay = effectiveDay
        self.matchKind = matchKind
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceCurrency = try container.decode(String.self, forKey: .sourceCurrency)
        targetCurrency = try container.decode(String.self, forKey: .targetCurrency)
        rate = try ExactDecimalCoding.decode(from: container, forKey: .rate)
        requestedDay = try container.decode(String.self, forKey: .requestedDay)
        effectiveDay = try container.decode(String.self, forKey: .effectiveDay)
        matchKind = try container.decode(MatchKind.self, forKey: .matchKind)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceCurrency, forKey: .sourceCurrency)
        try container.encode(targetCurrency, forKey: .targetCurrency)
        try container.encode(ExactDecimalCoding.string(from: rate), forKey: .rate)
        try container.encode(requestedDay, forKey: .requestedDay)
        try container.encode(effectiveDay, forKey: .effectiveDay)
        try container.encode(matchKind, forKey: .matchKind)
    }

    var isValid: Bool {
        guard Locale.commonISOCurrencyCodes.contains(sourceCurrency),
              Locale.commonISOCurrencyCodes.contains(targetCurrency),
              sourceCurrency != targetCurrency, !rate.isNaN, rate > 0,
              StatementBookingEvidence.validDay(requestedDay),
              StatementBookingEvidence.validDay(effectiveDay),
              effectiveDay <= requestedDay,
              (effectiveDay == requestedDay ? matchKind == .exact : matchKind != .exact) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd"
        guard let requested = formatter.date(from: requestedDay),
              let published = formatter.date(from: effectiveDay),
              let earliest = calendar.date(byAdding: .day, value: -3, to: requested) else { return false }
        return published >= earliest
    }
}
