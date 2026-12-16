import Foundation

/// Compare scheduled renewal amounts with the most recent paid obligation in the
/// same explicitly linked subscription. Never infer identity from a merchant name
/// or compare different currencies or billing intervals.
enum SubscriptionPriceChange {
    struct Change: Equatable {
        let previous: Money
        let upcoming: Money
        func annualDifference(interval: Bill.Repeat) -> Money? {
            let multiplier = switch interval {
            case .weekly: 52
            case .everyTwoWeeks: 26
            case .monthly: 12
            case .everyThreeMonths: 4
            case .yearly: 1
            }
            let delta = upcoming.minorUnits.subtractingClamped(previous.minorUnits)
            let (total, overflow) = delta.multipliedReportingOverflow(by: multiplier)
            guard !overflow else { return nil }
            return Money(minorUnits: total, currencyCode: upcoming.currencyCode)
        }

        var increased: Bool { upcoming.minorUnits > previous.minorUnits }
    }

    static func changes(for active: [Bill], history: [Bill]) -> [UUID: Change] {
        let paid = Dictionary(grouping: history.filter {
            $0.isSubscription == true && $0.isPaid
        }, by: \.subscriptionIdentity)
        var result: [UUID: Change] = [:]
        for bill in active where bill.isSubscription == true && !bill.isPaid && bill.amount.minorUnits > 0 {
            guard let previous = paid[bill.subscriptionIdentity]?.filter({
                $0.dueDate < bill.dueDate
            }).max(by: {
                if $0.dueDate != $1.dueDate { return $0.dueDate < $1.dueDate }
                return $0.id.uuidString < $1.id.uuidString
            }),
            previous.amount.currencyCode == bill.amount.currencyCode,
            previous.repeats == bill.repeats,
            previous.amount.minorUnits > 0,
            previous.amount.minorUnits != bill.amount.minorUnits else { continue }
            result[bill.subscriptionIdentity] = Change(previous: previous.amount, upcoming: bill.amount)
        }
        return result
    }

    static func possibleDuplicates(_ active: [Bill]) -> Set<Bill.ID> {
        struct Key: Hashable {
            let name: String
            let amount: Money
            let interval: Bill.Repeat
        }
        let groups = Dictionary(grouping: active) {
            Key(name: MerchantRule.normalized($0.name), amount: $0.amount, interval: $0.repeats)
        }
        var ids = Set<Bill.ID>()
        for (key, group) in groups where !key.name.isEmpty && Set(group.map(\.subscriptionIdentity)).count > 1 {
            ids.formUnion(group.map(\.id))
        }
        return ids
    }
}


/// A subscription screenshot is a draft of a future obligation, not a receipt
/// or an existing payment. Only explicit renewal, cadence and currency facts
/// are eligible. The user supplies the name if no explicit service label exists.
struct SubscriptionScreenshotDraft: Equatable, Sendable {
    let name: String?
    let amount: Money
    let repeats: Bill.Repeat
    let dueDate: Date

    static func parse(lines: [String], today: Date, calendar: Calendar) -> Self? {
        guard lines.count <= 300 else { return nil }
        let cleaned = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // Cancellation, trials, expiration and promotional prices do not
        // establish the next charged amount or an active renewal.
        let blocked = #"(?i)\b(?:expires?|expired|cancelled|canceled|trial|free|introductory|discount|promotion|not renew|renewal off|cancel renewal)\b"#
        guard cleaned.allSatisfy({ $0.range(of: blocked, options: .regularExpression) == nil }) else { return nil }
        let moneyPattern = #"(?i)^(?:(?:renewal price|next payment|price)\s*:\s*)?(?:(?<prefix>[A-Z]{3}|[£€])\s*(?<first>[0-9]+(?:[.,][0-9]+)?)|(?<second>[0-9]+(?:[.,][0-9]+)?)\s*(?<suffix>[A-Z]{3}|[£€]))\s*(?:/\s*|per\s+|every\s+)(?<cadence>week|2 weeks|month|3 months|year)$"#
        guard let pattern = try? NSRegularExpression(pattern: moneyPattern) else { return nil }
        var candidates: [(Money, Bill.Repeat)] = []
        var dates = Set<Date>()
        var names = Set<String>()
        for line in cleaned {
            let ns = line as NSString
            if let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                func value(_ key: String) -> String? {
                    let range = match.range(withName: key)
                    return range.location == NSNotFound ? nil : ns.substring(with: range)
                }
                guard let rawCode = value("prefix") ?? value("suffix"),
                      let raw = value("first") ?? value("second"),
                      let cadence = value("cadence")?.lowercased() else { return nil }
                let code = rawCode == "£" ? "GBP" : rawCode == "€" ? "EUR" : rawCode.uppercased()
                // Reject grouping-like 1,000 for a 2-decimal currency.
                let fractional = raw.split(whereSeparator: { $0 == "." || $0 == "," })
                let digits = CurrencyInfo.fractionDigits(for: code)
                guard Locale.commonISOCurrencyCodes.contains(code),
                      fractional.count <= 2, fractional.count == 1 || fractional[1].count <= digits,
                      let decimal = Decimal(string: raw.replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX")),
                      let amount = Money.checked(major: decimal, currencyCode: code),
                      amount.minorUnits > 0, amount.decimalValue == decimal else { return nil }
                let repeats: Bill.Repeat = switch cadence {
                case "week": .weekly
                case "2 weeks": .everyTwoWeeks
                case "month": .monthly
                case "3 months": .everyThreeMonths
                default: .yearly
                }
                candidates.append((amount, repeats))
            }
            if let label = line.range(of: #"(?i)^(?:renews(?: on)?|next renewal|next billing date)\s*:?\s+"#, options: .regularExpression) {
                let raw = String(line[label.upperBound...])
                // Require an explicit year; no regional numeric date guess.
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.timeZone = calendar.timeZone
                formatter.isLenient = false
                let formats = ["yyyy-MM-dd", "MMM d, yyyy", "MMMM d, yyyy", "d MMM yyyy", "d MMMM yyyy"]
                var parsed = Set<Date>()
                for format in formats {
                    formatter.dateFormat = format
                    if let date = formatter.date(from: raw),
                       formatter.string(from: date).caseInsensitiveCompare(raw) == .orderedSame {
                        parsed.insert(date)
                    }
                }
                guard parsed.count == 1, let date = parsed.first,
                      date >= calendar.startOfDay(for: today),
                      let limit = calendar.date(byAdding: .year, value: 2, to: today), date <= limit else { return nil }
                dates.insert(date)
            }
            if let label = line.range(of: #"(?i)^(?:service|subscription name)\s*:\s*"#, options: .regularExpression) {
                let name = String(line[label.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, name.count <= 100,
                      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                names.insert(name)
            }
        }
        guard let first = candidates.first,
              candidates.allSatisfy({ $0.0 == first.0 && $0.1 == first.1 }),
              dates.count == 1, let date = dates.first, names.count <= 1 else { return nil }
        return Self(name: names.first, amount: first.0, repeats: first.1, dueDate: date)
    }
}
