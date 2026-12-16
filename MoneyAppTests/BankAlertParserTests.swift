import Foundation
import Testing
@testable import MoneyApp

struct BankAlertParserTests {
    @Test @MainActor func bankAlertAuthorizationCannotCrossLedgerReplacement() async throws {
        let store = MoneyStore.sample()
        let generation = store.ledgerGeneration
        var replacementPayments: [Payment] = []
        var replacementInbox: [CheckItem] = []
        do {
            try await CatchBankAlertIntent.execute(
                message: "Card payment: USD 12.50 at Coffee Lab",
                store: store,
                hasFinishedOnboarding: true,
                isPro: {
                    store.loadSample()
                    replacementPayments = store.payments
                    replacementInbox = store.checkItems
                    return true
                }
            )
            Issue.record("Expected stale authorization to be rejected")
        } catch {
            #expect((error as? CocoaError)?.code == .userCancelled)
        }
        #expect(store.ledgerGeneration != generation)
        #expect(store.payments == replacementPayments)
        #expect(store.checkItems == replacementInbox)
    }

    @Test func explicitOutgoingAmounts() {
        #expect(BankAlertParser.parse("Purchase USD 12.50")?.amount == Money(minorUnits: 1250, currencyCode: "USD"))
        #expect(BankAlertParser.parse("Покупка 1500 KZT")?.amount == Money(minorUnits: 150000, currencyCode: "KZT"))
        #expect(BankAlertParser.parse("Төлем 15,50 EUR")?.amount == Money(minorUnits: 1550, currencyCode: "EUR"))
    }

    @Test func regionalAndInternationalRealBankSMSFormats() {
        // US Chase / Apple Card style with $, comma thousands, masked card, merchant, and trailing balance
        let chase = BankAlertParser.parse("Chase: You made a $1,250.50 purchase at WHOLE FOODS with card ending in 4321. Balance: $4,100.00", dollarCurrencyCode: "USD")
        #expect(chase?.amount == Money(minorUnits: 125_050, currencyCode: "USD"))
        #expect(chase?.cardLastFour == "4321")
        #expect(chase?.merchant == "WHOLE FOODS with card")

        // Kaspi / Halyk (KZ) style with NBSP thousands separator, ₸, masked card, and trailing balance line
        let kaspi = BankAlertParser.parse("Покупка: 4\u{00A0}500 ₸ в MAGNUM *1234\nДоступно: 120\u{00A0}000 ₸")
        #expect(kaspi?.amount == Money(minorUnits: 450_000, currencyCode: "KZT"))
        #expect(kaspi?.cardLastFour == "1234")
        #expect(kaspi?.merchant == "MAGNUM")

        // Kazakh Halyk style with тг and Қалдық trailing line
        let halyk = BankAlertParser.parse("Сатып алу 2 500,50 тг *9876\nҚалдық: 50 000 тг")
        #expect(halyk?.amount == Money(minorUnits: 250_050, currencyCode: "KZT"))
        #expect(halyk?.cardLastFour == "9876")

        // Russian Tinkoff / Sber style with ₽, NBSP, Ref number, and Остаток
        let tinkoff = BankAlertParser.parse("Покупка 1\u{202F}250,00 ₽ в Пятерочка. Карта *5678. Ref: 984721. Остаток: 45 000 ₽")
        #expect(tinkoff?.amount == Money(minorUnits: 125_000, currencyCode: "RUB"))
        #expect(tinkoff?.cardLastFour == "5678")

        // European decimal/thousands format (1.250,75 €)
        let eu = BankAlertParser.parse("Payment 1.250,75 € at Zara ••7788 09.12.2026 14:32")
        #expect(eu?.amount == Money(minorUnits: 125_075, currencyCode: "EUR"))
        #expect(eu?.cardLastFour == "7788")
        #expect(eu?.merchant == "Zara")

        // UK Monzo / Revolut with £ and Txn ID
        let uk = BankAlertParser.parse("Paid £14.50 at Coffee House *4321 Txn ID: 882199 09/12/2026 09:15")
        #expect(uk?.amount == Money(minorUnits: 1450, currencyCode: "GBP"))
        #expect(uk?.cardLastFour == "4321")
        #expect(uk?.merchant == "Coffee House")
    }

    @Test func unsafeMessagesRejected() {
        for message in ["Balance: USD 300",
                        "Payment USD 12.50 balance USD 300",
                        "Payment USD 12.50 declined",
                        "Payment USD 12.50 refund",
                        "Payment USD 12.50 OTP 1234",
                        "Payment USD 12.345",
                        "Payment USD 0",
                        "Payment USD -12",
                        "Payment -12 USD",
                        "Payment +12 USD",
                        "Payment 12 USD-",
                        "Payment 12 USD+",
                        "Payment −12 USD",
                        "Payment XYZ 12",
                        "USD 12",
                        "Payment USD 12.50 card 1234",
                        "Payment USD 99999999999999999999999999",
                        "Promo: 10% cashback on Payment USD 12.50",
                        "Pending authorization USD 12.50 purchase",
                        "Payment USD 12.50 was not paid",
                        "Payment USD 12.50 due tomorrow",
                        "Upcoming payment USD 12.50 scheduled",
                        "Покупка 1500 KZT в обработке",
                        "Оплата 500 RUB не списано",
                        "Оплата 1500 KZT завтра",
                        "Списание 500 RUB будет списано",
                        "Төлем 1500 KZT ертең",
                        "Төлем 1500 KZT төлеу керек",
                        "Purchase $12.50 and $25.00"] {
            #expect(BankAlertParser.parse(message) == nil, "Expected nil for: \(message)")
        }
    }

    @Test @MainActor func ambiguousMultiAccountRequiresSelectionAndDeduplicates() {
        let c1 = Card(name: "Main", currencyCode: "GBP", tint: .violet, lastFour: "1111", openingBalance: 50_000)
        let c2 = Card(name: "Second", currencyCode: "GBP", tint: .ink, lastFour: "2222", openingBalance: 30_000)
        let plan = SpendingPlan(limit: Money(minorUnits: 80_000, currencyCode: "GBP"), start: .now, end: .now.addingTimeInterval(86_400 * 14))
        let store = MoneyStore(snapshot: MoneySnapshot(cards: [c1, c2], payments: [], bills: [], plan: plan, checkItems: []))
        let amount = Money(minorUnits: 1250, currencyCode: "GBP")

        #expect(store.catchPayment(amount: amount, merchant: "Cafe", source: .bankAlert, cardLastFour: nil))
        #expect(store.checkItems.count == 1)
        #expect(store.checkItems[0].needsCardSelection == true)

        // Rapid duplicate within 120s is deduplicated
        #expect(store.catchPayment(amount: amount, merchant: "Cafe", source: .bankAlert, cardLastFour: nil))
        #expect(store.checkItems.count == 1)

        // With unique lastFour -> selects exact card without ambiguity
        let secondAmount = Money(minorUnits: 2500, currencyCode: "GBP")
        #expect(store.catchPayment(amount: secondAmount, merchant: "Shop", source: .bankAlert, cardLastFour: "2222"))
        #expect(store.checkItems.count == 2)
        #expect(store.checkItems[1].suggestedCardID == c2.id)
        #expect(store.checkItems[1].needsCardSelection == nil)
        #expect(store.catchPayment(amount: secondAmount, merchant: "Shop", source: .bankAlert, cardLastFour: "1111"))
        #expect(store.checkItems.count == 3)
        #expect(store.checkItems.last?.suggestedCardID == c1.id)
        #expect(store.catchPayment(amount: secondAmount, merchant: "Shop", source: .bankAlert, cardLastFour: "1111"))
        #expect(store.checkItems.count == 3)
    }

    @Test func boundedInputStress() {
        for _ in 0..<500 {
            #expect(BankAlertParser.parse(String(repeating: "Payment USD 12 ", count: 1000)) == nil)
            #expect(BankAlertParser.parse("Payment USD 12.50") != nil)
        }
    }
}


extension BankAlertParserTests {
    @Test func threeDecimalCurrencyNeverGuessesAmbiguousCommaGrouping() {
        #expect(BankAlertParser.parse("Payment KWD 1,234") == nil)
        #expect(BankAlertParser.parse("Payment BHD 12,345") == nil)
        #expect(BankAlertParser.parse("Payment KWD 1.234")?.amount == Money(minorUnits: 1234, currencyCode: "KWD"))
        #expect(BankAlertParser.parse("Payment KWD 1,234.567")?.amount == Money(minorUnits: 1_234_567, currencyCode: "KWD"))
        #expect(BankAlertParser.parse("Payment KWD 1.234,567")?.amount == Money(minorUnits: 1_234_567, currencyCode: "KWD"))
        #expect(BankAlertParser.parse("Payment JPY 1,234")?.amount == Money(minorUnits: 1234, currencyCode: "JPY"))
    }

    @Test func malformedGroupingCannotBecomeValidFinancialMovement() {
        for message in [
            "Payment USD 1,2,345.67",
            "Payment USD 12,34.56",
            "Payment USD 1 234,567.89",
            "Payment EUR 1.23.456,78",
            "Payment USD 12'34.56"
        ] {
            #expect(BankAlertParser.parse(message) == nil, "Unsafe grouping: \(message)")
        }
        #expect(BankAlertParser.parse("Payment USD 1,234,567.89")?.amount == Money(minorUnits: 123_456_789, currencyCode: "USD"))
        #expect(BankAlertParser.parse("Payment EUR 1.234.567,89")?.amount == Money(minorUnits: 123_456_789, currencyCode: "EUR"))
        #expect(BankAlertParser.parse("Payment CHF 1'234.50")?.amount == Money(minorUnits: 123_450, currencyCode: "CHF"))
    }
}


extension BankAlertParserTests {
    @Test func referencesRemainPseudonymousAndNeverBecomeStatementIdentity() throws {
        let a = try #require(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab Ref: ABC123456"))
        let b = try #require(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab Reference: ABC123456"))
        let c = try #require(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab Ref: ABC123457"))
        #expect(a.evidence.parserRevision == 4)
        #expect(a.evidence.referenceDigest?.count == 64)
        #expect(a.evidence.referenceDigest == b.evidence.referenceDigest)
        #expect(a.evidence.referenceDigest != c.evidence.referenceDigest)
        #expect(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab")?.evidence.referenceDigest == nil)
        #expect(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab Ref: ABC123456 RRN: 123456789") == nil)
        let encoded = String(decoding: try JSONEncoder().encode(a.evidence), as: UTF8.self)
        #expect(!encoded.contains("ABC123456"))
        #expect(!encoded.contains("Coffee Lab"))
    }

    @MainActor @Test func actualAlertIntentNeverDropsDistinctSamePricePurchases() async throws {
        let card = Card(name: "Fixture", currencyCode: "USD", tint: .violet, lastFour: "1234", openingBalance: 100_000)
        let date = Date.now
        let store = MoneyStore(snapshot: MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id))
        for reference in ["ABC123456", "ABC123457", "ABC123456"] {
            try await CatchBankAlertIntent.execute(message: "Payment USD 12.50 at Coffee Lab *1234 Ref: \(reference)",
                store: store, hasFinishedOnboarding: true, isPro: { true })
        }
        #expect(store.checkItems.count == 3)
        #expect(store.checkItems[0].bankAlertEvidence?.referenceDigest != store.checkItems[1].bankAlertEvidence?.referenceDigest)
        #expect(store.checkItems[0].bankAlertEvidence?.referenceDigest == store.checkItems[2].bankAlertEvidence?.referenceDigest)
        #expect(store.checkItems[2].isMaybeDuplicate)
        #expect(store.payments.isEmpty)
        #expect(store.balance(of: card).minorUnits == 100_000)
    }

    @MainActor @Test func evidenceSurvivesConfirmationReloadAndEditedPayment() throws {
        let card = Card(name: "Fixture", currencyCode: "USD", tint: .violet, lastFour: "1234", openingBalance: 100_000)
        let date = Date.now
        let store = MoneyStore(snapshot: MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id))
        let captured = try #require(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab *1234 Ref: ABC123456"))
        #expect(store.catchPayment(amount: captured.amount, merchant: "Coffee Lab", source: .bankAlert,
            cardLastFour: "1234", at: date, bankAlertEvidence: captured.evidence))
        let item = try #require(store.checkItems.first)
        #expect(store.confirm(item))
        #expect(store.checkItems.isEmpty)
        let payment = try #require(store.payments.first)
        #expect(payment.bankAlertEvidence == captured.evidence)
        #expect(payment.statementProvenance == nil)
        var edited = payment
        edited.note = "Edited"
        edited.bankAlertEvidence = nil
        #expect(store.save(edited))
        #expect(store.payments.first?.bankAlertEvidence == captured.evidence)
        let data = try JSONEncoder().encode(store.snapshot)
        let restored = MoneyStore(snapshot: try JSONDecoder().decode(MoneySnapshot.self, from: data))
        #expect(restored.payments.first?.bankAlertEvidence == captured.evidence)
        #expect(restored.catchPayment(amount: captured.amount, merchant: "Different merchant", source: .bankAlert,
            cardLastFour: "1234", at: date.addingTimeInterval(172_800), bankAlertEvidence: captured.evidence))
        #expect(restored.checkItems.first?.isMaybeDuplicate == true)
        #expect(restored.payments.count == 1)
        #expect(restored.balance(of: card).minorUnits == 98_750)
    }

    @MainActor @Test func mismatchedCardSuffixRequiresReviewEvenWithOneMatchingCurrency() throws {
        let card = Card(name: "Fixture", currencyCode: "USD", tint: .violet, lastFour: "1234", openingBalance: 100_000)
        let date = Date.now
        let store = MoneyStore(snapshot: MoneySnapshot(cards: [card], payments: [], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [], defaultCardID: card.id))
        let captured = try #require(BankAlertParser.parse("Payment USD 12.50 at Coffee Lab *4321"))
        #expect(store.catchPayment(amount: captured.amount, merchant: "Coffee Lab", source: .bankAlert,
            cardLastFour: captured.cardLastFour, at: date, bankAlertEvidence: captured.evidence))
        let item = try #require(store.checkItems.first)
        #expect(item.needsCardSelection == true)
        #expect(!store.confirm(item))
        #expect(store.payments.isEmpty)
        #expect(store.balance(of: card).minorUnits == 100_000)
    }

    @MainActor @Test func legacySnapshotWithoutEvidenceRemainsReadable() throws {
        let card = Card(name: "Fixture", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let date = Date.now
        let item = CheckItem(amount: Money(minorUnits: 500, currencyCode: "USD"), merchant: "Fixture",
            source: .bankAlert, suggestedCategory: .other, suggestedCardID: card.id, date: date)
        let snapshot = MoneySnapshot(version: 16, cards: [card], payments: [item.asPayment], bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "USD"), start: date, end: date.addingTimeInterval(86_400)),
            checkItems: [item], defaultCardID: card.id)
        let old = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(MoneySnapshot.currentVersion >= 17)
        #expect(old.checkItems.first?.bankAlertEvidence == nil)
        #expect(old.payments.first?.bankAlertEvidence == nil)
    }
}


extension BankAlertParserTests {
    @Test func ambiguousDollarSymbolsRequireExplicitContext() {
        #expect(BankAlertParser.parse("Purchase $12.50") == nil)
        #expect(BankAlertParser.parse("Purchase $12.50", dollarCurrencyCode: "USD")?.amount == Money(minorUnits: 1250, currencyCode: "USD"))
        #expect(BankAlertParser.parse("Purchase $12.50", dollarCurrencyCode: "CAD")?.amount == Money(minorUnits: 1250, currencyCode: "CAD"))
        #expect(BankAlertParser.parse("Purchase $12.50", dollarCurrencyCode: "UNKNOWN") == nil)
        #expect(BankAlertParser.parse("Purchase CA$12.50", dollarCurrencyCode: "USD")?.amount == Money(minorUnits: 1250, currencyCode: "CAD"))
        #expect(BankAlertParser.parse("Purchase CAD $12.50")?.amount == Money(minorUnits: 1250, currencyCode: "CAD"))
        #expect(BankAlertParser.parse("Purchase AU$12.50")?.amount == Money(minorUnits: 1250, currencyCode: "AUD"))
        #expect(BankAlertParser.parse("Purchase HK$12.50")?.amount == Money(minorUnits: 1250, currencyCode: "HKD"))
        #expect(BankAlertParser.parse("Purchase $12.50 and $25.00", dollarCurrencyCode: "USD") == nil)
        #expect(BankAlertParser.parse("Purchase USD 12.50", dollarCurrencyCode: "CAD")?.amount == Money(minorUnits: 1250, currencyCode: "USD"))
    }
}


extension BankAlertParserTests {
    @Test func internationalCompletedPaymentPhrasesAndExplicitCurrencies() {
        for (message, units, code) in [
            ("Paiement effectué EUR 12,50", 1250, "EUR"),
            ("Kartenzahlung erfolgt EUR 12,50", 1250, "EUR"),
            ("Compra realizada MXN 12.50", 1250, "MXN"),
            ("Pagamento realizado BRL 12.50", 1250, "BRL"),
            ("Płatność kartą PLN 12,50", 1250, "PLN"),
            ("支付成功: 12.50 CNY", 1250, "CNY"),
            ("Payment ₹125.50", 12550, "INR"),
            ("Payment ₩1500", 1500, "KRW")
        ] {
            #expect(BankAlertParser.parse(message)?.amount == Money(minorUnits: units, currencyCode: code))
        }
        for message in ["Paiement effectué EUR 12.50 remboursé", "Kartenzahlung erfolgt EUR 12.50 storniert",
                        "Compra realizada MXN 12.50 pendiente", "支付成功: 12.50 CNY 退款", "支付成功: ¥12.50"] {
            #expect(BankAlertParser.parse(message) == nil)
        }
    }
}


extension BankAlertParserTests {
    @MainActor @Test func reviewedCaptureLinkPreservesLedgerAndRejectsStaleDraft() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let card = Card(name: "Fixture", currencyCode: "GBP", tint: .violet, openingBalance: 10_000)
        let amount = Money(minorUnits: 450, currencyCode: "GBP")
        let payment = Payment(amount: amount, category: .eatingOut, cardID: card.id, note: "Cafe", date: date)
        let plan = SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "GBP"), start: date, end: date.addingTimeInterval(86_400))
        let evidence = BankAlertEvidence(parserRevision: 3, referenceDigest: String(repeating: "a", count: 64))
        let item = CheckItem(amount: amount, merchant: "Cafe", source: .bankAlert, suggestedCategory: .eatingOut,
            suggestedCardID: card.id, date: date, bankAlertEvidence: evidence)
        let seed = MoneySnapshot(cards: [card], payments: [payment], bills: [], plan: plan, checkItems: [item])
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar)
        #expect(store.recordedCaptureCandidates(item) == [payment])
        #expect(!store.resolveRecordedCapture(item, matching: payment, generation: UUID()))
        #expect(store.resolveRecordedCapture(item, matching: payment, generation: store.ledgerGeneration))
        #expect(store.checkItems.isEmpty)
        #expect(store.payments.count == 1)
        #expect(store.payments.first?.bankAlertEvidence == evidence)
        #expect(store.balance(of: card).minorUnits == 9_550)
        #expect(!store.save(item.asPayment))
        #expect(!store.resolveRecordedCapture(item, matching: payment, generation: store.ledgerGeneration))
        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(store.snapshot))
        #expect(decoded.deletedPaymentIDs.contains(item.id))
        let failing = MoneyStore(snapshot: seed, now: date, calendar: calendar,
            writer: SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) }))
        #expect(!failing.resolveRecordedCapture(item, matching: payment, generation: failing.ledgerGeneration))
        #expect(failing.payments == [payment])
        #expect(failing.checkItems == [item])
        #expect(failing.deletedPaymentIDs.isEmpty)
    }
}


extension BankAlertParserTests {
    @MainActor @Test func bulkReviewRechecksNewLedgerMatchesAndDoesNotDiscardCaptures() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let card = Card(name: "Fixture", currencyCode: "GBP", tint: .violet, openingBalance: 10_000)
        let amount = Money(minorUnits: 450, currencyCode: "GBP")
        let captured = CheckItem(amount: amount, merchant: "Cafe", source: .applePay,
            suggestedCategory: .eatingOut, suggestedCardID: card.id, date: date)
        let unrelated = CheckItem(amount: Money(minorUnits: 900, currencyCode: "GBP"), merchant: "Other",
            source: .applePay, suggestedCategory: .other, suggestedCardID: card.id, date: date)
        let plan = SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "GBP"),
            start: date, end: date.addingTimeInterval(86_400))
        let seed = MoneySnapshot(cards: [card], payments: [], bills: [], plan: plan, checkItems: [captured, unrelated])
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar)
        #expect(store.bulkConfirmableCheckItems.count == 2)
        let saved = Payment(amount: amount, category: .eatingOut, cardID: card.id, note: "Imported cafe", date: date)
        #expect(store.save(saved))
        #expect(store.bulkConfirmableCheckItems == [unrelated])
        let outcome = store.confirmAll()
        #expect(outcome.updated == 1)
        #expect(store.checkItems == [captured])
        #expect(store.payments.count == 2)
        #expect(store.recordedCaptureCandidates(captured).contains { $0.id == saved.id })
        var stale = captured
        stale.merchant = "Old value"
        #expect(!store.confirm(stale))
        #expect(store.confirm(captured))
        #expect(store.payments.count == 3)
    }
}


extension BankAlertParserTests {
    @MainActor @Test func rejectedCaptureCannotBeReplayedAndFailedWritePreservesIt() throws {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let card = Card(name: "Fixture", currencyCode: "GBP", tint: .violet, openingBalance: 10_000)
        let item = CheckItem(amount: Money(minorUnits: 450, currencyCode: "GBP"),
            merchant: "Cafe", source: .applePay, suggestedCategory: .eatingOut,
            suggestedCardID: card.id, date: date)
        let plan = SpendingPlan(limit: Money(minorUnits: 10_000, currencyCode: "GBP"),
            start: date, end: date.addingTimeInterval(86_400))
        let seed = MoneySnapshot(cards: [card], payments: [], bills: [], plan: plan, checkItems: [item])
        let store = MoneyStore(snapshot: seed, now: date, calendar: calendar)
        var stale = item
        stale.merchant = "Stale"
        #expect(!store.reject(stale))
        #expect(store.reject(item))
        #expect(store.checkItems.isEmpty)
        #expect(store.deletedPaymentIDs == [item.id])
        #expect(!store.save(item.asPayment))
        #expect(store.payments.isEmpty)
        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(store.snapshot))
        let reopened = MoneyStore(snapshot: decoded, now: date, calendar: calendar)
        #expect(!reopened.save(item.asPayment))
        #expect(reopened.balance(of: card).minorUnits == 10_000)
        let failing = MoneyStore(snapshot: seed, now: date, calendar: calendar,
            writer: SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) }))
        #expect(!failing.reject(item))
        #expect(failing.checkItems == [item])
        #expect(failing.deletedPaymentIDs.isEmpty)
        let confirmed = MoneyStore(snapshot: MoneySnapshot(cards: [card], payments: [item.asPayment],
            bills: [], plan: plan, checkItems: [item]), now: date, calendar: calendar)
        #expect(confirmed.resolveIfSaved(item))
        #expect(confirmed.checkItems.isEmpty)
        #expect(confirmed.deletedPaymentIDs.isEmpty)
        #expect(confirmed.payments.map(\.id) == [item.id])
    }
}


extension BankAlertParserTests {
    @Test func additionalRegionalCompletionPhrasesAndNumerals() {
        // Synthetic examples: no bank-specific compatibility claim.
        for (message, units, code) in [
            ("Kart ödemesi tamamlandı TRY 125,50", 12550, "TRY"),
            ("Thanh toán thẻ thành công 150,000 ₫", 150000, "VND"),
            ("Pembayaran kartu berhasil IDR 125000", 12500000, "IDR"),
            ("Kaartbetaling voltooid EUR 12,50", 1250, "EUR"),
            ("Kortbetalning genomförd SEK 125,50", 12550, "SEK"),
            ("تم الخصم بنجاح AED ١٬٢٥٠٫٥٠", 125050, "AED"),
            ("Payment SAR ۱۲٫۵۰", 1250, "SAR"),
            ("Payment USD １２.５０", 1250, "USD"),
            ("Payment ฿125.50", 12550, "THB"),
            ("Payment ₱125.50", 12550, "PHP"),
            ("Payment ₦125.50", 12550, "NGN"),
            ("Payment 125.50 ₴", 12550, "UAH"),
            ("Payment ₪125.50", 12550, "ILS"),
            ("Payment ₾125.50", 12550, "GEL"),
            ("Payment ₡125.50", 12550, "CRC")
        ] {
            #expect(BankAlertParser.parse(message)?.amount == Money(minorUnits: units, currencyCode: code))
        }
        for message in [
            "Kart ödemesi tamamlandı TRY 125,50 iade",
            "Thanh toán thẻ thành công 150,000 ₫ hoàn tiền",
            "Pembayaran kartu berhasil IDR 125000 tertunda",
            "Kaartbetaling voltooid EUR 12,50 geannuleerd",
            "تم الخصم بنجاح AED ١٢٫٥٠ استرداد",
            "Payment USD 12.50 and ১২৩",
            "Payment AED ١٢٫٥٠ and ٥",
            "Payment AED -١٢٫٥٠",
            "Payment AED ١٢٫٥٠ and AED ٢٥٫٠٠",
            "تم الخصم بنجاح ١٢٫٥٠",
            "Payment ¥12.50"
        ] {
            #expect(BankAlertParser.parse(message) == nil)
        }
    }
}
