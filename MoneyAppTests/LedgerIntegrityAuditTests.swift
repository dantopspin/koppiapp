import Foundation
import Testing
@testable import MoneyApp

struct LedgerIntegrityAuditTests {
    private func snapshot() -> MoneySnapshot {
        let card = Card(name: "Local", currencyCode: "USD", tint: .violet, openingBalance: 1_000)
        let other = Card(name: "Second", currencyCode: "USD", tint: .ocean, openingBalance: 1_000)
        let date = Date(timeIntervalSince1970: 1_797_000_000)
        return MoneySnapshot(cards: [card, other], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 1_000, currencyCode: "USD"),
                               start: date, end: date.addingTimeInterval(86_400)), checkItems: [])
    }

    @Test func validLedgerAndSharedPlaceholderAreNotReportedAsErrors() throws {
        var seed = snapshot()
        let first = try #require(seed.cards.first), second = try #require(seed.cards.last)
        seed.payments = [
            Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .groceries, cardID: first.id),
            Payment(kind: .move, amount: Money(minorUnits: 200, currencyCode: "USD"), category: .other,
                    cardID: first.id, destinationCardID: second.id, destinationAmount: Money(minorUnits: 200, currencyCode: "USD"))
        ]
        var remote = Payment(amount: Money(minorUnits: 100, currencyCode: "EUR"), category: .groceries, cardID: UUID())
        remote.addedBy = "Remote participant"
        seed.payments.append(remote)
        let report = LedgerIntegrityAudit.inspect(seed)
        #expect(!report.hasErrors)
        #expect(report.issues.isEmpty)
    }

    @Test func duplicateIdentityAndDuplicatePaymentAreDetectedWithoutMutation() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let identity = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "one"))
        var payment = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .groceries, cardID: card.id)
        payment.statementProvenance = .init(source: .ofx, identity: identity)
        seed.payments = [payment, payment]
        let before = seed.payments
        let report = LedgerIntegrityAudit.inspect(seed)
        #expect(report.hasErrors)
        #expect(report.issues.contains { $0.code == .duplicatePayment })
        #expect(report.issues.contains { $0.code == .duplicateSourceIdentity })
        #expect(seed.payments == before)
    }

    @Test func invalidAccountCurrencyAndTransferAreDetected() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let other = try #require(seed.cards.last)
        seed.payments = [
            Payment(amount: Money(minorUnits: 100, currencyCode: "EUR"), category: .groceries, cardID: card.id),
            Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .groceries, cardID: UUID()),
            Payment(kind: .move, amount: Money(minorUnits: 200, currencyCode: "USD"), category: .other,
                    cardID: card.id, destinationCardID: other.id, destinationAmount: Money(minorUnits: 199, currencyCode: "USD"))
        ]
        let codes = Set(LedgerIntegrityAudit.inspect(seed).issues.map(\.code))
        #expect(codes.contains(.currencyMismatch))
        #expect(codes.contains(.missingAccount))
        #expect(codes.contains(.invalidTransfer))
    }

    @Test func legacyOneSidedTransferIsDiagnosticWarning() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        seed.payments = [Payment(kind: .move, amount: Money(minorUnits: 100, currencyCode: "USD"),
                                 category: .other, cardID: card.id)]
        let report = LedgerIntegrityAudit.inspect(seed)
        #expect(!report.hasErrors)
        #expect(report.issues.map(\.code) == [.legacyTransfer])
    }

    @Test func detectsMovementOverflowAndMalformedDigest() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        var huge = Payment(kind: .moneyIn, amount: Money(minorUnits: Int.max, currencyCode: "USD"),
                           category: .income, cardID: card.id)
        huge.statementProvenance = .init(source: .csv, documentDigest: "not-a-digest")
        seed.payments = [huge, Payment(kind: .moneyIn, amount: Money(minorUnits: 1, currencyCode: "USD"),
                                      category: .income, cardID: card.id)]
        let codes = Set(LedgerIntegrityAudit.inspect(seed).issues.map(\.code))
        #expect(codes.contains(.movementOverflow))
        #expect(codes.contains(.malformedProvenance))
    }

    private func assertion(card: Card, opening: Int = 10_000, closing: Int,
                           start: Date = Date(timeIntervalSince1970: 1_797_000_000),
                           end: Date = Date(timeIntervalSince1970: 1_797_086_400)) -> LedgerIntegrityAudit.BalanceAssertion {
        .init(cardID: card.id, start: start, end: end,
              opening: Money(minorUnits: opening, currencyCode: card.currencyCode),
              closing: Money(minorUnits: closing, currencyCode: card.currencyCode))
    }

    @Test func historicalBalanceUsesExplicitBankAnchorAndHalfOpenPeriod() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let other = try #require(seed.cards.last)
        let check = assertion(card: card, closing: 10_250)
        let debit = Payment(amount: Money(minorUnits: 250, currencyCode: "USD"), category: .other,
                            cardID: card.id, date: check.start)
        let credit = Payment(kind: .moneyIn, amount: Money(minorUnits: 800, currencyCode: "USD"),
                             category: .income, cardID: card.id, date: check.start.addingTimeInterval(1))
        let move = Payment(kind: .move, amount: Money(minorUnits: 300, currencyCode: "USD"),
                           category: .other, cardID: card.id, date: check.start,
                           destinationCardID: other.id, destinationAmount: Money(minorUnits: 300, currencyCode: "USD"))
        let excluded = Payment(amount: debit.amount, category: .other, cardID: card.id, date: check.end)
        let before = Payment(kind: .moneyIn, amount: credit.amount, category: .income,
                             cardID: card.id, date: check.start.addingTimeInterval(-1))
        var remote = Payment(amount: Money(minorUnits: 999, currencyCode: "USD"),
                             category: .other, cardID: card.id, date: check.start)
        remote.addedBy = "Remote"
        seed.payments = [excluded, debit, before, credit, move, remote]
        let original = seed.payments
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
        let mismatch = assertion(card: card, closing: 10_249)
        #expect(LedgerIntegrityAudit.verifyBalance(mismatch, in: seed) ==
                .mismatch(calculated: Money(minorUnits: 10_250, currencyCode: "USD"), expected: mismatch.closing))
        #expect(seed.payments == original)
        #expect(seed.cards.first?.openingBalance == 1_000)
    }

    @Test func historicalBalanceUsesDestinationCurrencyAndArchivedAccount() throws {
        var seed = snapshot()
        let source = try #require(seed.cards.first)
        seed.cards[1].currencyCode = "JPY"
        seed.cards[1].isArchived = true
        let target = try #require(seed.cards.last)
        let check = assertion(card: target, opening: -1_000, closing: 500)
        seed.payments = [Payment(kind: .move, amount: Money(minorUnits: 1_000, currencyCode: "USD"),
                                 category: .other, cardID: source.id, date: check.start,
                                 destinationCardID: target.id, destinationAmount: Money(minorUnits: 1_500, currencyCode: "JPY"))]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
    }

    @Test func historicalBalanceDoesNotCertifyCorruptOrAdjustedHistory() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let check = assertion(card: card, closing: 9_900)
        let debit = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"),
                            category: .other, cardID: card.id, date: check.start)
        seed.payments = [debit, debit]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.duplicatePayment))
        var wrong = debit
        wrong.amount = Money(minorUnits: 100, currencyCode: "EUR")
        seed.payments = [wrong]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.currencyMismatch))
        var legacy = debit
        legacy.kind = .move
        seed.payments = [legacy]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.ambiguousTransfer))
        seed.payments = [debit]
        seed.cards[0].balanceAdjustments = [.init(date: check.start, delta: Money(minorUnits: 100, currencyCode: "USD"), planDelta: nil)]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.adjustmentInPeriod))
        seed.cards[0].balanceAdjustments = [.init(date: check.end, delta: Money(minorUnits: 100, currencyCode: "USD"), planDelta: nil)]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
        let invalid = assertion(card: card, closing: 9_900, start: check.end, end: check.start)
        #expect(LedgerIntegrityAudit.verifyBalance(invalid, in: seed) == .unavailable(.invalidPeriod))
        seed.cards.append(card)
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.invalidAccount))
    }

    @Test func historicalBalanceDetectsDuplicateSourceIdentity() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let check = assertion(card: card, closing: 9_800)
        let identity = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "same"))
        var first = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .other,
                            cardID: card.id, date: check.start)
        var second = Payment(amount: first.amount, category: .other, cardID: card.id, date: check.start)
        first.statementProvenance = .init(source: .ofx, identity: identity)
        second.statementProvenance = first.statementProvenance
        seed.payments = [first, second]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.duplicateSourceIdentity))
        second.date = check.end
        seed.payments = [first, second]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.duplicateSourceIdentity))
    }

    @Test func historicalBalanceExactSumIsOrderIndependentAndNeverClamps() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let check = assertion(card: card, opening: Int.max, closing: Int.max)
        let credit = Payment(kind: .moneyIn, amount: Money(minorUnits: Int.max, currencyCode: "USD"),
                             category: .income, cardID: card.id, date: check.start)
        let debit = Payment(amount: credit.amount, category: .other, cardID: card.id, date: check.start)
        seed.payments = [credit, debit]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
        seed.payments.reverse()
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
        seed.payments = [credit]
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.overflow))
        let min = assertion(card: card, opening: Int.min, closing: -1)
        #expect(LedgerIntegrityAudit.verifyBalance(min, in: seed) == .matches)
        seed.payments = [debit]
        #expect(LedgerIntegrityAudit.verifyBalance(min, in: seed) == .unavailable(.overflow))
    }

    @Test func secondaryStatementIdentityCannotBeReusedAcrossAccountsOrPeriods() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let other = try #require(seed.cards.last)
        let check = assertion(card: card, closing: 9_900)
        let primary = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "primary"))
        let linked = try #require(StatementIdentity.make(source: .csv, account: ["fixture"], reference: "linked"))
        var first = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .other,
                            cardID: card.id, date: check.start)
        first.statementProvenance = .init(source: .ofx, identity: primary)
        first.additionalStatementProvenance = [.init(source: .csv, identity: linked)]
        seed.payments = [first]
        #expect(!LedgerIntegrityAudit.inspect(seed).hasErrors)
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)

        var second = Payment(amount: first.amount, category: .other, cardID: other.id, date: check.end)
        second.statementProvenance = .init(source: .csv, identity: linked)
        seed.payments.append(second)
        let before = seed.payments
        #expect(LedgerIntegrityAudit.inspect(seed).issues.contains { $0.code == .duplicateSourceIdentity })
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.duplicateSourceIdentity))
        #expect(seed.payments == before)

        let differentPrimary = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "second"))
        second.statementProvenance = .init(source: .ofx, identity: differentPrimary)
        second.additionalStatementProvenance = [.init(source: .csv, identity: linked)]
        seed.payments = [second, first]
        #expect(LedgerIntegrityAudit.inspect(seed).issues.contains { $0.code == .duplicateSourceIdentity })
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.duplicateSourceIdentity))
    }

    @Test func malformedAdditionalEvidencePreventsBalanceCertification() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let check = assertion(card: card, closing: 9_900)
        let primary = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "primary"))
        let linked = try #require(StatementIdentity.make(source: .csv, account: ["fixture"], reference: "linked"))
        var payment = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .other,
                              cardID: card.id, date: check.start)
        payment.statementProvenance = .init(source: .ofx, identity: primary)
        let malformedIdentity = StatementIdentity(source: .csv, accountDigest: "invalid", referenceDigest: linked.referenceDigest)
        let invalidBooking = StatementBookingEvidence(bookedAmount: payment.amount, isMoneyIn: false, bookingDay: "2026-02-30")
        let invalidCases: [StatementProvenance] = [
            .init(source: .csv, identity: linked, documentDigest: "invalid"),
            .init(source: .csv, identity: malformedIdentity),
            .init(source: .csv, identity: linked, booking: invalidBooking),
            .init(source: .csv),
            .init(source: .ofx, identity: linked)
        ]
        for evidence in invalidCases {
            payment.additionalStatementProvenance = [evidence]
            seed.payments = [payment]
            #expect(LedgerIntegrityAudit.inspect(seed).issues.contains { $0.code == .malformedProvenance })
            #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.invalidPayment))
        }

        payment.statementProvenance = nil
        payment.additionalStatementProvenance = [.init(source: .csv, identity: linked)]
        seed.payments = [payment]
        #expect(LedgerIntegrityAudit.inspect(seed).issues.contains { $0.code == .malformedProvenance })
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .unavailable(.invalidPayment))
    }

    @Test func structurallyValidOriginalBookingSurvivesLedgerEdit() throws {
        var seed = snapshot()
        let card = try #require(seed.cards.first)
        let check = assertion(card: card, closing: 9_900)
        let identity = try #require(StatementIdentity.make(source: .ofx, account: ["fixture"], reference: "original"))
        var payment = Payment(amount: Money(minorUnits: 100, currencyCode: "USD"), category: .other,
                              cardID: card.id, date: check.start)
        payment.statementProvenance = .init(source: .ofx, identity: identity,
            booking: .init(bookedAmount: Money(minorUnits: 200, currencyCode: "USD"), isMoneyIn: false,
                           bookingDay: "2026-12-01"))
        seed.payments = [payment]
        #expect(!LedgerIntegrityAudit.inspect(seed).hasErrors)
        #expect(LedgerIntegrityAudit.verifyBalance(check, in: seed) == .matches)
    }
}
