import Foundation
import Testing
@testable import MoneyApp

/// Small reproducible generator. No dependency, network access or private data.
/// Every failure can be reproduced from the seed and iteration.
private struct FinancialFixtureGenerator {
    var state: UInt64 = 0xC0FFEE42
    mutating func next(_ bound: Int) -> Int {
        precondition(bound > 0)
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(bound))
    }
}

@MainActor
struct FinancialInvariantPropertyTests {
    private let date = Date(timeIntervalSince1970: 1_797_000_000)
    private let calendar = Calendar(identifier: .gregorian)

    @Test func generatedMinorUnitAmountsNeverLosePrecision() {
        var random = FinancialFixtureGenerator()
        for index in 0..<1_000 {
            let digits = [0, 2, 3][random.next(3)]
            let whole = random.next(1_000_000) + 1
            let scale = [1, 10, 100, 1000][digits]
            let fraction = random.next(scale)
            let sign = random.next(2) == 0 ? -1 : 1
            let suffix = digits == 0 ? "" : "." + String(repeating: "0", count: max(0, digits - String(fraction).count)) + String(fraction)
            let raw = (sign == -1 ? "-" : "") + String(whole) + suffix
            // Three decimal digits in a 0/2-decimal currency remain an
            // existing grouping convention. Use 4+ digits to test excess
            // fractional precision without that ambiguity.
            let excess = digits == 0 ? ".0001" : suffix + String(repeating: "0", count: max(0, 4 - digits - 1)) + "1"
            #expect(CSVImporter.parseAmount(raw, fractionDigits: digits) == sign * (whole * scale + fraction), "seed C0FFEE42, iteration \(index)")
            #expect(CSVImporter.parseAmount((sign == -1 ? "-" : "") + String(whole) + excess, fractionDigits: digits) == nil, "seed C0FFEE42, iteration \(index)")
        }
    }

    @Test func generatedAuthoritativeRowsAreIdempotentAndAccountScoped() throws {
        var random = FinancialFixtureGenerator()
        let account = UUID()
        let another = UUID()
        var rows: [ImportedRow] = []
        var payments: [Payment] = []
        for index in 0..<1_000 {
            let identity = try #require(StatementIdentity.make(source: .ofx, account: ["synthetic-account"], reference: "ref-\(index)"))
            let currency = ["USD", "JPY", "KWD", "EUR", "KZT"][random.next(5)]
            let units = random.next(10_000) + 1
            let incoming = random.next(2) == 0
            let day = date.addingTimeInterval(Double(random.next(60)) * 86_400)
            let row = ImportedRow(date: day, minorUnits: units, isMoneyIn: incoming, note: "Merchant \(random.next(8))",
                                  category: incoming ? .income : .other, currencyCode: currency,
                                  statementProvenance: .init(source: .ofx, identity: identity))
            var payment = Payment(kind: incoming ? .moneyIn : .moneyOut, amount: Money(minorUnits: units, currencyCode: currency),
                                  category: row.category, cardID: account, note: "Different imported description", date: day)
            payment.statementProvenance = row.statementProvenance
            rows.append(row)
            payments.append(payment)
        }
        for currency in ["USD", "JPY", "KWD", "EUR", "KZT"] {
            let selected = rows.filter { $0.currencyCode == currency }
            let first = StatementDeduplication.classify(selected, payments: [], currency: currency, cardID: account, calendar: calendar)
            #expect(first.newRows.count == selected.count)
            let repeated = StatementDeduplication.classify(selected, payments: payments, currency: currency, cardID: account, calendar: calendar)
            #expect(repeated.newRows.isEmpty)
            #expect(repeated.conflictIDs.isEmpty)
            let wrongAccount = StatementDeduplication.classify(selected, payments: payments, currency: currency, cardID: another, calendar: calendar)
            #expect(wrongAccount.conflictIDs == Set(selected.map(\.id)))
            let reversed = StatementDeduplication.classify(Array(selected.reversed()), payments: Array(payments.reversed()),
                                                            currency: currency, cardID: account, calendar: calendar)
            #expect(reversed.newRows.isEmpty && reversed.conflictIDs.isEmpty)
        }
    }

    @Test func generatedSameCurrencyTransfersConserveBothLegs() {
        var random = FinancialFixtureGenerator()
        let first = UUID(), second = UUID()
        var totalsByCurrency: [String: [Card.ID: Int]] = [:]
        var overflowed = Set<Card.ID>()
        for index in 0..<2_000 {
            let currency = ["USD", "JPY", "KWD", "KZT"][random.next(4)]
            let source = random.next(2) == 0 ? first : second
            let destination = source == first ? second : first
            let amount = Money(minorUnits: random.next(100_000) + 1, currencyCode: currency)
            let transfer = Payment(kind: .move, amount: amount, category: .other, cardID: source,
                                   destinationCardID: destination, destinationAmount: amount)
            // Never combine minor units from different currencies.
            var totals = totalsByCurrency[currency, default: [:]]
            transfer.accumulateMovements(into: &totals, overflowed: &overflowed)
            totalsByCurrency[currency] = totals
            #expect(totals[first, default: 0] + totals[second, default: 0] == 0, "seed C0FFEE42, iteration \(index)")
            #expect(transfer.movement(on: source) == -amount.minorUnits)
            #expect(transfer.movement(on: destination) == amount.minorUnits)
        }
        #expect(overflowed.isEmpty)
    }

    @Test func authoritativeImportBatchingAndOrderPreserveFinancialMeaning() throws {
        // Same source identities, currency and account, with no intervening edits.
        // Compare monetary state, not generated local UUIDs or insertion order.
        var random = FinancialFixtureGenerator()
        for currency in ["USD", "JPY", "KWD", "KZT"] {
            let card = Card(name: "Synthetic", currencyCode: currency, tint: .violet, openingBalance: 100_000)
            let seed = MoneySnapshot(cards: [card], payments: [], bills: [],
                plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: currency),
                                   start: date, end: date.addingTimeInterval(86_400)),
                checkItems: [], defaultCardID: card.id)
            let all = MoneyStore(snapshot: seed, now: date, calendar: calendar)
            let batched = MoneyStore(snapshot: seed, now: date, calendar: calendar)
            var rows: [ImportedRow] = []
            var expectedBalance = 100_000
            for index in 0..<24 {
                let units = random.next(2_000) + 1
                let incoming = random.next(2) == 0
                let identity = try #require(StatementIdentity.make(source: .ofx,
                    account: ["synthetic", currency], reference: "batch-\(index)"))
                rows.append(ImportedRow(date: date, minorUnits: units, isMoneyIn: incoming,
                    note: "Synthetic merchant", category: incoming ? .income : .other,
                    currencyCode: currency, statementProvenance: .init(source: .ofx, identity: identity)))
                expectedBalance += incoming ? units : -units
            }
            #expect(all.importPayments(rows, into: card.id) == rows.count)
            let reversed = Array(rows.reversed())
            for offset in stride(from: 0, to: reversed.count, by: 5) {
                let batch = Array(reversed[offset..<min(offset + 5, reversed.count)])
                #expect(batched.importPayments(batch, into: card.id) == batch.count)
            }
            #expect(all.payments.count == rows.count)
            #expect(batched.payments.count == rows.count)
            #expect(all.balance(of: card).minorUnits == expectedBalance)
            #expect(batched.balance(of: card).minorUnits == expectedBalance)
            for row in rows {
                let identity = try #require(row.statementProvenance?.identity)
                let a = try #require(all.payments.first { $0.statementProvenance?.identity == identity })
                let b = try #require(batched.payments.first { $0.statementProvenance?.identity == identity })
                #expect(a.amount == b.amount)
                #expect(a.amount.minorUnits == row.minorUnits)
                #expect(a.kind == b.kind)
                #expect(a.kind == (row.isMoneyIn ? .moneyIn : .moneyOut))
                #expect(a.category == b.category)
                #expect(a.date == b.date)
            }
            #expect(batched.importPayments(rows, into: card.id) == 0)
            #expect(batched.payments.count == rows.count)
            #expect(batched.balance(of: card).minorUnits == expectedBalance)
        }
    }

    @Test func failedStatementCommitCannotLeaveProvenanceOrMoneyBehind() throws {
        let card = Card(name: "Synthetic", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let seed = MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id)
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let identity = try #require(StatementIdentity.make(source: .ofx, account: ["synthetic"], reference: "unique"))
        let row = ImportedRow(date: date, minorUnits: 500, isMoneyIn: false, note: "Synthetic merchant", category: .other,
                              currencyCode: "USD", statementProvenance: .init(source: .ofx, identity: identity))
        let before = store.snapshot
        #expect(store.importPayments([row], into: card.id) == 0)
        #expect(store.payments == before.payments)
        #expect(store.cards == before.cards)
        #expect(store.balance(of: card).minorUnits == 100_000)
    }

    @Test func conflictingImportCommitModesRejectBeforeMutatingAnyState() throws {
        let card = Card(name: "Synthetic", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let seed = MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"),
                               start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id)
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar)
        let payment = Payment(amount: Money(minorUnits: 500, currencyCode: "USD"),
                              category: .other, cardID: card.id, date: date.addingTimeInterval(-86_400))
        let before = store.snapshot
        #expect(throws: CocoaError.self) {
            try store.commitImportedPayments([payment], preservingBalanceOf: card.id, revisedAdjustments: [])
        }
        #expect(store.cards == before.cards)
        #expect(store.payments == before.payments)
        #expect(store.plan == before.plan)
        #expect(store.bills == before.bills)
        #expect(store.balance(of: card).minorUnits == 100_000)
    }

    @Test func failedPreservingBalanceImportRestoresOpeningAndPlan() throws {
        let card = Card(name: "Synthetic", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let seed = MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"),
                               start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id)
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let payment = Payment(amount: Money(minorUnits: 500, currencyCode: "USD"),
                              category: .other, cardID: card.id, date: date.addingTimeInterval(-86_400))
        let before = store.snapshot
        #expect(throws: CocoaError.self) {
            try store.commitImportedPayments([payment], preservingBalanceOf: card.id)
        }
        #expect(store.cards == before.cards)
        #expect(store.payments == before.payments)
        #expect(store.plan == before.plan)
        #expect(store.bills == before.bills)
        #expect(store.balance(of: card).minorUnits == 100_000)
    }

    @Test func diagnosticExportContainsOnlyIssueCodesAndCounts() throws {
        let card = Card(name: "private-account-name", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        var payment = Payment(amount: Money(minorUnits: 123_456, currencyCode: "USD"), category: .other,
                              cardID: UUID(), note: "private-merchant-name", date: date)
        payment.statementProvenance = .init(source: .csv, documentDigest: "private-document-sentinel")
        let seed = MoneySnapshot(cards: [card], payments: [payment], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [])
        let counts = LedgerIntegrityAudit.inspect(seed).diagnosticCounts
        #expect(counts == ["missingAccount": 1, "malformedProvenance": 1])
        let encoded = String(decoding: try JSONEncoder().encode(counts), as: UTF8.self)
        for secret in [card.name, payment.note, payment.id.uuidString, payment.cardID.uuidString, "123456", "private-document-sentinel"] {
            #expect(!encoded.contains(secret))
        }
    }

    @Test func fileEvidenceDoesNotClaimAuthenticatedBankAccess() {
        #expect(StatementFileFormat.ofx.evidence == .structuredExport)
        #expect(StatementFileFormat.camt.evidence == .structuredExport)
        #expect(StatementFileFormat.csv.evidence == .tabularOrLegacyExport)
        #expect(StatementFileFormat.image.evidence == .reconstructedDocument)
        #expect(StatementFileFormat.pdf.requiresFullReview)
        #expect(StatementFileFormat.image.requiresFullReview)
    }
}
