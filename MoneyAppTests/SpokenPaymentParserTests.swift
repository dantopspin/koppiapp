import Foundation
import Testing
@testable import MoneyApp

struct SpokenPaymentParserTests {
    @Test("Reviewed capture understands the three physical-device transcripts")
    func naturalCapture() throws {
        for text in ["Coffee five, taxi 10, Netflix 10", "Coffee 5 taxi 10 Netflix 10",
                     "Coffee five taxi ten Netflix ten", "Coffee five taxi ten Netflix ten."] {
            let items = try #require(SpokenPaymentParser.reviewCapture(text, fractionDigits: 2, language: "en"))
            #expect(items.map(\.minorUnits) == [500, 1_000, 1_000])
            #expect(items.map(\.note) == ["Coffee", "Taxi", "Netflix"])
        }
        let recognized = try #require(SpokenPaymentParser.reviewCapture("Launch nine taxi 12 Netflix 11", fractionDigits: 2, language: "en"))
        #expect(recognized.map(\.minorUnits) == [900, 1_200, 1_100])
        // Speech recognition may mishear the name; parsing must not invent Lunch.
        #expect(recognized.first?.note == "Launch")
    }

    @Test("Word amounts retain exact currency precision and supported cardinal grammar")
    func naturalWordAmounts() throws {
        for (text, language, expected) in [
            ("coffee twenty-five taxi one hundred and five", "en", [2_500, 10_500]),
            ("rent two thousand three hundred", "en", [230_000]),
            ("coffee five point zero five", "en", [505]),
            ("кофе пять такси двадцать один", "ru", [500, 2_100]),
            ("аренда две тысячи пятьсот", "ru", [250_000]),
            ("кофе бес такси жиырма бір", "kk", [500, 2_100]),
            ("такси екі мың бес жүз", "kk", [250_000]),
            ("такси он бір", "kk", [1_100])
        ] {
            let items = try #require(SpokenPaymentParser.reviewCapture(text, fractionDigits: 2, language: language))
            #expect(items.map(\.minorUnits) == expected)
        }
        #expect(SpokenPaymentParser.reviewCapture("coffee five point five", fractionDigits: 0, language: "en") == nil)
        #expect(SpokenPaymentParser.reviewCapture("coffee five point five", fractionDigits: 3, language: "en")?.first?.minorUnits == 5_500)
        let recurring = try #require(SpokenPaymentParser.reviewCapture("Netflix eleven every two weeks", fractionDigits: 2, language: "en"))
        #expect(recurring.first?.minorUnits == 1_100)
        #expect(recurring.first?.repeats == .everyTwoWeeks)
    }

    @Test("Natural capture fails closed on malformed, negative and ambiguous batches")
    func naturalCaptureRejects() {
        for text in ["coffee five taxi 0", "coffee five taxi -10", "coffee minus five",
                     "coffee five taxi 9223372036854775807", "coffee five ten", "coffee 5 hundred",
                     "coffee five point twenty", "coffee 5taxi 10", "coffee 5 taxi 10 rent",
                     "coffee 5 Netflix 11 every month", "coffee five and one", "five guys 10",
                     "coffee 5.50.75 taxi 10", "coffee five million", "coffee five taxi .5"] {
            #expect(SpokenPaymentParser.reviewCapture(text, fractionDigits: 2, language: "en") == nil, "\(text)")
        }
        #expect(SpokenPaymentParser.review("coffee five taxi 10 Netflix 10", fractionDigits: 2) == nil)
    }

    @Test("Ambiguous boundaries cannot fabricate payments in English, Russian or Kazakh")
    func adversarialCaptureBoundaries() {
        let fixtures: [(String, [String])] = [
            ("en", [
                "coffee five or ten", "coffee 5 or 10", "coffee 5 to 10",
                "coffee 5 times 2", "coffee 5 comma 50", "coffee 5 dot 50",
                "coffee 5, or 10", "coffee 5 or", "coffee 5 taxi or bus 10",
                "coffee 5, or taxi 10", "coffee about 5", "coffee 5 approximately 10",
                "coffee between 5 and taxi 10", "coffee 5 quid taxi 10",
                "coffee 5 bucks taxi 10", "coffee 5 USD taxi 10",
                "coffee 5 taxi десять", "coffee пять taxi 10",
                "coffee 5 taxi 10 every 4 weeks", "coffee 5; or taxi 10"
            ]),
            ("ru", [
                "кофе пять или десять", "кофе 5 или 10", "кофе 5 до 10",
                "кофе 5 запятая 50", "кофе 5 умножить на 2",
                "кофе 5, или 10", "кофе 5 или", "кофе 5 такси или автобус 10",
                "кофе примерно 5", "кофе 5 около 10", "кофе 5 рублей такси 10",
                "кофе 5 долларов такси 10", "кофе 5 такси ten",
                "кофе five такси 10", "кофе 5; или такси 10", "кофе 5 такси он"
            ]),
            ("kk", [
                "кофе бес немесе он", "кофе 5 немесе 10", "кофе 5 әлде 10",
                "кофе 5 10 дейін", "кофе 5 дейін 10", "кофе 5 есе 2",
                "кофе 5 үтір 50", "кофе 5, немесе 10", "кофе 5 немесе",
                "кофе 5 такси немесе автобус 10", "кофе шамамен 5",
                "кофе 5 теңге такси 10", "кофе 5 тиын такси 10",
                "кофе 5 такси ten", "кофе five такси 10", "кофе 5; немесе такси 10",
                "кофе теріс 5", "кофе 5 жарым"
            ])
        ]
        for (language, texts) in fixtures {
            for text in texts {
                #expect(SpokenPaymentParser.reviewCapture(text, fractionDigits: 2, language: language) == nil,
                        "\(language): \(text)")
            }
        }
    }

    @Test("Clear descriptions, decimals and explicit separators remain usable")
    func hardenedCapturePositiveControls() throws {
        let fixtures: [(String, String, [String], [Int])] = [
            ("en", "Coffee five taxi ten Netflix eleven", ["Coffee", "Taxi", "Netflix"], [500, 1000, 1100]),
            ("en", "coffee 5 taxi to airport 10", ["Coffee", "Taxi to airport"], [500, 1000]),
            ("en", "Times Square 20", ["Times square"], [2000]),
            ("en", "taxi 10 to airport", ["Taxi to airport"], [1000]),
            ("en", "coffee 5, 10 taxi", ["Coffee", "Taxi"], [500, 1000]),
            ("en", "coffee 5.05 and taxi 10", ["Coffee", "Taxi"], [505, 1000]),
            ("en", "coffee 5 dollars, taxi 10 dollars", ["Coffee", "Taxi"], [500, 1000]),
            ("ru", "кофе пять такси двадцать один", ["Кофе", "Такси"], [500, 2100]),
            ("ru", "кофе 5 такси до аэропорта 10", ["Кофе", "Такси до аэропорта"], [500, 1000]),
            ("ru", "кофе 2,5 и такси 10", ["Кофе", "Такси"], [250, 1000]),
            ("kk", "кофе бес такси жиырма бір", ["Кофе", "Такси"], [500, 2100]),
            ("kk", "кофе 5 әуежайға такси 10", ["Кофе", "Әуежайға такси"], [500, 1000]),
            ("kk", "кофе 2,5 және такси 10", ["Кофе", "Такси"], [250, 1000])
        ]
        for (language, text, notes, amounts) in fixtures {
            let items = try #require(SpokenPaymentParser.reviewCapture(text, fractionDigits: 2, language: language), "\(text)")
            #expect(items.count == notes.count)
            #expect(items.map(\.note) == notes)
            #expect(items.map(\.minorUnits) == amounts)
        }
        let recurring = try #require(SpokenPaymentParser.reviewCapture("Netflix eleven every two weeks", fractionDigits: 2, language: "en"))
        #expect(recurring.count == 1)
        #expect(recurring.first?.repeats == .everyTwoWeeks)
    }

    @Test("First-run voice report saves two distinct amounts, including decimal comma")
    func firstRunMultiPaymentReview() throws {
        for phrase in ["coffee 2.5 and Netflix 11", "coffee 2,5, Netflix 11", "кофе 2,5 и Netflix 11", "кофе 2,5 және Netflix 11"] {
            let items = try #require(SpokenPaymentParser.review(phrase, fractionDigits: 2))
            #expect(items.map(\.minorUnits) == [250, 1100])
            #expect(items.count == 2)
            #expect(items.last?.note == "Netflix")
        }
    }

    @MainActor
    @Test("Reviewed voice batch writes two separate ledger payments")
    func firstRunVoiceLedger() throws {
        let store = MoneyStore.sample()
        let card = try #require(store.activeCards.first(where: { $0.currencyCode == "GBP" }))
        let items = try #require(SpokenPaymentParser.review("coffee 2.5 and Netflix 11", fractionDigits: 2))
        let before = store.payments.count
        #expect(store.saveSpoken(items, cardID: card.id, persistImmediately: false))
        let added = Array(store.payments.dropFirst(before))
        #expect(added.count == 2)
        #expect(added.map(\.note) == ["Coffee", "Netflix"])
        #expect(added.map(\.amount.minorUnits) == [250, 1100])
        #expect(Set(added.map(\.id)).count == 2)
    }

    @MainActor
    @Test("Direct Siri logging rejects a partially understood batch")
    func siriVoiceBatchIsAllOrNothing() throws {
        let store = MoneyStore.sample()
        let card = try #require(store.defaultCard)
        let valid = LogPaymentIntent.parse("coffee 5 and taxi 11", in: store)
        let digits = CurrencyInfo.fractionDigits(for: card.currencyCode)
        let expected = try #require(SpokenPaymentParser.review("coffee 5 and taxi 11", fractionDigits: digits))
        #expect(valid.map(\.minorUnits) == expected.map(\.minorUnits))
        #expect(valid.count == 2)
        for phrase in ["coffee 5 and Netflix eleven", "coffee 5 Netflix 11", "coffee 5 and taxi -11"] {
            #expect(LogPaymentIntent.parse(phrase, in: store).isEmpty)
        }
    }

    @Test("Currency reinterpretation preserves retained rows and edits")
    func reviewedCurrencySwitch() throws {
        var items = try #require(SpokenPaymentParser.review("coffee 5 and taxi 8 and Netflix 11 every month", fractionDigits: 2))
        items.remove(at: 1)
        items[0].category = .other
        let samePrecision = try #require(SpokenPayment.reinterpreting(items, from: 2, to: 2))
        #expect(samePrecision == items)

        let yen = try #require(SpokenPayment.reinterpreting(items, from: 2, to: 0))
        #expect(yen.map(\.minorUnits) == [5, 11])
        #expect(yen.map(\.id) == items.map(\.id))
        #expect(yen.map(\.category) == items.map(\.category))
        #expect(yen.map(\.repeats) == items.map(\.repeats))
        #expect(yen.map(\.note) == ["Coffee", "Netflix"])

        let dinar = try #require(SpokenPayment.reinterpreting(yen, from: 0, to: 3))
        #expect(dinar.map(\.minorUnits) == [5000, 11000])
        #expect(SpokenPayment.reinterpreting(dinar, from: 3, to: 2) == items)
    }

    @Test("Currency reinterpretation rejects rounding, overflow and invalid precision")
    func reviewedCurrencyInexact() throws {
        let items = try #require(SpokenPaymentParser.review("coffee 2.50 and taxi 10", fractionDigits: 2))
        #expect(SpokenPayment.reinterpreting(items, from: 2, to: 0) == nil)
        #expect(items.map(\.minorUnits) == [250, 1000])
        #expect(SpokenPayment.reinterpreting(items, from: -1, to: 2) == nil)
        #expect(SpokenPayment.reinterpreting(items, from: 2, to: 10) == nil)
        var oversized = items
        oversized[1].minorUnits = Int.max
        #expect(SpokenPayment.reinterpreting(oversized, from: 2, to: 3) == nil)
        oversized[1].minorUnits = 0
        #expect(SpokenPayment.reinterpreting(oversized, from: 2, to: 2) == nil)
    }

    @Test("Review refuses unseparated, missing, negative and overflowing amounts")
    func ambiguousVoiceReview() {
        for phrase in ["coffee 2.5 Netflix 11", "coffee 2.5 and Netflix eleven",
                       "coffee -2.5", "coffee 2.5 and Netflix 9223372036854775807",
                       "coffee .5", "coffee 2.5 and Netflix 0", "coffee 2.50.75",
                       "Netflix 11x", "Netflix x11"] {
            #expect(SpokenPaymentParser.review(phrase, fractionDigits: 2) == nil)
        }
        for phrase in ["Netflix 11 every 2 weeks", "every 2 weeks Netflix 11", "every 2 weeks Netflix 2"] {
            let recurring = SpokenPaymentParser.review(phrase, fractionDigits: 2)
            #expect(recurring?.first?.minorUnits == (phrase.hasSuffix("Netflix 2") ? 200 : 1100))
            #expect(recurring?.first?.repeats == .everyTwoWeeks)
        }
        #expect(SpokenPaymentParser.review("coffee 2.5", fractionDigits: 0) == nil)
        #expect(SpokenPaymentParser.review("coffee 2.00", fractionDigits: 0)?.first?.minorUnits == 2)
        #expect(SpokenPaymentParser.review("coffee 2.125", fractionDigits: 3)?.first?.minorUnits == 2125)
    }

    @Test("Review requires an unambiguous thousands separator and preserves three-decimal money")
    func reviewGrouping() {
        for text in ["coffee 2.125", "coffee 2,125", "rent 10,500", "rent 1000 500"] {
            #expect(SpokenPaymentParser.review(text, fractionDigits: 2) == nil)
        }
        #expect(SpokenPaymentParser.review("rent 10 500", fractionDigits: 2)?.first?.minorUnits == 1_050_000)
        #expect(SpokenPaymentParser.review("кофе 4\u{202F}500 теңге", fractionDigits: 2)?.first?.minorUnits == 450_000)
        #expect(SpokenPaymentParser.review("coffee 2.125", fractionDigits: 3)?.first?.minorUnits == 2125)
        #expect(SpokenPaymentParser.parse("Rent 10,500", fractionDigits: 2).first?.minorUnits == 1_050_000)
    }

    @Test("Kazakh conjunction and salary with narrow nonbreaking thousands separator")
    func kazakhAmounts() {
        let items = SpokenPaymentParser.parse("кофе 4\u{202F}500 теңге және жалақы 12000", fractionDigits: 2)
        #expect(items.map(\.minorUnits) == [450_000, 1_200_000])
        #expect(items.map(\.kind) == [.moneyOut, .moneyIn])
    }

    @Test("The examples under the mic are understood in every language", arguments: ["en", "ru", "kk"])
    func shownExamples(language: String) throws {
        let locale = Locale(identifier: language)
        func items(_ example: String.LocalizationValue) -> [SpokenPayment] {
            SpokenPaymentParser.parse(AppLanguage.localized(LocalizedStringResource(example), locale: locale), fractionDigits: 2)
        }
        #expect(items("Coffee 5").map(\.category) == [.eatingOut])
        #expect(items("Salary 2000").map(\.kind) == [.moneyIn])
        let netflix = try #require(items("Netflix 11 every month").first)
        #expect(netflix.note == "Netflix")
        #expect(netflix.repeats == .monthly)
        #expect(items("Lunch 9, taxi 12 and parking 3").count == 3)
    }

    @Test("Three payments in one sentence, one repeating")
    func threeAtOnce() {
        let items = SpokenPaymentParser.parse("Coffee 4.50, taxi 12 and Netflix 10.99 every month", fractionDigits: 2)
        #expect(items.map(\.note) == ["Coffee", "Taxi", "Netflix"])
        #expect(items.map(\.minorUnits) == [450, 1_200, 1_099])
        #expect(items.map(\.category) == [.eatingOut, .transport, .fun])
        #expect(items[2].repeats == .monthly)
        #expect(items.allSatisfy { $0.kind == .moneyOut })
    }

    @Test("Salary is money in")
    func income() {
        let items = SpokenPaymentParser.parse("Salary 2000", fractionDigits: 2)
        #expect(items.count == 1)
        #expect(items[0].kind == .moneyIn)
        #expect(items[0].minorUnits == 200_000)
        #expect(items[0].category == .income)
    }

    @Test("Currency symbols and filler words are dropped from the note")
    func filler() {
        let items = SpokenPaymentParser.parse("I spent £9.80 on lunch; parking 3", fractionDigits: 2)
        #expect(items.map(\.note) == ["Lunch", "Parking"])
        #expect(items.map(\.minorUnits) == [980, 300])
    }

    @Test("Decimal comma and thousands groups")
    func separators() {
        #expect(SpokenPaymentParser.parse("Kofe 4,50", fractionDigits: 2).first?.minorUnits == 450)
        #expect(SpokenPaymentParser.parse("Rent 10,500", fractionDigits: 2).first?.minorUnits == 1_050_000)
        #expect(SpokenPaymentParser.parse("Rent 1 200", fractionDigits: 2).first?.minorUnits == 120_000)
    }

    @Test("Chunks without a number are ignored")
    func noNumber() {
        #expect(SpokenPaymentParser.parse("um, coffee 3, thanks", fractionDigits: 2).count == 1)
        #expect(SpokenPaymentParser.parse("hello there", fractionDigits: 2).isEmpty)
    }

    @Test("Oversized spoken amounts do not crash")
    func rejectsOverflow() {
        #expect(SpokenPaymentParser.parse("Rent 9223372036854775807", fractionDigits: 2).isEmpty)
        #expect(SpokenPaymentParser.parse("Rent 9223372036854775807,999", fractionDigits: 2).isEmpty)
        #expect(SpokenPaymentParser.parse("Coffee 4", fractionDigits: -1).isEmpty)
    }

    @Test("Yen has no decimals")
    func yen() {
        #expect(SpokenPaymentParser.parse("Ramen 1200", fractionDigits: 0).first?.minorUnits == 1_200)
    }
    @Test(arguments: ["зарплата", "аванс", "доход", "перевели", "получил"])
    func russianIncome(keyword: String) throws {
        let item = try #require(SpokenPaymentParser.parse("\(keyword) 300000", fractionDigits: 2).first)
        #expect(item.kind == .moneyIn)
        #expect(item.category == .income)
        #expect(item.minorUnits == 30_000_000)
    }

    @Test(arguments: ["продукты", "еда", "такси", "транспорт", "кафе", "аренда", "коммуналка", "связь", "здоровье", "подписки"])
    func russianCategories(keyword: String) throws {
        let expected: [String: SpendCategory] = ["продукты": .groceries, "еда": .groceries, "такси": .transport, "транспорт": .transport, "кафе": .eatingOut, "аренда": .bills, "коммуналка": .bills, "связь": .bills, "здоровье": .health, "подписки": .bills]
        let category = try #require(expected[keyword])
        let item = try #require(SpokenPaymentParser.parse("\(keyword) 1200", fractionDigits: 2).first)
        #expect(item.kind == .moneyOut)
        #expect(item.category == category)
    }

    @Test func russianRepeats() {
        let items = SpokenPaymentParser.parse("аренда 100000 каждый месяц; связь 3000 ежемесячно; такси 1200 каждую неделю", fractionDigits: 2)
        #expect(items.map(\.repeats) == [.monthly, .monthly, .weekly])
        #expect(items.map(\.note) == ["Аренда", "Связь", "Такси"])
    }
}
