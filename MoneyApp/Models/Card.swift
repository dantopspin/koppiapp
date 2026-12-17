import Foundation

/// Any place money sits: bank, credit card, cash, savings, e-wallet.
struct Card: Identifiable, Hashable, Codable, Sendable {
    enum Tint: String, CaseIterable, Codable, Hashable, Sendable {
        case violet, ink, lavender, bone, mint, ocean, sun, berry
        case navy, forest, cocoa, graphite
    }

    /// Nil retains the legacy opening balance contract. A confirmed anchor
    /// establishes confidence only from its boundary, not for earlier history.
    enum BalanceConfidence: Codable, Hashable, Sendable {
        case unknown
        case confirmedFrom(Date)
    }

    let id: UUID
    var name: String
    var currencyCode: String
    var tint: Tint
    var lastFour: String?
    /// Sets the card's starting point. It is never money in.
    var openingBalance: Int
    private(set) var balanceConfidence: BalanceConfidence? = nil

    func hasKnownBalance(at cutoff: Date) -> Bool {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { return false }
        switch balanceConfidence {
        case nil: return true
        case .unknown: return false
        case .confirmedFrom(let boundary):
            return boundary.timeIntervalSinceReferenceDate.isFinite && cutoff >= boundary
        }
    }

    /// Foundation only. Do not create a live tracking account until every
    /// balance consumer can represent unavailable values.
    static func trackingAccount(name: String, currencyCode: String, tint: Tint) -> Self {
        var card = Self(name: name, currencyCode: currencyCode, tint: tint,
                        openingBalance: 0, isSpendable: false)
        card.balanceConfidence = .unknown
        return card
    }

    /// Candidate transformation, not a reconciliation or persistence operation.
    func confirmingTrackingBalance(openingOffset: Int, from boundary: Date) -> Self? {
        guard balanceConfidence == .unknown, isActive, hasValidBalanceConfidence,
              boundary.timeIntervalSinceReferenceDate.isFinite,
              openingOffset != Int.min, openingOffset != Int.max else { return nil }
        var next = self
        next.openingBalance = openingOffset
        next.balanceConfidence = .confirmedFrom(boundary)
        next.isSpendable = true
        return next
    }

    var hasValidBalanceConfidence: Bool {
        switch balanceConfidence {
        case nil: return true
        case .unknown:
            return openingBalance == 0 && !isSpendable && (balanceAdjustments ?? []).isEmpty &&
                (reconciliationCheckpoints ?? []).isEmpty
        case .confirmedFrom(let boundary):
            return boundary.timeIntervalSinceReferenceDate.isFinite &&
                (balanceAdjustments ?? []).allSatisfy {
                    $0.date.timeIntervalSinceReferenceDate.isFinite && $0.date >= boundary
                } && (reconciliationCheckpoints ?? []).allSatisfy { $0.date >= boundary }
        }
    }
    /// Dated corrections, separate from income and spending.
    var balanceAdjustments: [BalanceAdjustment]?
    /// Reviewed source assertions; never included in ledger arithmetic.
    var statementBalances: [StatementBalanceEvidence]? = nil
    /// User-confirmed historical observations; never included in ledger arithmetic.
    var reconciliationCheckpoints: [ReconciliationCheckpoint]? = nil
    /// Whether this card's money is part of the daily number. A credit card or a
    /// savings pot is usually tracked but not lived on.
    var isSpendable: Bool
    /// For a card outside the daily number: whether paying from it still cuts that
    /// number. `nil` means yes, as for a credit card. Off for savings.
    var countsSpending: Bool?
    /// Payments from this card leave the daily number alone.
    var skipsDailyNumber: Bool { !isSpendable && countsSpending == false }
    /// Retired accounts keep all historical transactions and balances but are excluded
    /// from new transactions, Quick Log, capture, and default-account selection.
    var isArchived: Bool?

    var isActive: Bool { isArchived != true }
    /// The look picked on Edit card: an SF Symbol name and a pattern name.
    var symbol: String? = nil
    var pattern: String? = nil

    init(
        id: UUID = UUID(),
        name: String,
        currencyCode: String,
        tint: Tint,
        lastFour: String? = nil,
        openingBalance: Int,
        isSpendable: Bool = true,
        countsSpending: Bool? = nil,
        isArchived: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.currencyCode = currencyCode
        self.tint = tint
        self.lastFour = lastFour
        self.openingBalance = openingBalance
        self.isSpendable = isSpendable
        self.countsSpending = countsSpending
        self.isArchived = isArchived
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, currencyCode, tint, lastFour, openingBalance, isSpendable, balanceAdjustments, isArchived, statementBalances
        case balanceConfidence, reconciliationCheckpoints, countsSpending, symbol, pattern
    }

    /// Cards saved before spendable existed were all lived on, so they stay that way.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        currencyCode = try container.decode(String.self, forKey: .currencyCode)
        tint = try container.decode(Tint.self, forKey: .tint)
        lastFour = try container.decodeIfPresent(String.self, forKey: .lastFour)
        openingBalance = try container.decode(Int.self, forKey: .openingBalance)
        balanceConfidence = try container.decodeIfPresent(BalanceConfidence.self, forKey: .balanceConfidence)
        balanceAdjustments = try container.decodeIfPresent([BalanceAdjustment].self, forKey: .balanceAdjustments)
        statementBalances = try container.decodeIfPresent([StatementBalanceEvidence].self, forKey: .statementBalances)
        reconciliationCheckpoints = try container.decodeIfPresent([ReconciliationCheckpoint].self, forKey: .reconciliationCheckpoints)
        isSpendable = try container.decodeIfPresent(Bool.self, forKey: .isSpendable) ?? true
        countsSpending = try container.decodeIfPresent(Bool.self, forKey: .countsSpending)
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived)
        symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
        pattern = try container.decodeIfPresent(String.self, forKey: .pattern)
        guard hasValidBalanceConfidence else {
            throw DecodingError.dataCorruptedError(forKey: .balanceConfidence, in: container, debugDescription: "Invalid account balance confidence")
        }
    }
}

/// Immutable observation of the balance explicitly confirmed by the user.
/// A later backdated edit may change today's reconstructed history but never
/// rewrites this observation. A checkpoint does not mark transactions cleared.
struct ReconciliationCheckpoint: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    let date: Date
    let recordedBalance: Money
    let actualBalance: Money
    let note: String?

    static func validStored(_ entries: [Self], currency: String) -> Bool {
        Set(entries.map(\.id)).count == entries.count && entries.allSatisfy {
            $0.date.timeIntervalSinceReferenceDate.isFinite &&
            $0.recordedBalance.currencyCode == currency &&
            $0.actualBalance.currencyCode == currency &&
            !$0.actualBalance.minorUnits.subtractingReportingOverflow($0.recordedBalance.minorUnits).overflow
        }
    }
}

struct BalanceAdjustment: Hashable, Codable, Sendable {
    let date: Date
    let delta: Money
    let planDelta: Money?
    var recordedBalance: Money? = nil
    var actualBalance: Money? = nil
    var note: String? = nil
}


/// Dated booked balance asserted by a complete, internally balanced export.
/// Opening observations may refer to a statement-specific boundary.
struct StatementBalanceEvidence: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case opening, closing }
    let source: StatementFileFormat
    let kind: Kind
    let day: String
    let amount: Money
    var documentDigest: String? = nil

    static let maximumPerAccount = 1_000

    var isValid: Bool {
        [.camt, .mt940].contains(source) && StatementBookingEvidence.validDay(day) &&
            Locale.commonISOCurrencyCodes.contains(amount.currencyCode)
    }

    var isPersistable: Bool {
        guard isValid, let documentDigest else { return false }
        return documentDigest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }

    struct Fact: Hashable {
        let source: StatementFileFormat
        let kind: Kind
        let day: String
        let amount: Money
    }
    var fact: Fact { Fact(source: source, kind: kind, day: day, amount: amount) }

    static func validStored(_ evidence: [Self], currency: String) -> Bool {
        evidence.count <= maximumPerAccount &&
            evidence.allSatisfy { $0.isPersistable && $0.amount.currencyCode == currency } &&
            Set(evidence.map(\.fact)).count == evidence.count
    }

    /// Advisory only: the opening balance may not be a verified historical anchor.
    func reconstructedBalance(card: Card, payments: [Payment], calendar: Calendar, cutoff: Date) -> Money? {
        guard kind == .closing, isValid, card.currencyCode == amount.currencyCode else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let end = gregorian.date(byAdding: .day, value: 1, to: date), end <= cutoff,
              card.hasKnownBalance(at: end) else { return nil }
        var total = card.openingBalance
        for payment in payments where payment.touchesCard(card.id) && payment.addedBy == nil {
            guard payment.date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            guard payment.date < end else { continue }
            let movement: Int
            if payment.cardID == card.id {
                guard payment.amount.currencyCode == card.currencyCode, payment.amount.minorUnits > 0,
                      payment.destinationCardID != card.id else { return nil }
                movement = payment.kind == .moneyIn ? payment.amount.minorUnits : -payment.amount.minorUnits
            } else {
                guard payment.kind == .move, let received = payment.destinationAmount,
                      received.currencyCode == card.currencyCode, received.minorUnits > 0 else { return nil }
                movement = received.minorUnits
            }
            let next = total.addingReportingOverflow(movement)
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        for adjustment in card.balanceAdjustments ?? [] {
            guard adjustment.date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            guard adjustment.date < end else { continue }
            guard adjustment.delta.currencyCode == card.currencyCode else { return nil }
            let next = total.addingReportingOverflow(adjustment.delta.minorUnits)
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        return Money(minorUnits: total, currencyCode: card.currencyCode)
    }

    func difference(from reconstructed: Money) -> Money? {
        guard reconstructed.currencyCode == amount.currencyCode else { return nil }
        let delta = amount.minorUnits.subtractingReportingOverflow(reconstructed.minorUnits)
        guard !delta.overflow else { return nil }
        return Money(minorUnits: delta.partialValue, currencyCode: amount.currencyCode)
    }
}
