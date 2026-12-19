import Foundation

/// Turns "Coffee 4.50, taxi 12 and Netflix 10.99 every month" into three payments.
///
/// Rules, in order:
/// 1. Split into chunks on ", " ";" " and " " then " and sentence ends.
///    "4,50" (no space) stays a decimal comma.
/// 2. Each chunk needs a number; chunks without one are dropped.
/// 3. Income words (salary, got paid, refund…) make it money in.
/// 4. "every week/month/year", "weekly", "monthly"… make it repeat.
/// 5. What's left, minus filler words, is the note; keywords pick "what for".
enum SpokenPaymentParser {
    static func parse(_ sentence: String, fractionDigits: Int) -> [SpokenPayment] {
        chunks(of: sentence).compactMap { parseChunk($0, fractionDigits: fractionDigits) }
    }

    /// Review must not silently discard a second amount or an invalid numbered
    /// chunk. Keep the permissive parser for its existing non-review callers.
    static func review(_ sentence: String, fractionDigits: Int) -> [SpokenPayment]? {
        guard (0...9).contains(fractionDigits) else { return nil }
        let numberPattern = #/(\d+(?:\s\d{3})*)(?:[.,](\d{1,3}))?/#
        // A leading minus must not be trimmed by the permissive splitter.
        guard !sentence.contains(#/[-−]\s*[$€£₸₽¥]?\s*\d/#),
              !sentence.contains(#/(?:^|[^\d])[.,]\d/#) else { return nil }
        var result: [SpokenPayment] = []
        for chunk in chunks(of: sentence, trimmingPunctuation: false) {
            var amountText = chunk.lowercased()
            for phrase in removablePhrases where phrase.contains(where: \.isNumber) {
                amountText = amountText.replacing(phrase, with: " ")
            }
            let numbers = amountText.matches(of: numberPattern)
            // Require a single explicit amount per phrase. Refuse nonzero
            // fractional digits the account cannot represent instead of truncating.
            guard numbers.count == 1, let number = numbers.first else { return nil }
            // A glued letter is not a recognized currency unit. Ask for a
            // space rather than silently absorbing a typo into the note.
            if number.range.upperBound < amountText.endIndex,
               amountText[number.range.upperBound].isLetter { return nil }
            if number.range.lowerBound > amountText.startIndex,
               amountText[amountText.index(before: number.range.lowerBound)].isLetter { return nil }
            // Grouped whole amounts require a 1–3 digit first group.
            let groups = number.output.1.split(whereSeparator: \.isWhitespace)
            if groups.count > 1, groups[0].count > 3 { return nil }
            if let fraction = number.output.2 {
                // With a non-three-decimal currency, a three-digit suffix
                // can mean a decimal typo OR a thousands separator.
                // In review, require an explicit space-separated whole amount.
                guard fraction.count != 3 || fractionDigits == 3 else { return nil }
                guard fraction.dropFirst(fractionDigits).allSatisfy({ $0 == "0" }) else { return nil }
            }
            // Strip numeric recurrence phrases before parsing the price; this
            // also supports "every 2 weeks Netflix 11" without treating 2 as
            // the transaction amount. Recover recurrence from the original.
            guard var item = parseChunk(amountText, fractionDigits: fractionDigits) else { return nil }
            let lower = chunk.lowercased()
            item.repeats = repeatRules.first(where: { rule in rule.words.contains(where: { lower.contains($0) }) })?.repeats
            result.append(item)
        }
        return result
    }

    // MARK: Splitting

    static func chunks(of sentence: String, trimmingPunctuation: Bool = true) -> [String] {
        let separators = #/,\s+|;|\s+and\s+|\s+then\s+|\s+plus\s+|\s+и\s+|\s+потом\s+|\s+және\s+|\.\s+|\n/#.ignoresCase()
        return sentence
            .split(separator: separators)
            .map { $0.trimmingCharacters(in: trimmingPunctuation ? .whitespacesAndNewlines.union(.punctuationCharacters) : .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: One chunk

    static func parseChunk(_ chunk: String, fractionDigits: Int) -> SpokenPayment? {
        guard (0...9).contains(fractionDigits) else { return nil }
        let numberPattern = #/(\d+(?:\s\d{3})*)(?:([.,])(\d{1,3}))?/#
        guard let match = chunk.firstMatch(of: numberPattern) else { return nil }

        let wholeDigits = match.output.1.filter(\.isNumber)
        guard var whole = Int(wholeDigits) else { return nil }
        let separator = match.output.2.map(String.init)
        var fraction = match.output.3.map(String.init) ?? ""
        // Only a single comma with 1–3 non-zero-leading digits before it and 3 digits after
        // is treated as thousands grouping (e.g. "10,500"); "1,500" in 3-decimal currencies
        // is rejected as ambiguous, and a single dot ("0.500", "12.345") is always decimal.
        if separator == ",", fraction.count == 3,
           (1...3).contains(wholeDigits.count), !wholeDigits.hasPrefix("0") {
            if fractionDigits == 3 { return nil }
            guard let thousands = Int(fraction) else { return nil }
            let (scaled, overflow) = whole.multipliedReportingOverflow(by: 1_000)
            guard !overflow else { return nil }
            let (combined, additionOverflow) = scaled.addingReportingOverflow(thousands)
            guard !additionOverflow else { return nil }
            whole = combined
            fraction = ""
        }
        guard fraction.dropFirst(fractionDigits).allSatisfy({ $0 == "0" }) else { return nil }
        fraction = String(fraction.prefix(fractionDigits))
        while fraction.count < fractionDigits { fraction += "0" }
        var scale = 1
        for _ in 0..<fractionDigits { scale *= 10 }
        let (scaled, overflow) = whole.multipliedReportingOverflow(by: scale)
        guard !overflow, let fractionValue = Int(fraction.isEmpty ? "0" : fraction) else { return nil }
        let (minor, additionOverflow) = scaled.addingReportingOverflow(fractionValue)
        guard !additionOverflow, minor > 0 else { return nil }

        var rest = chunk
        rest.removeSubrange(match.range)
        let lower = rest.lowercased()

        let kind: Payment.Kind = incomeWords.contains(where: { lower.contains($0) }) ? .moneyIn : .moneyOut
        let repeats = repeatRules.first(where: { rule in rule.words.contains(where: { lower.contains($0) }) })?.repeats

        var note = lower
        for phrase in removablePhrases {
            note = note.replacing(phrase, with: " ")
        }
        note = note
            .split(separator: " ")
            .filter { !fillerWords.contains($0.lowercased()) && !currencySymbols.contains(String($0)) }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
        note = note.prefix(1).uppercased() + note.dropFirst()

        let category = kind == .moneyIn ? SpendCategory.income : guessCategory(for: note.lowercased())
        return SpokenPayment(note: note, minorUnits: minor, kind: kind, category: category, repeats: repeats)
    }

    static func guessCategory(for note: String) -> SpendCategory {
        for (category, words) in categoryWords where words.contains(where: { note.contains($0) }) {
            return category
        }
        return .other
    }

    // MARK: Word lists (English first; add more languages alongside)

    private static let incomeWords = ["salary", "got paid", "paid me", "income", "refund", "wages", "bonus", "earned", "received", "pay day", "payday", "зарплат", "аванс", "доход", "перевели", "получил", "жалақы", "табыс", "алдым"]

    private static let repeatRules: [(words: [String], repeats: Bill.Repeat)] = [
        (["every two weeks", "every 2 weeks", "fortnightly", "biweekly"], .everyTwoWeeks),
        (["every week", "weekly", "a week", "каждую неделю", "еженедельно", "апта сайын"], .weekly),
        (["every three months", "every 3 months", "quarterly"], .everyThreeMonths),
        (["every month", "monthly", "a month", "per month", "каждый месяц", "ежемесячно", "ай сайын"], .monthly),
        (["every year", "yearly", "a year", "annually", "per year"], .yearly),
    ]

    /// Phrases removed from the note before filler words.
    private static let removablePhrases: [String] = [
        "every two weeks", "every 2 weeks", "every three months", "every 3 months",
        "every week", "every month", "every year", "per month", "per year", "a month", "a year", "a week",
        "got paid", "paid me", "pay day", "каждую неделю", "еженедельно", "каждый месяц", "ежемесячно",
        "апта сайын", "ай сайын",
    ]

    private static let fillerWords: Set<String> = [
        "for", "on", "at", "the", "a", "an", "i", "spent", "paid", "pay", "bought", "was", "is", "it", "my",
        "pounds", "pound", "quid", "dollars", "dollar", "bucks", "euros", "euro", "pence", "cents", "p",
        "weekly", "monthly", "yearly", "annually", "quarterly", "fortnightly", "biweekly", "today", "yesterday", "тенге", "рублей", "рубля", "рубль", "на", "за", "сегодня", "вчера", "потратил", "купил", "теңге", "бүгін", "кеше", "жұмсадым",
    ]

    private static let currencySymbols: Set<String> = ["£", "$", "€", "₸", "₽", "₹", "¥"]

    private static let categoryWords: [(SpendCategory, [String])] = [
        (.eatingOut, ["coffee", "lunch", "dinner", "breakfast", "cafe", "café", "restaurant", "pizza", "burger", "takeaway", "drinks", "beer", "pub", "starbucks", "pret", "mcdonald", "кафе", "ресторан", "кофе"]),
        (.groceries, ["grocer", "food shop", "supermarket", "tesco", "sainsbury", "aldi", "lidl", "asda", "waitrose", "market", "milk", "bread", "продукт", "еда", "еду", "супермаркет"]),
        (.transport, ["taxi", "uber", "bolt", "bus", "train", "tube", "metro", "petrol", "fuel", "parking", "ticket", "flight", "такси", "транспорт", "метро", "автобус"]),
        (.bills, ["rent", "phone", "electric", "energy", "gas bill", "water", "internet", "wifi", "insurance", "council", "аренд", "коммунал", "связь", "связи", "подписк"]),
        (.fun, ["netflix", "spotify", "cinema", "movie", "game", "concert", "youtube", "disney", "apple music", "gym"]),
        (.health, ["pharmacy", "doctor", "dentist", "medicine", "vitamins", "здоров", "аптек", "лекарств"]),
        (.shopping, ["clothes", "shoes", "amazon", "book", "gift", "zara", "h&m"]),
        (.home, ["ikea", "furniture", "cleaning", "repair"]),
    ]
}


// MARK: - Reviewed capture (never used for unattended Siri writes)

extension SpokenPaymentParser {
    /// A bounded, deterministic grammar for the interactive review. Recognize
    /// number words in the selected voice language and unpunctuated label/amount
    /// pairs. Every candidate still passes the original exact-amount validator.
    /// The user must see and confirm the resulting rows before any write.
    static func reviewCapture(_ sentence: String, fractionDigits: Int, language: String?) -> [SpokenPayment]? {
        guard (0...9).contains(fractionDigits), sentence.count <= 2_048,
              let normalized = normalizeCaptureNumbers(sentence, language: language) else { return nil }
        var result: [SpokenPayment] = []
        for chunk in chunks(of: normalized, trimmingPunctuation: false) {
            guard captureBoundariesAreClear(chunk, language: language) else { return nil }
            if let explicit = review(chunk, fractionDigits: fractionDigits), explicit.count == 1 {
                result += explicit
            } else if let inferred = reviewUnpunctuated(chunk, fractionDigits: fractionDigits) {
                result += inferred
            } else {
                return nil
            }
        }
        // A stray number is not a second payment with an invented description.
        guard result.count <= 1 || result.allSatisfy({ !$0.note.isEmpty }) else { return nil }
        return result
    }

    // Amount operators and uncertainty markers are not independent payment
    // labels. Match whole words, not substrings of merchant names.
    private static let captureAmbiguityWords: Set<String> = [
        "or", "either", "approximately", "approx", "roughly", "around",
        "maybe", "about", "between", "minus", "negative", "times", "multiplied",
        "divided", "comma", "point", "decimal", "dot", "percent", "instead",
        "not", "more", "less",
        "или", "либо", "примерно", "приблизительно", "около", "между",
        "минус", "плюс", "умножить", "умноженное", "разделить", "запятая",
        "точка", "целых", "процент", "процентов", "вместо", "не",
        "немесе", "әлде", "шамамен", "жуық", "мүмкін", "теріс",
        "арасында", "есе", "көбейту", "бөлу", "үтір", "нүкте",
        "пайыз", "орнына", "емес"
    ]

    private static let captureDisjunctionWords: Set<String> = [
        "or", "either", "или", "либо", "немесе", "әлде"
    ]

    // Prepositions inside a description ("taxi to airport") are fine.
    // At the edge of a numeric segment they can instead signal a range.
    private static let captureRangeEdges: Set<String> = [
        "to", "through", "until", "up", "down", "than", "by", "every",
        "до", "от", "свыше", "каждые", "каждый", "каждую", "раз",
        "дейін", "бастап", "астам", "сайын"
    ]

    private static let captureCurrencyWords: Set<String> = [
        "dollar", "dollars", "pound", "pounds", "euro", "euros",
        "cent", "cents", "pence", "penny", "pennies", "quid", "buck", "bucks",
        "usd", "gbp", "eur", "rub", "kzt", "jpy", "cny",
        "тенге", "теңге", "рублей", "рубля", "рубль", "рубли", "руб",
        "доллар", "доллара", "долларов", "евро", "копейка", "копейки",
        "копеек", "цент", "цента", "центов", "тиын"
    ]

    /// Validate both review paths so punctuation cannot turn an ambiguous
    /// fragment ("or 10") into a second valid payment.
    private static func captureBoundariesAreClear(_ chunk: String, language: String?) -> Bool {
        var text = chunk.lowercased()
        // Supported recurrence phrases have defined semantics. Exclude them
        // from this scan, but leave the original chunk intact for review.
        for rule in repeatRules {
            for phrase in rule.words {
                text = text.replacingOccurrences(of: phrase, with: " ")
            }
        }
        let numberPattern = #/(\d+(?:\s\d{3})*)(?:[.,](\d{1,3}))?/#
        let numbers = text.matches(of: numberPattern)
        guard !numbers.isEmpty else { return false }
        let otherNumberLexicons = ["en", "ru", "kk"]
            .filter { $0 != language }
            .compactMap { CaptureNumberWords.forLanguage($0) }
        let hasSupportedLanguage = CaptureNumberWords.forLanguage(language) != nil

        func clear(_ segment: Substring, followsAmount: Bool, precedesAmount: Bool) -> Bool {
            let words = segment.matches(of: #/\p{L}+/#).map { $0.output.lowercased() }
            guard let first = words.first, let last = words.last else { return true }
            // Alternative descriptions are ambiguous even with a merchant
            // on each side ("taxi or bus"). Other operators matter at the
            // amount boundary, not inside ordinary names ("Times Square").
            guard !words.contains(where: { captureDisjunctionWords.contains($0) }) else { return false }
            if precedesAmount && (captureRangeEdges.contains(last) || captureAmbiguityWords.contains(last)) {
                return false
            }
            if followsAmount && captureAmbiguityWords.contains(first) { return false }
            if followsAmount && (precedesAmount || words.count == 1) && captureRangeEdges.contains(first) {
                return false
            }
            // An amount in another supported language must not disappear
            // into a description. Permit Russian "он" as an initial subject,
            // not a trailing number word or an inferred payment boundary.
            return !hasSupportedLanguage || !words.enumerated().contains { entry in
                let (index, word) = entry
                let russianSubject = language == "ru" && word == "он" &&
                    index == 0 && words.count > 1 && !followsAmount
                return !russianSubject && otherNumberLexicons.contains { $0.contains(word) }
            }
        }

        var start = text.startIndex
        for (index, number) in numbers.enumerated() {
            guard clear(text[start..<number.range.lowerBound], followsAmount: index > 0, precedesAmount: true) else {
                return false
            }
            start = number.range.upperBound
        }
        return clear(text[start...], followsAmount: true, precedesAmount: false)
    }

    private static func reviewUnpunctuated(_ chunk: String, fractionDigits: Int) -> [SpokenPayment]? {
        let numberPattern = #/(\d+(?:\s\d{3})*)(?:[.,](\d{1,3}))?/#
        let lower = chunk.lowercased()
        // Recurrence ownership is ambiguous without a separator. Preserve the
        // strict explicit-phrase path for recurring payments and currency units.
        guard !repeatRules.contains(where: { rule in rule.words.contains(where: { lower.contains($0) }) }) else { return nil }
        let numbers = chunk.matches(of: numberPattern)
        guard numbers.count > 1, numbers.count <= 32 else { return nil }
        var start = chunk.startIndex
        var result: [SpokenPayment] = []
        for number in numbers {
            let prefix = chunk[start..<number.range.lowerBound]
            let label = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            guard prefix.last?.isWhitespace == true,
                  start == chunk.startIndex || prefix.first?.isWhitespace == true,
                  label.contains(where: \.isLetter),
                  label.allSatisfy({ $0.isLetter || $0.isWhitespace || "'’-".contains($0) }),
                  !label.matches(of: #/\p{L}+/#).contains(where: {
                      captureCurrencyWords.contains($0.output.lowercased())
                  }),
                  let item = review(String(chunk[start..<number.range.upperBound]), fractionDigits: fractionDigits),
                  item.count == 1, !item[0].note.isEmpty else { return nil }
            result.append(item[0])
            start = number.range.upperBound
        }
        // Allow one ordinary sentence terminator, but never discard trailing
        // merchant text, a sign, or a second decimal fragment.
        let trailing = chunk[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["", ".", "!", "?"].contains(trailing) else { return nil }
        return result
    }

    private static func normalizeCaptureNumbers(_ sentence: String, language: String?) -> String? {
        let words = sentence.matches(of: #/\p{L}+/#)
        let forbidden: Set<String> = [
            "minus", "negative", "million", "millions", "billion", "billions", "half", "halves",
            "минус", "миллион", "миллиона", "миллионов", "миллиард", "миллиарда", "миллиардов", "половина", "полтора",
            "миллионға", "миллиардқа", "жарты", "бүтін", "целых", "десятых", "сотых",
            "теріс", "жарым"
        ]
        guard !words.contains(where: { forbidden.contains($0.output.lowercased()) }) else { return nil }
        guard let lexicon = CaptureNumberWords.forLanguage(language) else { return sentence }
        var result = ""
        var cursor = sentence.startIndex
        var i = 0
        while i < words.count {
            let word = words[i]
            let first = word.output.lowercased()
            guard lexicon.contains(first) else { i += 1; continue }
            var group = [first]
            let lowerBound = word.range.lowerBound
            var upperBound = word.range.upperBound
            i += 1
            while i < words.count {
                let next = words[i]
                let gap = sentence[upperBound..<next.range.lowerBound]
                guard !gap.isEmpty, gap.allSatisfy({ $0.isWhitespace || $0 == "-" }) else { break }
                let token = next.output.lowercased()
                if lexicon.contains(token) {
                    group.append(token)
                    upperBound = next.range.upperBound
                    i += 1
                } else if token == "and", language == "en",
                          let last = group.last, lexicon.isScale(last), i + 1 < words.count {
                    // "One hundred and five" is a single number; "five and
                    // taxi ten" is two payments. Never eat a general conjunction.
                    let following = words[i + 1]
                    let afterAnd = sentence[next.range.upperBound..<following.range.lowerBound]
                    guard !afterAnd.isEmpty, afterAnd.allSatisfy(\.isWhitespace),
                          lexicon.contains(following.output.lowercased()) else { break }
                    upperBound = next.range.upperBound
                    i += 1
                } else {
                    break
                }
            }
            // Do not guess mixed digit/word expressions such as "5 hundred"
            // or "five 10", or absorb a number glued to a merchant.
            let before = sentence[..<lowerBound]
            let after = sentence[upperBound...]
            guard before.last?.isNumber != true, after.first?.isNumber != true,
                  before.trimmingCharacters(in: .whitespacesAndNewlines).last?.isNumber != true,
                  after.trimmingCharacters(in: .whitespacesAndNewlines).first?.isNumber != true,
                  let amount = lexicon.amount(group) else { return nil }
            result += sentence[cursor..<lowerBound]
            result += amount
            cursor = upperBound
        }
        result += sentence[cursor...]
        return result
    }
}

/// Only well-formed cardinal phrases (0...999,999 and explicit decimal
/// digits) are accepted. Unsupported expressions fail closed, never rounded.
private struct CaptureNumberWords {
    let values: [String: Int]
    let hundreds: Set<String>
    let thousands: Set<String>
    let decimal: Set<String>
    var combinesTen = false

    func contains(_ word: String) -> Bool {
        values[word] != nil || hundreds.contains(word) || thousands.contains(word) || decimal.contains(word)
    }

    func isScale(_ word: String) -> Bool { hundreds.contains(word) || thousands.contains(word) }

    func amount(_ tokens: [String]) -> String? {
        let markers = tokens.indices.filter { decimal.contains(tokens[$0]) }
        guard markers.count <= 1 else { return nil }
        if let marker = markers.first {
            guard let whole = integer(Array(tokens[..<marker])) else { return nil }
            let fractional = tokens[(marker + 1)...]
            guard (1...3).contains(fractional.count) else { return nil }
            let digits = fractional.compactMap { values[$0] }
            guard digits.count == fractional.count, digits.allSatisfy({ (0...9).contains($0) }) else { return nil }
            return String(whole) + "." + digits.map { String($0) }.joined()
        }
        return integer(tokens).map { String($0) }
    }

    private func integer(_ tokens: [String]) -> Int? {
        guard !tokens.isEmpty else { return nil }
        let scales = tokens.indices.filter { thousands.contains(tokens[$0]) }
        guard scales.count <= 1 else { return nil }
        guard let scale = scales.first else { return belowThousand(tokens) }
        let left = Array(tokens[..<scale])
        let right = Array(tokens[(scale + 1)...])
        guard let high = left.isEmpty ? 1 : belowThousand(left), high > 0,
              let low = right.isEmpty ? 0 : belowThousand(right), right.isEmpty || low > 0 else { return nil }
        return high * 1_000 + low
    }

    private func belowThousand(_ tokens: [String]) -> Int? {
        guard let first = tokens.first else { return nil }
        if hundreds.contains(first) {
            let rest = Array(tokens.dropFirst())
            guard let low = rest.isEmpty ? 0 : belowHundred(rest), rest.isEmpty || low > 0 else { return nil }
            return 100 + low
        }
        if tokens.count >= 2, hundreds.contains(tokens[1]) {
            guard let high = values[first], (1...9).contains(high) else { return nil }
            let rest = Array(tokens.dropFirst(2))
            guard let low = rest.isEmpty ? 0 : belowHundred(rest), rest.isEmpty || low > 0 else { return nil }
            return high * 100 + low
        }
        if let high = values[first], (100...900).contains(high), high % 100 == 0 {
            let rest = Array(tokens.dropFirst())
            guard let low = rest.isEmpty ? 0 : belowHundred(rest), rest.isEmpty || low > 0 else { return nil }
            return high + low
        }
        return belowHundred(tokens)
    }

    private func belowHundred(_ tokens: [String]) -> Int? {
        guard let first = tokens.first, let value = values[first], (0...99).contains(value) else { return nil }
        if tokens.count == 1 { return value }
        guard tokens.count == 2, value >= (combinesTen ? 10 : 20), value % 10 == 0,
              let unit = values[tokens[1]], (1...9).contains(unit) else { return nil }
        return value + unit
    }

    private static func dictionary(_ groups: [(Int, String)]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (value, words) in groups {
            for word in words.split(separator: " ") { result[String(word)] = value }
        }
        return result
    }

    static func forLanguage(_ language: String?) -> Self? {
        switch language {
        case "en": return english
        case "ru": return russian
        case "kk": return kazakh
        default: return nil
        }
    }

    private static let english = Self(values: dictionary([
        (0, "zero"), (1, "one"), (2, "two"), (3, "three"), (4, "four"), (5, "five"),
        (6, "six"), (7, "seven"), (8, "eight"), (9, "nine"), (10, "ten"), (11, "eleven"),
        (12, "twelve"), (13, "thirteen"), (14, "fourteen"), (15, "fifteen"), (16, "sixteen"),
        (17, "seventeen"), (18, "eighteen"), (19, "nineteen"), (20, "twenty"), (30, "thirty"),
        (40, "forty"), (50, "fifty"), (60, "sixty"), (70, "seventy"), (80, "eighty"), (90, "ninety")
    ]), hundreds: ["hundred"], thousands: ["thousand"], decimal: ["point"])

    private static let russian = Self(values: dictionary([
        (0, "ноль нуль"), (1, "один одна одно"), (2, "два две"), (3, "три"), (4, "четыре"),
        (5, "пять"), (6, "шесть"), (7, "семь"), (8, "восемь"), (9, "девять"), (10, "десять"),
        (11, "одиннадцать"), (12, "двенадцать"), (13, "тринадцать"), (14, "четырнадцать"),
        (15, "пятнадцать"), (16, "шестнадцать"), (17, "семнадцать"), (18, "восемнадцать"),
        (19, "девятнадцать"), (20, "двадцать"), (30, "тридцать"), (40, "сорок"), (50, "пятьдесят"),
        (60, "шестьдесят"), (70, "семьдесят"), (80, "восемьдесят"), (90, "девяносто"),
        (100, "сто"), (200, "двести"), (300, "триста"), (400, "четыреста"), (500, "пятьсот"),
        (600, "шестьсот"), (700, "семьсот"), (800, "восемьсот"), (900, "девятьсот")
    ]), hundreds: [], thousands: ["тысяча", "тысячи", "тысяч"], decimal: ["точка"])

    private static let kazakh = Self(values: dictionary([
        (0, "нөл"), (1, "бір"), (2, "екі"), (3, "үш"), (4, "төрт"), (5, "бес"),
        (6, "алты"), (7, "жеті"), (8, "сегіз"), (9, "тоғыз"), (10, "он"), (20, "жиырма"),
        (30, "отыз"), (40, "қырық"), (50, "елу"), (60, "алпыс"), (70, "жетпіс"),
        (80, "сексен"), (90, "тоқсан")
    ]), hundreds: ["жүз"], thousands: ["мың"], decimal: ["нүкте"], combinesTen: true)
}
