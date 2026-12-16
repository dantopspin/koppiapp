import Foundation

/// Diagnostic only. Does not write, normalize, delete or repair any records.
/// Legacy one-sided moves and shared remote account placeholders are recognized.
enum LedgerIntegrityAudit {
    enum Code: String, Hashable, Sendable {
        case duplicateAccount, duplicatePayment, missingAccount, currencyMismatch
        case nonPositivePayment, invalidTransfer, legacyTransfer, movementOverflow
        case adjustmentCurrencyMismatch, malformedProvenance, duplicateSourceIdentity
    }

    struct Issue: Hashable, Sendable {
        let code: Code
        var paymentID: UUID? = nil
        var cardID: Card.ID? = nil

        var isWarning: Bool { code == .legacyTransfer }
    }

    struct Report: Equatable, Sendable {
        let issues: [Issue]
        var hasErrors: Bool { issues.contains { !$0.isWarning } }

        /// The only representation intended for exportable diagnostics. No
        /// internal IDs, descriptions, amounts, dates or source digests.
        var diagnosticCounts: [String: Int] {
            Dictionary(grouping: issues, by: { $0.code.rawValue }).mapValues(\.count)
        }
    }

    static func inspect(_ snapshot: MoneySnapshot) -> Report {
        var issues: [Issue] = []
        var cards: [Card.ID: Card] = [:]
        for card in snapshot.cards {
            if cards.updateValue(card, forKey: card.id) != nil {
                issues.append(.init(code: .duplicateAccount, cardID: card.id))
            }
            for correction in card.balanceAdjustments ?? [] {
                if correction.delta.currencyCode != card.currencyCode ||
                    correction.recordedBalance.map({ $0.currencyCode != card.currencyCode }) == true ||
                    correction.actualBalance.map({ $0.currencyCode != card.currencyCode }) == true {
                    issues.append(.init(code: .adjustmentCurrencyMismatch, cardID: card.id))
                }
            }
        }

        var seenPayments = Set<UUID>()
        var seenIdentities = Set<StatementIdentity>()
        var movements: [Card.ID: Int] = [:]
        var overflowed = Set<Card.ID>()

        for payment in snapshot.payments {
            func flag(_ code: Code, card: Card.ID? = nil) {
                issues.append(.init(code: code, paymentID: payment.id, cardID: card ?? payment.cardID))
            }
            if !seenPayments.insert(payment.id).inserted { flag(.duplicatePayment) }
            if payment.amount.minorUnits <= 0 { flag(.nonPositivePayment) }

            // A remote shared payment intentionally uses a placeholder card.
            // It never contributes to the owner's local account movement totals.
            if payment.addedBy == nil {
                if let card = cards[payment.cardID] {
                    if card.currencyCode != payment.amount.currencyCode { flag(.currencyMismatch) }
                } else { flag(.missingAccount) }
            }

            if payment.kind == .move {
                if payment.addedBy != nil || payment.billID != nil { flag(.invalidTransfer) }
                switch (payment.destinationCardID, payment.destinationAmount) {
                case (nil, nil):
                    flag(.legacyTransfer)
                case (let destination?, nil):
                    if destination == payment.cardID { flag(.invalidTransfer, card: destination) }
                    else { flag(.legacyTransfer, card: destination) }
                case (let destination?, let amount?):
                    if destination == payment.cardID || amount.minorUnits <= 0 ||
                        (amount.currencyCode == payment.amount.currencyCode && amount != payment.amount) {
                        flag(.invalidTransfer, card: destination)
                    }
                    if let card = cards[destination] {
                        if card.currencyCode != amount.currencyCode { flag(.currencyMismatch, card: destination) }
                    } else { flag(.missingAccount, card: destination) }
                case (nil, _?):
                    flag(.invalidTransfer)
                }
            } else if payment.destinationCardID != nil || payment.destinationAmount != nil ||
                        payment.destinationPlanAmount != nil || payment.destinationPlanRate != nil ||
                        (payment.kind == .moneyIn && payment.billID != nil) {
                flag(.invalidTransfer)
            }

            if !hasValidStatementEvidence(payment) { flag(.malformedProvenance) }
            for identity in payment.statementIdentities {
                if !seenIdentities.insert(identity).inserted { flag(.duplicateSourceIdentity) }
            }

            if payment.addedBy == nil {
                // Reuse the authoritative movement primitive and surface its
                // overflow signal rather than trusting the clamped result.
                payment.accumulateMovements(into: &movements, overflowed: &overflowed)
            }
        }

        for cardID in overflowed.sorted(by: { $0.uuidString < $1.uuidString }) {
            issues.append(.init(code: .movementOverflow, cardID: cardID))
        }
        return Report(issues: issues)
    }

    /// Evidence is immutable source history: validate its structure, not equality
    /// with editable ledger amounts or dates.
    private static func hasValidStatementEvidence(_ payment: Payment) -> Bool {
        func isDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard payment.hasConsistentStatementEvidence else { return false }
        return payment.allStatementProvenance.allSatisfy { provenance in
            guard provenance.documentDigest.map(isDigest) ?? true else { return false }
            guard let identity = provenance.identity else { return true }
            return isDigest(identity.accountDigest) && isDigest(identity.referenceDigest) &&
                payment.addedBy == nil && payment.kind != .move
        }
    }

    /// Caller must independently confirm the bank account, currency and statement
    /// coverage. Start is inclusive; end is exclusive. Use the bank's booking
    /// calendar when turning statement dates into these instants.
    /// Bank opening balance is the anchor, not the mutable local openingBalance.
    struct BalanceAssertion: Equatable, Sendable {
        let cardID: Card.ID
        let start: Date
        let end: Date
        let opening: Money
        let closing: Money
    }

    enum BalanceAssertionResult: Equatable, Sendable {
        case matches
        case mismatch(calculated: Money, expected: Money)
        case unavailable(BalanceAssertionFailure)
    }

    enum BalanceAssertionFailure: Equatable, Sendable {
        case invalidPeriod, invalidAccount, currencyMismatch, adjustmentInPeriod
        case duplicatePayment, duplicateSourceIdentity, invalidPayment, ambiguousTransfer
        case overflow
    }

    /// Checks the bank-anchored net movement over a period. Agreement is not
    /// proof of completeness (offsetting errors may cancel). Never writes,
    /// pads balances, converts currencies, or treats available funds as ledger balance.
    static func verifyBalance(_ assertion: BalanceAssertion, in snapshot: MoneySnapshot) -> BalanceAssertionResult {
        guard assertion.start.timeIntervalSinceReferenceDate.isFinite,
              assertion.end.timeIntervalSinceReferenceDate.isFinite,
              assertion.start < assertion.end else { return .unavailable(.invalidPeriod) }
        let accounts = snapshot.cards.filter { $0.id == assertion.cardID }
        guard accounts.count == 1, let card = accounts.first else { return .unavailable(.invalidAccount) }
        guard assertion.opening.currencyCode == card.currencyCode,
              assertion.closing.currencyCode == card.currencyCode else { return .unavailable(.currencyMismatch) }

        func contains(_ date: Date) -> Bool { date >= assertion.start && date < assertion.end }
        // Corrections can include deleted transfer legs, manual adjustments or
        // history-preservation offsets. Do not silently treat them as booked
        // bank activity or use them to manufacture a matching balance.
        guard !(card.balanceAdjustments ?? []).contains(where: {
            !$0.date.timeIntervalSinceReferenceDate.isFinite || contains($0.date)
        }) else { return .unavailable(.adjustmentInPeriod) }

        var positive: [Int] = []
        var negative: [Int] = []
        func append(_ value: Int) {
            if value > 0 { positive.append(value) }
            else if value < 0 { negative.append(value) }
        }
        append(assertion.opening.minorUnits)

        // A duplicate may straddle the period or appear on another account.
        // Count globally, but only reject identities involved in this assertion.
        var ids: [UUID: Int] = [:]
        var identities: [StatementIdentity: Int] = [:]
        for payment in snapshot.payments {
            ids[payment.id, default: 0] += 1
            for identity in payment.statementIdentities {
                identities[identity, default: 0] += 1
            }
        }
        var cardCounts: [Card.ID: Int] = [:]
        var currencies: [Card.ID: String] = [:]
        for account in snapshot.cards {
            cardCounts[account.id, default: 0] += 1
            currencies[account.id] = account.currencyCode
        }
        for payment in snapshot.payments where payment.addedBy == nil && payment.touchesCard(card.id) {
            guard payment.date.timeIntervalSinceReferenceDate.isFinite else { return .unavailable(.invalidPayment) }
            guard contains(payment.date) else { continue }
            guard ids[payment.id] == 1 else { return .unavailable(.duplicatePayment) }
            for identity in payment.statementIdentities {
                guard identities[identity] == 1 else { return .unavailable(.duplicateSourceIdentity) }
            }
            guard payment.amount.minorUnits > 0, hasValidStatementEvidence(payment) else {
                return .unavailable(.invalidPayment)
            }
            guard cardCounts[payment.cardID] == 1,
                  currencies[payment.cardID] == payment.amount.currencyCode else {
                return .unavailable(.currencyMismatch)
            }

            switch payment.kind {
            case .moneyIn, .moneyOut:
                guard payment.destinationCardID == nil, payment.destinationAmount == nil,
                      payment.destinationPlanAmount == nil, payment.destinationPlanRate == nil,
                      payment.kind != .moneyIn || payment.billID == nil else { return .unavailable(.invalidPayment) }
                append(payment.kind == .moneyIn ? payment.amount.minorUnits : -payment.amount.minorUnits)
            case .move:
                guard let destination = payment.destinationCardID, let amount = payment.destinationAmount,
                      destination != payment.cardID, payment.billID == nil, amount.minorUnits > 0,
                      cardCounts[destination] == 1,
                      currencies[destination] == amount.currencyCode,
                      amount.currencyCode != payment.amount.currencyCode || amount == payment.amount else {
                    return .unavailable(.ambiguousTransfer)
                }
                append(payment.cardID == card.id ? -payment.amount.minorUnits : amount.minorUnits)
            }
        }

        // Opposite-sign cancellation first avoids order-dependent false overflow
        // when the exact final total fits in Int. Never negate Int.min or clamp.
        var total = 0
        while !positive.isEmpty || !negative.isEmpty {
            let next: Int
            if total >= 0, let value = negative.popLast() { next = value }
            else if total < 0, let value = positive.popLast() { next = value }
            else if let value = positive.popLast() { next = value }
            else if let value = negative.popLast() { next = value }
            else { break }
            let (sum, overflow) = total.addingReportingOverflow(next)
            guard !overflow else { return .unavailable(.overflow) }
            total = sum
        }

        let calculated = Money(minorUnits: total, currencyCode: card.currencyCode)
        return calculated == assertion.closing ? .matches : .mismatch(calculated: calculated, expected: assertion.closing)
    }
}
