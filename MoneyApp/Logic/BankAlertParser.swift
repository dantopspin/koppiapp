import Foundation
import CryptoKit

/// Deliberately conservative real-bank SMS parser.
/// - Supports qualified dollar symbols, explicitly configured bare dollars, £, €,
///   ₸, ₽, тг/тенге, руб, and 3-letter ISO currency codes.
/// - Supports decimal separators (., ,), thousands separators (space, NBSP, narrow NBSP, comma, apostrophe),
///   masked card numbers, and explicitly labeled trailing balance/reference clauses.
/// - Rejects signed amounts, future obligations, promotional, pending, declined, refunded,
///   negated, OTP, incoming, balance-only, and ambiguous multi-amount messages.
/// - Never persists raw message text.
enum BankAlertParser {
    struct Capture: Equatable, Sendable {
        let amount: Money
        var merchant: String? = nil
        var cardLastFour: String? = nil
        var evidence = BankAlertEvidence(parserRevision: 4, referenceDigest: nil)
    }

    private static let currencyTokens: [String: String] = [
        "us$": "USD",
        "ca$": "CAD",
        "au$": "AUD",
        "nz$": "NZD",
        "hk$": "HKD",
        "sg$": "SGD",
        "nt$": "TWD",
        "mx$": "MXN",
        "r$": "BRL",
        "£": "GBP",
        "€": "EUR",
        "₸": "KZT",
        "₽": "RUB",
        "₹": "INR",
        "₩": "KRW",
        "₺": "TRY",
        "฿": "THB",
        "₫": "VND",
        "₱": "PHP",
        "₦": "NGN",
        "₴": "UAH",
        "₪": "ILS",
        "₾": "GEL",
        "₡": "CRC",
        "zł": "PLN",
        "元": "CNY",
        "円": "JPY",
        "тг": "KZT",
        "тенге": "KZT",
        "руб": "RUB",
    ]

    /// The optional currency is explicitly supplied by the user's automation,
    /// not inferred from locale, card defaults, or the app's plan currency.
    static func parse(_ input: String, dollarCurrencyCode: String? = nil) -> Capture? {
        guard input.utf8.count <= 4096 else { return nil }
        // Normalize Unicode composition and non-breaking / narrow spaces to regular spaces.
        let text = normalizeDecimalDigits(input.precomposedStringWithCanonicalMapping)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{2009}", with: " ")
        let lower = text.lowercased()

        // Hard exclusions: OTP, declines, refunds, incoming, pending, promos, future obligations.
        let excluded = #"(?iu)\b(otp|verification|code|password|pin|declined|failed|rejected|cancelled|canceled|refund|refunded|reversal|reversed|received|credited|deposit|salary|pending|hold|pre-auth|authorization|blocked|promo|promotion|offer|discount|cashback|bonus|win|due|tomorrow|upcoming|scheduled|autopay|reminder|код|пароль|отказ|отклон\w*|отмен\w*|возврат\w*|поступлен\w*|зачислен\w*|пополнен\w*|в обработке|холд|акция|скидка|кэшбэк|бонус|завтра|предстоит|запланирован\w*|автоплат\w*|напоминан\w*|қайтар\w*|қабылданба\w*|құпиясөз|растау|түсім|күтуде|жеңілдік|ертең|жоспарлан\w*|алдағы)\b"#
        let futureObligation = #"(?iu)(will\s+be\s+(?:charged|debited|paid)|next\s+payment|к\s+оплате|будет\s+списан\w*|төлеу\s+керек)"#
        let negated = #"(?iu)\b(not\s+(?:paid|charged|debited|completed)|was\s+not|didn't|did\s+not|не\s+(?:оплачено|списано|прошла|прошел)|төленбеді)\b"#
        let outgoing = #"(?iu)\b(purchase|payment|paid|debited|spent|charged|оплата|покупка|списание|списано|төлем|сатып\s+алу|төленді|есептен\s+шығарылды)\b"#

        let internationalExcluded = #"(?iu)\b(?:refusé\w*|annulé\w*|remboursement|remboursé\w*|en attente|échoué\w*|à venir|nicht|abgelehnt\w*|storniert\w*|erstattung|ausstehend\w*|vorgemerkt\w*|gutschrift|fehlgeschlagen|rechazad\w*|cancelad\w*|reembolso|pendiente\w*|fallid\w*|recibid\w*|no autorizado|no realizado|rifiutat\w*|annullat\w*|rimborso|in attesa|non riuscit\w*|odrzucon\w*|anulowan\w*|zwrot|oczekując\w*|nieudana|recusad\w*|estorno|pendente\w*|recebid\w*)\b|失败|未支付|未付款|待支付|待付款|退款|撤销|取消|到账|收入|验证码|返现|优惠|余额|未扣款|预授权|处理中|入账|充值|返金|取消し|未確定|認証コード|残高|失敗|未払い"#
        let internationalOutgoing = #"(?iu)\b(?:paiement effectué|achat effectué|kartenzahlung erfolgt|zahlung ausgeführt|compra realizada|pago realizado|pagamento effettuato|acquisto effettuato|płatność kartą|pagamento realizado)\b|消费成功|支付成功|付款成功|扣款成功|カード決済完了|お支払い完了"#
        // Additional completed card-payment phrases. Unknown direction, balances,
        // refunds and future obligations remain rejected.
        let regionalOutgoing = #"(?iu)\b(?:kart ödemesi tamamlandı|kartlı ödeme gerçekleşti|thanh toán thẻ thành công|giao dịch thẻ thành công|pembayaran kartu berhasil|transaksi debit berhasil|kaartbetaling voltooid|kortbetalning genomförd)\b|تم الخصم بنجاح|تم الدفع بالبطاقة بنجاح"#
        let regionalExcluded = #"(?iu)\b(?:başarısız|reddedildi|iptal|iade|beklemede|değil|bakiye|gelecek|thất bại|bị từ chối|hoàn tiền|đang chờ|đã hủy|số dư|chưa|sắp|gagal|ditolak|dibatalkan|pengembalian|tertunda|saldo|diterima|masuk|akan|geweigerd|mislukt|geannuleerd|terugbetaling|in behandeling|niet|misslyckad|nekad|återbetalning|väntande|inte)\b|مرفوض|فشل|معلق|معلّق|قيد الانتظار|إلغاء|استرداد|إيداع|رصيد|رمز التحقق|لم يتم|سيتم|استلام|واردة"#
        guard lower.range(of: regionalExcluded, options: .regularExpression) == nil,
              lower.range(of: internationalExcluded, options: .regularExpression) == nil,
              lower.range(of: excluded, options: .regularExpression) == nil,
              lower.range(of: futureObligation, options: .regularExpression) == nil,
              lower.range(of: negated, options: .regularExpression) == nil,
              (lower.range(of: outgoing, options: .regularExpression) != nil ||
               lower.range(of: internationalOutgoing, options: .regularExpression) != nil ||
               lower.range(of: regionalOutgoing, options: .regularExpression) != nil) else { return nil }

        var working = text

        // 1. Strip explicitly labeled trailing balance clauses (e.g. "Balance: $500.00", "Доступно: 120 000 ₸",
        //    "Остаток: 45 000 ₽", "Қалдық: 50 000 ₸") ONLY when separated by newline, comma, semicolon, or colon-labeled
        //    so account balances are never confused with payment amounts.
        let labeledBalancePattern = #"(?iu)(?:(?:^|[\n,;.|])[ \t]*(?:avail(?:able)?\.?\s+bal(?:ance)?|bal(?:ance)?|остаток|баланс|доступно|қалдық)[ \t]*:?[ \t]*(?:[A-Z]{3}|[$£€₸₽])?[ \t]*[0-9]+(?:[ ,'.][0-9]+)*(?:[ \t]*(?:[A-Z]{3}|[$£€₸₽]|тг\.?|тенге|руб\.?))?(?=$|[\n,;|]|\.[ \t]))"#
        if let balRegex = try? NSRegularExpression(pattern: labeledBalancePattern) {
            working = balRegex.stringByReplacingMatches(in: working, range: NSRange(working.startIndex..., in: working), withTemplate: " ")
        }
        // If an unlabeled/inline "balance"/"остаток"/"қалдық" keyword still remains, fail closed.
        let leftoverBalance = #"(?iu)\b(balance|available|limit|остаток|баланс|доступно|қалдық)\b"#
        guard working.lowercased().range(of: leftoverBalance, options: .regularExpression) == nil else { return nil }

        // 2. Retain a reference hint only when explicitly labeled. The message
        // does not establish the sender or account namespace; never mint a
        // StatementIdentity, or suppress a payment solely on this digest.
        var referenceDigest: String?
        let refPattern = #"(?iu)\b(ref(?:erence)?|txn[ \t]+id|auth[ \t]+id|rrn)[ \t]*[:#][ \t]*([A-Z0-9\-]{4,24})(?![A-Z0-9\-])"#
        if let refRegex = try? NSRegularExpression(pattern: refPattern) {
            let references = refRegex.matches(in: working, range: NSRange(working.startIndex..., in: working))
            guard references.count <= 1 else { return nil }
            if let reference = references.first,
               let labelRange = Range(reference.range(at: 1), in: working),
               let valueRange = Range(reference.range(at: 2), in: working),
               let fullRange = Range(reference.range, in: working) {
                let raw = String(working[valueRange])
                guard raw.utf8.contains(where: { (48...57).contains($0) }) else { return nil }
                let label = working[labelRange].lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let namespace = label == "reference" ? "ref" : label
                let bytes = Data(("koppi-alert-reference-v1:" + namespace + ":" + raw).utf8)
                referenceDigest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                working.replaceSubrange(fullRange, with: " ")
            }
        }

        // 3. Extract optional masked card last-4 (*1234, ••1234, XXXX1234, ending in 1234, карта *1234).
        var cardLastFour: String?
        let cardPattern = #"(?iu)(?:(?:\*{1,4}|•{1,4}|x{4})[ \t]*([0-9]{4})\b|\b(?:ending\s+(?:in\s+)?|карта\s+(?:\*{1,4}|•{1,4}))([0-9]{4})\b)"#
        if let cardRegex = try? NSRegularExpression(pattern: cardPattern) {
            let cardMatches = cardRegex.matches(in: working, range: NSRange(working.startIndex..., in: working))
            if cardMatches.count > 1 { return nil } // Multiple cards mentioned -> ambiguous
            if let match = cardMatches.first, let fullRange = Range(match.range, in: working) {
                if let r1 = Range(match.range(at: 1), in: working) {
                    cardLastFour = String(working[r1])
                } else if let r2 = Range(match.range(at: 2), in: working) {
                    cardLastFour = String(working[r2])
                }
                working.replaceSubrange(fullRange, with: " ")
            }
        }

        // 4. Strip standard dates and times so timestamps don't trigger extra-digit rejection.
        let dateTimePatterns = [
            #"\b[0-9]{4}-[0-9]{2}-[0-9]{2}\b"#,
            #"\b[0-9]{1,2}[./][0-9]{1,2}[./][0-9]{2,4}\b"#,
            #"\b[0-2]?[0-9]:[0-5][0-9](?::[0-5][0-9])?\b"#,
        ]
        for dtPattern in dateTimePatterns {
            if let regex = try? NSRegularExpression(pattern: dtPattern) {
                working = regex.stringByReplacingMatches(in: working, range: NSRange(working.startIndex..., in: working), withTemplate: " ")
            }
        }

        // 5. Match a single explicit currency + amount token.
        // Supports grouped thousands (1 250, 1,250.50, 1'250.50, 1.250,50) and decimal fractions,
        // while rejecting leading/trailing signs (+, -, −) adjacent to the amount or currency.
        let numCore = #"[0-9]{1,3}(?:[ ,'\.][0-9]{3})*(?:[.,][0-9]+)?|[0-9]+(?:[.,][0-9]+)?"#
        let dollarToken = #"(?:[A-Z]{3}[ \t]*\$|(?:US|CA|AU|NZ|HK|SG|NT|MX|R)\$|\$)"#
        let curBefore = "(" + dollarToken + #"|[A-Z]{3}|[£€₸₽₹₩₺฿₫₱₦₴₪₾₡])"#
        let curAfter = "(" + dollarToken + #"|[A-Z]{3}|[£€₸₽₹₩₺฿₫₱₦₴₪₾₡]|zł|元|円|тг\.?|тенге|руб\.?)"#
        let amountPattern = #"(?i)(?<![\p{L}\p{N}.,+\-−])(?:"# + curBefore + #"[ \t]*("# + numCore + #")|("# + numCore + #")[ \t]*"# + curAfter + #")(?![\p{L}\p{N}.,+\-−])"#

        guard let regex = try? NSRegularExpression(pattern: amountPattern) else { return nil }
        let matches = regex.matches(in: working, range: NSRange(working.startIndex..., in: working))
        guard matches.count == 1, let match = matches.first else { return nil }

        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: working) else { return nil }
            return String(working[range])
        }

        guard let rawCurrency = group(1) ?? group(4),
              let rawNumber = group(2) ?? group(3) else { return nil }

        let normalizedCurKey = rawCurrency.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let code: String
        if rawCurrency == "$" {
            guard let explicit = dollarCurrencyCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  Locale.commonISOCurrencyCodes.contains(explicit) else { return nil }
            code = explicit
        } else if let mapped = currencyTokens[normalizedCurKey] {
            code = mapped
        } else if rawCurrency.hasSuffix("$") {
            let explicit = String(rawCurrency.dropLast()).trimmingCharacters(in: .whitespaces)
            guard explicit == explicit.uppercased(), Locale.commonISOCurrencyCodes.contains(explicit) else { return nil }
            code = explicit
        } else {
            // Require uppercase 3-letter ISO code for non-symbol tokens so random words never match.
            guard rawCurrency == rawCurrency.uppercased(), rawCurrency.count == 3,
                  Locale.commonISOCurrencyCodes.contains(rawCurrency) else { return nil }
            code = rawCurrency
        }

        guard Locale.commonISOCurrencyCodes.contains(code),
              let decimal = parseLocalizedAmount(rawNumber, currencyCode: code),
              let money = Money.checked(major: decimal, currencyCode: code),
              money.minorUnits > 0 else { return nil }

        // 6. Fail closed if any unexpected digits remain (e.g., second amount, unmasked card/account digits, OTP).
        guard let fullRange = Range(match.range, in: working) else { return nil }
        var remainder = working
        remainder.replaceSubrange(fullRange, with: " ")
        guard remainder.range(of: #"\p{N}"#, options: .regularExpression) == nil else { return nil }

        let merchant = extractMerchant(from: remainder)
        return Capture(amount: money, merchant: merchant, cardLastFour: cardLastFour,
                       evidence: BankAlertEvidence(parserRevision: 4, referenceDigest: referenceDigest))
    }

    /// Normalize only established decimal numeral forms; unknown numbers
    /// remain rejected rather than silently discarded.
    private static func normalizeDecimalDigits(_ input: String) -> String {
        var result = input
        for alphabet in ["٠١٢٣٤٥٦٧٨٩", "۰۱۲۳۴۵۶۷۸۹", "０１２３４５６７８９"] {
            for (digit, character) in alphabet.enumerated() {
                result = result.replacingOccurrences(of: String(character), with: String(digit))
            }
        }
        return result.replacingOccurrences(of: "٫", with: ".")
            .replacingOccurrences(of: "٬", with: ",")
    }

    /// Parses grouped and decimal amounts unambiguously:
    /// - "1 250,50" -> 1250.50
    /// - "1,250.50" -> 1250.50
    /// - "1.250,50" -> 1250.50
    /// - "1,000" -> 1000 (thousands separator when 3 digits follow and fractionDigits == 2)
    /// - Rejects invalid 3-digit decimals like "12.345" when currency has 2 fraction digits!
    private static func parseLocalizedAmount(_ raw: String, currencyCode: String) -> Decimal? {
        let fractionDigits = CurrencyInfo.fractionDigits(for: currencyCode)
        let dots = raw.filter { $0 == "." }.count
        let commas = raw.filter { $0 == "," }.count
        var decimalSeparator: Character?
        if dots > 0 && commas > 0 {
            guard let dot = raw.lastIndex(of: "."), let comma = raw.lastIndex(of: ",") else { return nil }
            decimalSeparator = dot > comma ? "." : ","
        } else if dots == 1 {
            decimalSeparator = "."
        } else if commas == 1 {
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let couldBeGrouping = (1...3).contains(parts[0].count) &&
                parts[0].utf8.allSatisfy { (48...57).contains($0) } && parts[1].count == 3
            // In a three-decimal currency, "1,234" could be 1.234 or
            // 1,234 major units. No silent factor-of-1000 guess.
            if couldBeGrouping {
                guard fractionDigits < 3 else { return nil }
            } else {
                decimalSeparator = ","
            }
        }
        var whole = raw
        var fraction: String?
        if let separator = decimalSeparator {
            let parts = raw.split(separator: separator, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty, parts[1].count <= fractionDigits,
                  parts[1].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            whole = String(parts[0])
            fraction = String(parts[1])
        }
        // Accept exactly one consistent grouping separator and groups of
        // three ASCII digits. Do not turn malformed "1,2,345.67" into money.
        let separators = Set(whole.filter { !$0.isASCII || !$0.isNumber })
        guard separators.count <= 1 else { return nil }
        if let separator = separators.first {
            guard [" ", "'", ",", "."].contains(separator) else { return nil }
            let groups = whole.split(separator: separator, omittingEmptySubsequences: false)
            guard let first = groups.first, (1...3).contains(first.count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }),
                  groups.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            whole = groups.joined()
        } else {
            guard !whole.isEmpty, whole.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        }
        let normalized = fraction.map { whole + "." + $0 } ?? whole
        return Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func extractMerchant(from remainder: String) -> String? {
        let pattern = #"(?iu)(?:\b(?:at|to|merchant:?|в)\s+)([\p{L}][\p{L}\s&'.\-]{1,40})"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: remainder, range: NSRange(remainder.startIndex..., in: remainder)),
              let range = Range(match.range(at: 1), in: remainder) else { return nil }
        let cleaned = remainder[range]
            .components(separatedBy: .newlines).first?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)) ?? ""
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(TextLimit.name))
    }
}
