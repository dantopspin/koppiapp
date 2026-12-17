import Foundation
import Testing
@testable import MoneyApp

struct AmountInputTests {
    private func typed(_ keys: [AmountInput.Key], digits: Int = 2) -> AmountInput {
        var input = AmountInput(fractionDigits: digits)
        for key in keys { input.press(key) }
        return input
    }

    @Test func wholeNumber() {
        #expect(typed([.digit(1), .digit(2)]).minorUnits == 1_200)
    }

    @Test func decimals() {
        #expect(typed([.digit(4), .decimal, .digit(5)]).minorUnits == 450)
        #expect(typed([.digit(4), .decimal, .digit(5), .digit(0)]).minorUnits == 450)
    }

    @Test func refusesThirdDecimal() {
        var input = typed([.digit(1), .decimal, .digit(9), .digit(9)])
        let accepted = input.press(.digit(9))
        #expect(!accepted)
        #expect(input.minorUnits == 199)
    }

    @Test func decimalFirstBecomesZeroPoint() {
        #expect(typed([.decimal, .digit(5)]).text == "0.5")
    }

    @Test func leadingZeroIsReplaced() {
        #expect(typed([.digit(0), .digit(7)]).text == "7")
    }

    @Test func deleteRemovesLastCharacter() {
        #expect(typed([.digit(1), .digit(2), .delete]).minorUnits == 100)
    }

    @Test func noDecimalForYen() {
        var input = AmountInput(fractionDigits: 0)
        let accepted = input.press(.decimal)
        #expect(!accepted)
        input.press(.digit(5))
        #expect(input.minorUnits == 5)
    }

    @Test func capsWholeDigits() {
        var input = AmountInput(fractionDigits: 2)
        for _ in 0..<AmountInput.maxWholeDigits { input.press(.digit(9)) }
        let accepted = input.press(.digit(9))
        #expect(!accepted)
    }

    @Test func calculatorOperandUsesLocaleWithoutChangingArithmetic() {
        var input = typed([.digit(1), .operation(.add), .digit(4), .decimal, .digit(5), .digit(0)])
        #expect(input.text == "4.50")
        #expect(input.localizedOperand(locale: Locale(identifier: "en_US")) == "4.50")
        #expect(input.localizedOperand(locale: Locale(identifier: "ru_RU")) == "4,50")
        #expect(input.localizedOperand(locale: Locale(identifier: "kk_KZ")) == "4,50")
        let arabic = Locale(identifier: "ar_EG")
        let localized = input.localizedOperand(locale: arabic)
        #expect(localized.contains(arabic.decimalSeparator ?? "."))
        #expect(localized.compactMap(\.wholeNumberValue) == [4, 5, 0])
        #expect(input.minorUnits == 550)
        let deletedFirst = input.press(.delete)
        let deletedSecond = input.press(.delete)
        #expect(deletedFirst)
        #expect(deletedSecond)
        #expect(input.localizedOperand(locale: Locale(identifier: "de_DE")) == "4,")
        #expect(input.minorUnits == 500)
    }

    @Test func commasAppearKeyByKey() {
        let en = Locale(identifier: "en_US")
        func type(_ keys: String) -> String {
            keys.reduce("") { shown, key in
                LiveAmountFormat.regrouped(shown + String(key), previous: shown, locale: en, fractionDigits: 2)
            }
        }
        #expect(type("9999") == "9,999")
        #expect(type("1234567.5") == "1,234,567.5")
        #expect(type("12.345") == "12.34")
        #expect(LiveAmountFormat.regrouped("9,99", previous: "9,999", locale: en, fractionDigits: 2) == "999")
    }

    @MainActor @Test func groupingAndTypedPrecisionArePresentationOnly() {
        let en = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        let ru = Locale(identifier: "ru_RU")
        let raw = "1234567.50"
        #expect(LiveAmountFormat.display(raw, locale: en) == "1,234,567.50")
        #expect(LiveAmountFormat.display(raw, locale: de) == "1.234.567,50")
        let russian = LiveAmountFormat.display(raw, locale: ru)
        #expect(LiveAmountFormat.canonical(russian, locale: ru, fractionDigits: 2) == raw)
        #expect(LiveAmountFormat.canonical("1,234.50", locale: en, fractionDigits: 2) == "1234.50")
        #expect(LiveAmountFormat.display("1234.", locale: en) == "1,234.")
        #expect(LiveAmountFormat.canonical("-1,234.50", locale: en, fractionDigits: 2, allowsNegative: true) == "-1234.50")
        #expect(LiveAmountFormat.canonical("1.234", locale: en, fractionDigits: 2) == nil)
        #expect(LiveAmountFormat.canonical("1.0", locale: en, fractionDigits: 0) == nil)
        #expect(LiveAmountFormat.canonical("1234.", locale: en, fractionDigits: 2) == "1234.")
        #expect(LiveAmountFormat.decimal("1234.") == Decimal(1234))
        #expect(LiveAmountFormat.canonical("-", locale: en, fractionDigits: 2, allowsNegative: true) == "-")
        let formatted = "12,345.60"
        let caret = LiveAmountFormat.caret(in: formatted, meaningfulCount: 3, locale: en)
        #expect(String(formatted[..<caret]) == "12,3")
        #expect(LiveAmountFormat.exactValue("1234.567", currencyCode: "KWD") == Decimal(string: "1234.567"))
        #expect(LiveAmountFormat.exactValue("99999999999999999999999", currencyCode: "USD") == nil)
        let input = AmountInput(fractionDigits: 2, text: raw)
        #expect(input.localizedOperand(locale: en) == "1,234,567.50")
        #expect(input.minorUnits == 123456750)
        #expect(AmountDisplay.resultText(AmountInput(fractionDigits: 2, text: "1234"), currencyCode: "USD", locale: en) == "$1,234.00")
    }

    @Test func alternateSeparatorsCannotMultiplyMoney() {
        let en = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE")
        #expect(LiveAmountFormat.canonical("12,50", locale: en, fractionDigits: 2) == "12.50")
        #expect(LiveAmountFormat.canonical("12.50", locale: de, fractionDigits: 2) == "12.50")
        #expect(LiveAmountFormat.canonical("1,234", locale: en, fractionDigits: 2) == "1234")
        #expect(LiveAmountFormat.canonical("1,2,34", locale: en, fractionDigits: 2) == nil)
        #expect(LiveAmountFormat.canonical("12,50", locale: en, fractionDigits: 0) == nil)
        #expect(LiveAmountFormat.editingCanonical("12,", previous: "12", locale: en, fractionDigits: 2) == "12.")
        #expect(LiveAmountFormat.editingCanonical("1,2345", previous: "1,234", locale: en, fractionDigits: 2) == "12345")
        #expect(LiveAmountFormat.editingCanonical("1,24", previous: "1,234", locale: en, fractionDigits: 2) == "124")
        #expect(LiveAmountFormat.editingCanonical("1.234,5", previous: "1.234,", locale: de, fractionDigits: 2) == "1234.5")
        #expect(LiveAmountFormat.editingCanonical("12,50", previous: "", locale: en, fractionDigits: 2) == "12.50")
    }

    @Test func calculationIssuesAreSpecificAndClearWhenCorrected() {
        var input = typed([.digit(8), .operation(.divide)])
        #expect(input.expressionIssue == .missingOperand)
        #expect(!input.canCommit)
        let pressedZero = input.press(.digit(0))
        #expect(pressedZero)
        #expect(input.expressionIssue == .divisionByZero)
        #expect(!input.canCommit)
        let pressedTwo = input.press(.digit(2))
        #expect(pressedTwo)
        #expect(input.expressionIssue == nil)
        #expect(input.canCommit)
        #expect(input.minorUnits == 400)
        let pressedEquals = input.press(.equals)
        #expect(pressedEquals)
        #expect(input.expressionIssue == nil)
    }

    @Test func roundTripsFromMoney() {
        let input = AmountInput(money: Money(minorUnits: 1_250, currencyCode: "GBP"))
        #expect(input.text == "12.5")
        #expect(input.minorUnits == 1_250)
    }
}
