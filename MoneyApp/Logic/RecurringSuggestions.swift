import Foundation

/// Conservative, read-only detection. Never creates or settles a bill automatically.
enum RecurringSuggestions {
    struct Candidate: Identifiable, Equatable {
        var id: String
        var name: String
        var amount: Money
        var category: SpendCategory
        var nextDue: Date
        var repeats: Bill.Repeat
        var evidenceCount: Int
        var varies = false
        var previousPrice: Money? = nil
        var subscriptionDiscovery = false
        var limitedEvidence = false
    }

    static func candidates(payments: [Payment], bills: [Bill], today: Date, calendar: Calendar,
                           forSubscriptions: Bool = false) -> [Candidate] {
        let existing = Set(bills.map { MerchantRule.normalized($0.name) + "|" + $0.amount.currencyCode })
        let cutoff = calendar.date(byAdding: .day, value: -1_100, to: today) ?? today
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: today)) ?? today
        // A refunded charge or linked transfer fee is not evidence of an active subscription.
        let refundedIDs = forSubscriptions ? Set(payments.compactMap(\.refundedPurchaseID)) : []
        var groups: [String: [Payment]] = [:]
        for payment in payments where payment.date >= cutoff && payment.date < tomorrow &&
            payment.isEveryday && payment.categoryAllocations == nil && payment.addedBy == nil && payment.amount.minorUnits > 0 {
            if forSubscriptions, payment.linkedTransferID != nil || refundedIDs.contains(payment.id) { continue }
            let merchant = MerchantRule.normalized(payment.note)
            guard !merchant.isEmpty, !existing.contains(merchant + "|" + payment.amount.currencyCode) else { continue }
            groups[merchant + "|" + payment.amount.currencyCode + "|" + payment.cardID.uuidString, default: []].append(payment)
        }
        return groups.compactMap { key, records in
            let ordered = records.sorted { $0.date < $1.date }
            guard ordered.count >= 2, let last = ordered.last,
                  ordered.allSatisfy({ $0.category == last.category }) else { return nil }
            let limitedEvidence = ordered.count == 2
            // Two charges are enough to suggest an annual bill only when the
            // amount is identical, category explicitly bills, and anchor fits.
            if limitedEvidence {
                guard forSubscriptions, last.category == .bills, ordered.first?.amount == last.amount else { return nil }
            }
            let minimum = ordered.map { $0.amount.minorUnits }.min() ?? 0
            let maximum = ordered.map { $0.amount.minorUnits }.max() ?? 0
            let prior = ordered[0].amount
            let originalRun = ordered.prefix { $0.amount == prior }.count
            let step = last.amount != prior && originalRun >= 2 &&
                ordered.dropFirst(originalRun).allSatisfy { $0.amount == last.amount }
            // Allow 10% scatter or one change up to 30% after a stable price.
            let tolerance = step ? (prior.minorUnits / 10) * 3 + (prior.minorUnits % 10) * 3 / 10 : minimum / 10
            guard maximum - minimum <= tolerance else { return nil }
            let days = ordered.map { calendar.startOfDay(for: $0.date) }
            let gaps = zip(days, days.dropFirst()).map { calendar.dateComponents([.day], from: $0.0, to: $0.1).day ?? 0 }
            let repeatType: Bill.Repeat
            let component: Calendar.Component
            let stride: Int
            if gaps.allSatisfy({ (6...8).contains($0) }) {
                repeatType = .weekly; component = .day; stride = 7
            } else if gaps.allSatisfy({ (13...15).contains($0) }) {
                repeatType = .everyTwoWeeks; component = .day; stride = 14
            } else if gaps.allSatisfy({ (26...33).contains($0) }) {
                repeatType = .monthly; component = .month; stride = 1
            } else if gaps.allSatisfy({ (87...94).contains($0) }) {
                repeatType = .everyThreeMonths; component = .month; stride = 3
            } else if gaps.allSatisfy({ (360...370).contains($0) }) {
                repeatType = .yearly; component = .month; stride = 12
            } else { return nil }
            guard !limitedEvidence || repeatType == .yearly else { return nil }
            let due: Date
            if component == .month {
                // Fit a calendar anchor, allowing weekend renewals to post on
                // Friday or Monday, including shifts over a month boundary.
                if let renewal = monthlyDue(days, stride: stride, calendar: calendar) {
                    due = renewal
                } else {
                    // Posted a day or so off on weekdays too: still regular, so go from the last one.
                    guard !limitedEvidence, gaps.allSatisfy({ stride == 1 ? (27...32).contains($0) : stride == 3 ? (89...93).contains($0) : (364...367).contains($0) }) else { return nil }
                    // Only a last payment on the month's final day can have been shortened; any
                    // other day is the real one, even if an earlier payment fell on the 31st.
                    let lastDay = calendar.startOfDay(for: last.date)
                    let wasShortened = calendar.date(byAdding: .day, value: 1, to: lastDay)
                        .map { calendar.component(.day, from: $0) == 1 } ?? false
                    let dayNumbers = days.map { calendar.component(.day, from: $0) }
                    let anchor = (wasShortened ? dayNumbers.max() : dayNumbers.last) ?? 1
                    due = PayRhythm.monthlyBoundary(from: last.date, by: stride, anchorDay: anchor, calendar: calendar)
                }
            } else if let next = calendar.date(byAdding: component, value: stride, to: calendar.startOfDay(for: last.date)),
                  next >= today {
                due = next
            } else { return nil }
            guard due >= today else { return nil }
            return Candidate(id: key, name: last.note, amount: last.amount, category: last.category,
                             nextDue: due, repeats: repeatType, evidenceCount: ordered.count,
                             varies: maximum != minimum, previousPrice: step && originalRun == ordered.count - 1 ? prior : nil,
                             subscriptionDiscovery: forSubscriptions, limitedEvidence: limitedEvidence)
        }.sorted { $0.nextDue < $1.nextDue || ($0.nextDue == $1.nextDue && $0.id < $1.id) }
    }

    private static func monthlyDue(_ dates: [Date], stride: Int, calendar: Calendar) -> Date? {
        guard let first = dates.first else { return nil }
        var best: (score: Int, date: Date)?
        for shift in [0, -1, 1, -2, 2] {
            guard let origin = calendar.date(byAdding: .day, value: shift, to: first) else { continue }
            let day = calendar.component(.day, from: origin)
            let monthEnd = calendar.range(of: .day, in: .month, for: origin)?.count
            for anchor in day == monthEnd && day < 31 ? [day, 31] : [day] {
                var score = 0
                var valid = true
                for (i, actual) in dates.enumerated() {
                    let due = PayRhythm.monthlyBoundary(from: origin, by: i * stride, anchorDay: anchor, calendar: calendar)
                    if actual == due { continue }
                    let delta = calendar.dateComponents([.day], from: due, to: actual).day ?? 99
                    guard (-2...2).contains(delta), calendar.isDateInWeekend(due), !calendar.isDateInWeekend(actual) else {
                        valid = false
                        break
                    }
                    score += abs(delta)
                }
                if valid, score < (best?.score ?? Int.max) {
                    best = (score, PayRhythm.monthlyBoundary(from: origin, by: dates.count * stride,
                                                            anchorDay: anchor, calendar: calendar))
                }
            }
        }
        return best?.date
    }
}
