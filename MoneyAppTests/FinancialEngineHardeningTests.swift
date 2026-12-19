import Foundation
import Testing
@testable import MoneyApp

// MARK: - Deterministic Seeded PRNG (SplitMix64)

private struct SeededPRNG {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound))
        guard span < UInt64.max else { return Int(bitPattern: UInt(truncatingIfNeeded: next())) }
        let offset = next() % (span &+ 1)
        return Int(Int64(range.lowerBound) &+ Int64(bitPattern: offset))
    }

    mutating func shuffle<T>(_ array: inout [T]) {
        guard array.count > 1 else { return }
        for i in stride(from: array.count - 1, through: 1, by: -1) {
            let j = int(in: 0...i)
            array.swapAt(i, j)
        }
    }
}

// MARK: - 1. Decimal JSON Round-Trip Drift Fuzzing & Backward Compatibility

struct DecimalJSONRoundTripFuzzTests {
    @Test func decimalFXRatesSurvive1000RoundTripsThroughMoneySnapshotAndFamilyRecordSet() throws {
        var rng = SeededPRNG(seed: 0xD3C1_AA11_2026)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt

        let card = Card(name: "FX Card", currencyCode: "EUR", tint: .violet, openingBalance: 100_000)
        let fixedQuotients: [Decimal] = [
            Decimal(1) / Decimal(3),
            Decimal(1) / Decimal(7),
            Decimal(1) / Decimal(190),
            Decimal(string: "0.005625", locale: Locale(identifier: "en_US_POSIX"))!,
            Decimal(string: "512.123456789012345678", locale: Locale(identifier: "en_US_POSIX"))!,
            Decimal(string: "0.918273645546372819", locale: Locale(identifier: "en_US_POSIX"))!,
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for index in 0..<1_000 {
            let rate: Decimal
            if index < fixedQuotients.count {
                rate = fixedQuotients[index]
            } else {
                let numerator = Decimal(rng.int(in: 1...999_999_999))
                let denominator = Decimal(rng.int(in: 1...999_999_999))
                rate = numerator / denominator
            }
            let minor = rng.int(in: 1...10_000_000)
            let amount = Money(minorUnits: minor, currencyCode: "EUR")
            let planAmount = try #require(Money.checked(major: amount.decimalValue * rate, currencyCode: "USD"))
            let evidence = HistoricalFXEvidence(
                sourceCurrency: "EUR",
                targetCurrency: "USD",
                rate: rate,
                requestedDay: "2026-12-19",
                effectiveDay: "2026-12-19",
                matchKind: .exact
            )
            var payment = Payment(
                kind: .moneyOut,
                amount: amount,
                planAmount: planAmount,
                category: .groceries,
                cardID: card.id,
                note: "FX-\(index)",
                date: now
            )
            payment.planRate = rate
            payment.historicalFX = evidence
            #expect(payment.hasValidHistoricalFX)

            var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
            snapshot.cards = [card]
            snapshot.payments = [payment]
            let rateTable = RateTable(base: "USD", rates: ["USD": 1, "EUR": rate], updatedAt: now)

            let encodedSnapshot = try encoder.encode(snapshot)
            let decodedSnapshot = try decoder.decode(MoneySnapshot.self, from: encodedSnapshot)
            let restored = try #require(decodedSnapshot.payments.first)
            #expect(restored.planRate == rate, "Snapshot planRate drifted at index \(index)")
            #expect(restored.historicalFX?.rate == rate, "Snapshot historicalFX.rate drifted at index \(index)")
            #expect(restored.hasValidHistoricalFX, "hasValidHistoricalFX failed after round-trip at index \(index)")
            let decodedTable = try decoder.decode(RateTable.self, from: try encoder.encode(rateTable))
            #expect(decodedTable.rates["EUR"] == rate, "RateTable rate drifted at index \(index)")

            if index < 50 {
                let spaceID = UUID()
                let record = FamilyRecord(spaceID: spaceID, body: .payment(payment))
                let set = try FamilyRecordSet(spaceID: spaceID, records: [
                    FamilyRecord(spaceID: spaceID, body: .plan(snapshot.plan)),
                    FamilyRecord(spaceID: spaceID, body: .card(card)),
                    record,
                ])
                let decodedSet = try decoder.decode(FamilyRecordSet.self, from: try encoder.encode(set))
                if let stored = decodedSet.records[record.key], case .payment(let familyPayment) = stored.body {
                    #expect(familyPayment.planRate == rate)
                    #expect(familyPayment.hasValidHistoricalFX)
                } else {
                    Issue.record("Missing payment in decoded FamilyRecordSet")
                }
            }
        }
    }

    @Test func legacyNumericJSONDecimalPayloadsDecodeBackwardCompatibly() throws {
        let legacyRateTableJSON = """
        {
          "base": "USD",
          "rates": { "USD": 1, "EUR": 0.925, "KZT": 495.5 },
          "updatedAt": 780000000
        }
        """
        let table = try JSONDecoder().decode(RateTable.self, from: Data(legacyRateTableJSON.utf8))
        #expect(table.rates["USD"] == 1)
        #expect(table.rates["EUR"] == Decimal(string: "0.925", locale: Locale(identifier: "en_US_POSIX")))
        #expect(table.rates["KZT"] == Decimal(string: "495.5", locale: Locale(identifier: "en_US_POSIX")))

        let legacyEvidenceJSON = """
        {
          "sourceCurrency": "EUR",
          "targetCurrency": "USD",
          "rate": 1.085,
          "requestedDay": "2026-12-19",
          "effectiveDay": "2026-12-19",
          "matchKind": "exact"
        }
        """
        let evidence = try JSONDecoder().decode(HistoricalFXEvidence.self, from: Data(legacyEvidenceJSON.utf8))
        #expect(evidence.rate == Decimal(string: "1.085", locale: Locale(identifier: "en_US_POSIX")))
        #expect(evidence.isValid)
    }
}

// MARK: - 2. Shuffled-Ledger Equivalence Fuzzing & Tracked-Card Refund / ReserveCap Invariants

@MainActor
struct ShuffledLedgerEquivalenceFuzzTests {
    @Test func shuffledMixedLedgerPreservesAllDerivedFinancialSurfaces() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12))!
        let equalDay = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 0))!

        let debit = Card(name: "Main Debit", currencyCode: "USD", tint: .violet, openingBalance: 200_000, isSpendable: true)
        let credit = Card(name: "Tracked Credit", currencyCode: "USD", tint: .violet, openingBalance: 0, isSpendable: false)
        let euroCard = Card(name: "Euro Card", currencyCode: "EUR", tint: .mint, openingBalance: 50_000, isSpendable: true)

        let bill = Bill(name: "Internet", amount: Money(minorUnits: 5_000, currencyCode: "USD"), dueDate: calendar.date(from: DateComponents(year: 2026, month: 11, day: 20))!, paidOn: equalDay)

        // Mix expenses, income, tracked-card equal-timestamp charge + payoff move, tracked-card refund,
        // cross-currency transfer, and bill payment.
        var ccPayoff = Payment(kind: .move, amount: Money(minorUnits: 12_000, currencyCode: "USD"), planAmount: Money(minorUnits: 12_000, currencyCode: "USD"), category: .other, cardID: debit.id, note: "CC Payoff", date: equalDay, destinationCardID: credit.id, destinationAmount: Money(minorUnits: 12_000, currencyCode: "USD"))
        ccPayoff.destinationPlanAmount = Money(minorUnits: 12_000, currencyCode: "USD")
        var lunch = Payment(kind: .moneyOut, amount: Money(minorUnits: 2_000, currencyCode: "EUR"), planAmount: Money(minorUnits: 2_200, currencyCode: "USD"), category: .eatingOut, cardID: euroCard.id, note: "Lunch", date: now)
        lunch.planRate = Decimal(string: "1.1", locale: Locale(identifier: "en_US_POSIX"))

        let basePayments: [Payment] = [
            Payment(kind: .moneyOut, amount: Money(minorUnits: 12_000, currencyCode: "USD"), category: .shopping, cardID: credit.id, note: "CC Purchase", date: equalDay),
            ccPayoff,
            Payment(kind: .moneyOut, amount: Money(minorUnits: 4_000, currencyCode: "USD"), category: .groceries, cardID: credit.id, note: "CC Groceries", date: now),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 1_500, currencyCode: "USD"), category: .refund, cardID: credit.id, note: "CC Partial Refund", date: now),
            Payment(kind: .moneyOut, amount: Money(minorUnits: 5_000, currencyCode: "USD"), category: .bills, cardID: debit.id, note: "Internet", date: equalDay, billID: bill.id),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 30_000, currencyCode: "USD"), category: .income, cardID: debit.id, note: "Bonus", date: now),
            lunch,
        ]

        var plan = SpendingPlan(limit: Money(minorUnits: 255_000, currencyCode: "USD"), start: start, end: end, rhythm: .monthly, monthlyAnchorDay: 1)
        plan.cycleOpeningCash = 255_000

        let rates = RateTable(base: "USD", rates: ["USD": 1, "EUR": Decimal(string: "0.9", locale: Locale(identifier: "en_US_POSIX"))!], updatedAt: now)
        let cards = [debit, credit, euroCard]

        func evaluate(_ payments: [Payment]) throws -> (
            balances: [Int],
            netWorth: Int,
            limit: Int?,
            remainingToday: Int,
            dailyAmount: Int,
            chartsTotal: Int,
            biggestID: UUID?,
            reportNetUSD: Int?
        ) {
            var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
            snapshot.plan = plan
            snapshot.cards = cards
            snapshot.payments = payments
            snapshot.bills = [bill]
            let store = MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
            let limit = CycleRoller.limit(for: plan, payments: payments, cards: cards)?.minorUnits
            let allowance = AllowanceCalculator.computeWithPool(plan: plan, payments: payments, bills: [bill], now: now, calendar: calendar, rates: rates).allowance
            let charts = store.chartsModel(offset: 0, customRange: nil)
            let report = try PersonalReportData(
                payments: payments, cards: cards, customCategories: [],
                range: HistoryDateRange(start: start, end: now), now: now, calendar: calendar,
                locale: Locale(identifier: "en_US"), includeNotes: false, budget: nil
            )
            let netUSD = report.currencies.first(where: { $0.currencyCode == "USD" })?.net
            return (
                cards.map { store.balanceValuation(of: $0).balance.minorUnits },
                store.netWorth.total,
                limit,
                allowance.remainingToday,
                allowance.dailyAmount,
                charts.totalSpent,
                charts.biggestPayment?.id,
                netUSD
            )
        }

        let baseline = try evaluate(basePayments)
        var rng = SeededPRNG(seed: 0x540F_F1E1)
        for _ in 0..<500 {
            var shuffled = basePayments
            rng.shuffle(&shuffled)
            let current = try evaluate(shuffled)
            #expect(current.balances == baseline.balances)
            #expect(current.netWorth == baseline.netWorth)
            #expect(current.limit == baseline.limit)
            #expect(current.remainingToday == baseline.remainingToday)
            #expect(current.dailyAmount == baseline.dailyAmount)
            #expect(current.chartsTotal == baseline.chartsTotal)
            #expect(current.biggestID == baseline.biggestID)
            #expect(current.reportNetUSD == baseline.reportNetUSD)
        }
    }

    @Test func trackedCardRefundRestoresCycleBudgetAndReserveCapDoesNotSelfReference() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10))!

        let debit = Card(name: "Debit", currencyCode: "USD", tint: .violet, openingBalance: 100_000, isSpendable: true)
        let credit = Card(name: "Credit", currencyCode: "USD", tint: .violet, openingBalance: 0, isSpendable: false)
        var plan = SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "USD"), start: start, end: end)
        plan.cycleOpeningCash = 100_000

        let purchase = Payment(kind: .moneyOut, amount: Money(minorUnits: 20_000, currencyCode: "USD"), category: .shopping, cardID: credit.id, date: now)
        let fullRefund = Payment(kind: .moneyIn, amount: Money(minorUnits: 20_000, currencyCode: "USD"), category: .refund, cardID: credit.id, date: now)

        let limitWithRefund = CycleRoller.limit(for: plan, payments: [purchase, fullRefund], cards: [debit, credit])
        // Opening 100_000 + tracked refund credit 20_000 = 120_000; minus spentBefore 20_000 = net 100_000.
        #expect(limitWithRefund?.minorUnits == 120_000)

        // Prior-cycle refund with zero current-cycle spend on tracked card must not fabricate spendable cash.
        let unbackedRefund = Payment(kind: .moneyIn, amount: Money(minorUnits: 20_000, currencyCode: "USD"), category: .refund, cardID: credit.id, date: now)
        #expect(CycleRoller.limit(for: plan, payments: [unbackedRefund], cards: [debit, credit])?.minorUnits == 100_000)

        // reserveCap must NOT self-reference plan.setAside when an unvalued foreign bill exists.
        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
        plan.setAside = 80_000
        snapshot.plan = plan
        snapshot.cards = [debit]
        snapshot.bills = [Bill(name: "Foreign Bill", amount: Money(minorUnits: 5_000, currencyCode: "EUR"), dueDate: now.addingTimeInterval(86_400))]
        let store = MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
        #expect(store.maxSetAside == 0)
    }
}

// MARK: - 3. 3-Digit Fraction & 3-Decimal Currency Import Matrix

struct ThreeDigitAndThreeDecimalImportMatrixTests {
    @Test("CSVImporter rejects 1000x misparses on 3-digit fractions and 3-decimal currencies", arguments: [
        ("0.500", 2, 50 as Int?),
        ("0.505", 2, nil),
        ("12.345", 2, nil),
        ("1234.500", 2, 123_450),
        ("1234.505", 2, nil),
        ("0.500", 0, nil),
        ("12.345", 0, nil),
        ("1,500", 2, 150_000),
        ("1,500", 0, 1_500),
        ("1,500", 3, nil),
        ("1.500", 3, 1_500),
        ("0.500", 3, 500),
    ])
    func csvImportMatrix(raw: String, digits: Int, expected: Int?) {
        #expect(CSVImporter.parseAmount(raw, fractionDigits: digits) == expected)
    }

    @Test func receiptAndSpokenParsersMatchPrecisionAndZeroDecimalRules() {
        // ReceiptParser inherits safe 3-digit & 3-decimal rules and supports ungrouped JPY/KRW.
        #expect(ReceiptParser.parse(lines: ["Shop", "TOTAL 0.500"], fractionDigits: 2).total == 50)
        #expect(ReceiptParser.parse(lines: ["Shop", "TOTAL 12.345"], fractionDigits: 2).total == nil)
        #expect(ReceiptParser.parse(lines: ["Shop", "TOTAL 1,500"], fractionDigits: 3).total == nil)
        #expect(ReceiptParser.parse(lines: ["Shop", "TOTAL 1.500"], fractionDigits: 3).total == 1_500)
        #expect(ReceiptParser.amounts(in: "Cafe ¥850", fractionDigits: 0) == [850])
        #expect(ReceiptParser.amounts(in: "Market ₩900", fractionDigits: 0) == [900])

        // SpokenPaymentParser.parse rejects sub-minor truncation just like review().
        #expect(SpokenPaymentParser.parse("coffee 0.500", fractionDigits: 2).first?.minorUnits == 50)
        #expect(SpokenPaymentParser.parse("coffee 12.345", fractionDigits: 2).isEmpty)
        #expect(SpokenPaymentParser.parse("coffee 4.99", fractionDigits: 0).isEmpty)
        #expect(SpokenPaymentParser.parse("rent 1,500", fractionDigits: 3).isEmpty)
        #expect(SpokenPaymentParser.parse("coffee 1.500", fractionDigits: 3).first?.minorUnits == 1_500)
    }
}

// MARK: - 4. Leap-Year, DST, Timezone-Travel & Early-Pay Schedule Boundaries

@MainActor
struct ScheduleAndCalendarBoundaryTests {
    @Test func leapYearAndMonthEndAnchoringDoNotDrift() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let jan31 = calendar.date(from: DateComponents(year: 2024, month: 1, day: 31))!
        let feb29 = calendar.date(from: DateComponents(year: 2024, month: 2, day: 29))!
        let mar31 = calendar.date(from: DateComponents(year: 2024, month: 3, day: 31))!
        let feb28_2025 = calendar.date(from: DateComponents(year: 2025, month: 2, day: 28))!

        #expect(PayRhythm.monthly.nextPayday(after: jan31, lastCycleDays: 31, calendar: calendar, monthlyAnchorDay: 31) == feb29)
        #expect(PayRhythm.monthly.nextPayday(after: feb29, lastCycleDays: 29, calendar: calendar, monthlyAnchorDay: 31) == mar31)
        let jan31_2025 = calendar.date(from: DateComponents(year: 2025, month: 1, day: 31))!
        #expect(PayRhythm.monthly.nextPayday(after: jan31_2025, lastCycleDays: 31, calendar: calendar, monthlyAnchorDay: 31) == feb28_2025)

        // Yearly Feb 29 clamps to Feb 28 in non-leap 2025, then returns to Feb 29 in leap 2028.
        var yearlyBill = Bill(name: "Leap Sub", amount: Money(minorUnits: 1_000, currencyCode: "USD"), dueDate: feb29, repeats: .yearly)
        yearlyBill.scheduleAnchor = feb29
        let plan2025End = calendar.date(from: DateComponents(year: 2025, month: 3, day: 1))!
        let materialized2025 = CycleRoller.materialize([yearlyBill], before: plan2025End, calendar: calendar)
        #expect(materialized2025.contains { calendar.isDate($0.dueDate, inSameDayAs: feb28_2025) })

        // saveSpoken on Jan 31 preserves scheduleAnchor = Jan 31 so recurring monthly bill never drifts to the 28th.
        let card = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 10_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: jan31, calendar: calendar)
        snapshot.cards = [card]
        let store = MoneyStore(snapshot: snapshot, now: jan31, calendar: calendar)
        let spoken = SpokenPayment(note: "Netflix", minorUnits: 1_500, kind: .moneyOut, category: .bills, repeats: .monthly)
        #expect(store.saveSpoken([spoken], cardID: card.id, persistImmediately: false))
        #expect(store.bills.first?.scheduleAnchor == jan31)
    }

    @Test func dstSpringForwardAndFallBackPreserveExactCalendarDayCounts() {
        for tzID in ["Europe/London", "America/New_York"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: tzID)!
            // Spring forward (23h day) & fall back (25h day) in 2026.
            let marStart = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
            let aprStart = calendar.date(from: DateComponents(year: 2026, month: 4, day: 1))!
            let days = AllowanceCalculator.daysLeft(from: marStart, to: aprStart, calendar: calendar)
            #expect(days == 31, "Expected 31 calendar days across spring DST in \(tzID)")

            let octStart = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!
            let novStart = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
            #expect(AllowanceCalculator.daysLeft(from: octStart, to: novStart, calendar: calendar) == 31)
        }
    }

    @Test func earlyPaidBillsAreNeverDoubleCountedAndRollCapsAt400Cycles() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10))!
        let dueLater = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25))!
        let card = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let plan = SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "USD"), start: start, end: end)

        // Bill due Nov 25, paid early on Nov 5 (before today).
        let earlyBill = Bill(name: "Rent", amount: Money(minorUnits: 30_000, currencyCode: "USD"), dueDate: dueLater, paidOn: calendar.date(from: DateComponents(year: 2026, month: 11, day: 5))!)
        let payment = Payment(kind: .moneyOut, amount: Money(minorUnits: 30_000, currencyCode: "USD"), category: .bills, cardID: card.id, date: calendar.date(from: DateComponents(year: 2026, month: 11, day: 5))!, billID: earlyBill.id)

        let computed = AllowanceCalculator.computeWithPool(plan: plan, payments: [payment], bills: [earlyBill], now: today, calendar: calendar, rates: nil)
        // Pool must be 100_000 - 30_000 = 70_000 (never 40_000 from double-counting).
        #expect(computed.remainingPool == 70_000)

        // Multi-cycle roll across >400 weekly cycles must terminate safely without infinite loop.
        let weeklyPlan = SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"),
                                      start: calendar.date(from: DateComponents(year: 2015, month: 1, day: 1))!,
                                      end: calendar.date(from: DateComponents(year: 2015, month: 1, day: 8))!,
                                      rhythm: .weekly)
        let farFuture = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19))!
        let rolled = try #require(CycleRoller.roll(plan: weeklyPlan, bills: [], payments: [], cards: [card], now: farFuture, calendar: calendar, convert: { $0 }))
        #expect(rolled.archived.count <= 400)
    }
}

// MARK: - 5. 10,000-Iteration Rounding, Overflow & Keypad State-Machine Fuzzing

struct RoundingOverflowAndKeypadFuzzTests {
    @Test func divideRoundedFuzz10000IterationsNeverTrapsAndRespectsHalfAwayFromZero() {
        var rng = SeededPRNG(seed: 0xD1F1_DE01)
        let extremes = [Int.min, Int.min + 1, -1, 0, 1, Int.max - 1, Int.max]
        for n in extremes {
            for d in [1, 2, 3, 7, 30, 366, Int.max] {
                _ = AllowanceCalculator.divideRounded(n, by: d)
            }
        }
        for _ in 0..<10_000 {
            let n = rng.int(in: -10_000_000_000...10_000_000_000)
            let d = rng.int(in: 1...366)
            let q = AllowanceCalculator.divideRounded(n, by: d)
            let diff = abs(q * d - n)
            #expect(diff * 2 <= d)
            if diff * 2 == d {
                // Half-away-from-zero tie-break.
                #expect(abs(q * d) > abs(n))
            }
        }
        // Display formatting matches half-away-from-zero when hiding fractions.
        let en = Locale(identifier: "en_US")
        #expect(Money(minorUnits: 250, currencyCode: "USD").formatted(locale: en, showsFraction: false) == "$3")
        #expect(Money(minorUnits: -250, currencyCode: "USD").formatted(locale: en, showsFraction: false) == "-$3")
    }

    @Test func amountInputKeystrokeFuzzAndRateTableExtremeFuzzNeverTrap() {
        var rng = SeededPRNG(seed: 0xA000_1907)
        let keys: [AmountInput.Key] = [
            .digit(0), .digit(1), .digit(5), .digit(9),
            .decimal, .delete, .operation(.add), .operation(.subtract),
            .operation(.multiply), .operation(.divide), .equals,
        ]
        for digits in 0...9 {
            var input = AmountInput(fractionDigits: digits)
            for _ in 0..<200 {
                let key = keys[rng.int(in: 0...(keys.count - 1))]
                _ = input.press(key)
                #expect(input.minorUnits >= 0)
                #expect((input.pendingOperator != nil) == (input.accumulated != nil))
            }
        }

        let codes = ["JPY", "USD", "KWD"]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<2_000 {
            let from = codes[rng.int(in: 0...2)]
            let to = codes[rng.int(in: 0...2)]
            let rawRate = Decimal(rng.int(in: 1...1_000_000)) / Decimal(rng.int(in: 1...1_000_000))
            let table = RateTable(base: "USD", rates: ["USD": 1, "JPY": rawRate * 100, "KWD": rawRate], updatedAt: now)
            let money = Money(minorUnits: rng.int(in: 0...10_000_000), currencyCode: from)
            if let converted = table.convert(money, to: to) {
                #expect(converted.currencyCode == to)
                #expect(converted.minorUnits >= 0)
            }
        }
    }
}

// MARK: - 6. Cross-Surface Agreement Invariant Suite

@MainActor
struct CrossSurfaceAgreementInvariantTests {
    @Test func allSurfacesAgreeOnRandomizedSingleAndMultiCurrencyLedgers() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20))!
        let card = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 150_000)

        var rng = SeededPRNG(seed: 0xC505_50AF)
        let categories: [SpendCategory] = [.groceries, .transport, .eatingOut, .shopping]
        var payments: [Payment] = []
        for i in 0..<25 {
            let dayOffset = rng.int(in: 0...19)
            let date = calendar.date(byAdding: .day, value: dayOffset, to: start)!
            let amount = Money(minorUnits: rng.int(in: 100...4_000), currencyCode: "USD")
            let category = categories[i % categories.count]
            payments.append(Payment(kind: .moneyOut, amount: amount, category: category, cardID: card.id, note: "P\(i)", date: date))
        }
        // Also add an unconverted foreign payment to verify history & spent(on:) agree with Charts (omit pending).
        let pendingForeign = Payment(
            kind: .moneyOut,
            amount: Money(minorUnits: 5_000, currencyCode: "EUR"),
            planAmount: Money(minorUnits: 5_000, currencyCode: "EUR"), // wrong currency / unconverted
            category: .groceries,
            cardID: card.id,
            note: "Unconverted",
            date: now
        )
        payments.append(pendingForeign)

        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
        snapshot.plan = SpendingPlan(limit: Money(minorUnits: 150_000, currencyCode: "USD"), start: start, end: end)
        snapshot.plan.cycleOpeningCash = 150_000
        snapshot.cards = [card]
        snapshot.payments = payments

        let store = MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
        let charts = store.chartsModel(offset: 0, customRange: nil)

        // Charts totalSpent == sum(store.spent(on:)) == sum(daySections.totalOut) == sum(historySpendingByDay).
        let sumCategorySpent = categories.map { store.spent(on: $0) }.clampedSum
        let sumDaySections = store.daySections(matching: "", filter: .all).map(\.totalOut.minorUnits).clampedSum
        let sumHistoryByDay = store.historySpendingByDay.values.map(\.minorUnits).clampedSum
        #expect(charts.totalSpent == sumCategorySpent)
        #expect(charts.totalSpent == sumDaySections)
        #expect(charts.totalSpent == sumHistoryByDay)

        // BudgetAllocationSegments conserves limit exactly.
        if let util = charts.utilization, let seg = BudgetAllocationSegments(limit: snapshot.plan.limit.minorUnits, spent: util.spent, reserved: util.reserved) {
            #expect(seg.spent + seg.reserved + seg.available == snapshot.plan.limit.minorUnits)
        }

        // WidgetSnapshot agrees with store.allowance.remainingToday.
        let widget = store.widgetSnapshot
        #expect(widget.remainingToday == store.allowance.remainingToday)
    }
}

// MARK: - 7. Family Checkpoint Sequence & 3-Way Merge Property Fuzzer

struct FamilyCheckpointAndMergePropertyFuzzTests {
    @Test func familyCheckpointSequenceFuzzPreservesDiskValidationInvariant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "koppi-cp-fuzz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let spaceID = UUID()
        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: "fuzz-owner")
        let binding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: "fuzz-owner")
        var storage = FamilyLedgerStorage(scope: scope, root: root)
        let empty = try await storage.createEmpty(currencyCode: "USD", now: now, calendar: calendar)
        let card = Card(name: "Fuzz Card", currencyCode: "USD", tint: .violet, openingBalance: 50_000)
        var snap = empty.snapshot
        snap.cards = [card]
        let committed = try await storage.commit(snap, expecting: empty.revision)
        var current = try await storage.startOwnerSync(
            emptyServer: try FamilyServerSnapshot(binding: binding, entries: []),
            expecting: committed.revision
        )

        var rng = SeededPRNG(seed: 0xFA01_1700)
        var serverEntries: [FamilyRecordKey: FamilyServerRecord] = [:]
        var tag: UInt8 = 1

        for step in 0..<40 {
            let op = rng.int(in: 0...4)
            switch op {
            case 0: // local commit
                var next = current.snapshot
                next.payments.append(Payment(amount: Money(minorUnits: rng.int(in: 100...900), currencyCode: "USD"), category: .groceries, cardID: card.id, note: "S\(step)", date: now))
                if let updated = try? await storage.commit(next, expecting: current.revision) {
                    current = updated
                }
            case 1: // prepareUpload + acknowledgeUpload
                if let prep = try? await storage.prepareUpload(expecting: current.revision) {
                    tag &+= 1
                    let saved = prep.attempt.items.map { item in
                        FamilyServerRecord(value: item.value, systemFields: Data([max(1, tag)]), ledgerHead: item.value.key == .plan ? prep.attempt.id : nil)
                    }
                    for entry in saved { serverEntries[entry.value.key] = entry }
                    current = try await storage.acknowledgeUpload(attemptID: prep.attempt.id, saved: saved)
                }
            case 2: // acceptRemote (when no upload in flight)
                if current.checkpoint?.inFlight == nil,
                   let remote = try? FamilyServerSnapshot(binding: binding, entries: Array(serverEntries.values)) {
                    current = try await storage.acceptRemote(remote)
                }
            case 3: // simulated restart (close + openExisting -> resumed())
                await storage.close()
                let reopened = FamilyLedgerStorage(scope: scope, root: root)
                let loaded = try await reopened.openExisting()
                #expect(loaded.snapshot.payments == current.snapshot.payments)
                storage = reopened
                current = loaded
            default:
                break
            }
            if let cp = current.checkpoint {
                try cp.validate(spaceID: spaceID)
            }
        }
        await storage.close()
    }

    @Test func threeWayMergeIsSymmetricAndIdempotent() throws {
        let spaceID = UUID()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let card = Card(name: "Card", currencyCode: "USD", tint: .violet, openingBalance: 10_000)
        let pA = Payment(amount: Money(minorUnits: 500, currencyCode: "USD"), category: .groceries, cardID: card.id, note: "A", date: now)
        let pB = Payment(amount: Money(minorUnits: 800, currencyCode: "USD"), category: .transport, cardID: card.id, note: "B", date: now)

        let baseSnap = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
        let planRec = FamilyRecord(spaceID: spaceID, body: .plan(baseSnap.plan))
        let cardRec = FamilyRecord(spaceID: spaceID, body: .card(card))
        let base = try FamilyRecordSet(spaceID: spaceID, records: [planRec, cardRec])
        let sideA = try FamilyRecordSet(spaceID: spaceID, records: [planRec, cardRec, FamilyRecord(spaceID: spaceID, body: .payment(pA))])
        let sideB = try FamilyRecordSet(spaceID: spaceID, records: [planRec, cardRec, FamilyRecord(spaceID: spaceID, body: .payment(pB))])

        // Symmetry: merge(base, A, B) == merge(base, B, A)
        let ab = try FamilyRecordSetMerge.resolve(base: base, local: sideA, remote: sideB, preservingLocal: nil)
        let ba = try FamilyRecordSetMerge.resolve(base: base, local: sideB, remote: sideA, preservingLocal: nil)
        guard case .merged(let mergedAB, _) = ab, case .merged(let mergedBA, _) = ba else {
            Issue.record("Expected clean symmetric merge")
            return
        }
        #expect(mergedAB == mergedBA)

        // Idempotency: merge(merged, merged, merged) == merged
        let idem = try FamilyRecordSetMerge.resolve(base: mergedAB, local: mergedAB, remote: mergedAB, preservingLocal: nil)
        guard case .merged(let mergedAgain, _) = idem else {
            Issue.record("Expected idempotent merge")
            return
        }
        #expect(mergedAgain == mergedAB)
    }
}
