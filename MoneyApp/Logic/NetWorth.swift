import Foundation

/// "Your total": everything you have minus everything you owe, live.
/// Traty asks for a manual monthly snapshot; this updates with every payment.
struct NetWorth: Equatable, Sendable {
    let cards: Int
    let things: Int
    let owedToYou: Int
    let youOwe: Int
    /// Items in other currencies with no rate available, so not counted.
    let skippedOtherCurrency: Int
    var hasOverflowedComponents = false
    var hasUnknownAccountBalances = false

    var isComplete: Bool {
        !hasUnknownAccountBalances && !hasOverflowedTotals && skippedOtherCurrency == 0
    }

    /// A clamped intermediate value cannot be presented as an exact total,
    /// even when another component would later bring it back into range.
    var hasOverflowedTotals: Bool {
        let (assets, assetsOverflow) = cards.addingReportingOverflow(things)
        let (receivables, receivablesOverflow) = assets.addingReportingOverflow(owedToYou)
        let (_, totalOverflow) = receivables.subtractingReportingOverflow(youOwe)
        return hasOverflowedComponents || assetsOverflow || receivablesOverflow || totalOverflow
    }

    struct Valuation: Equatable, Sendable {
        let minorUnits: Int
        let skippedOtherCurrency: Int
        let hasOverflowed: Bool

        var isComplete: Bool { skippedOtherCurrency == 0 && !hasOverflowed }
    }

    static func value(
        _ amounts: [Money],
        currencyCode: String,
        convert: (Money) -> Money?
    ) -> Valuation {
        var total = 0
        var skipped = 0
        var overflowed = false
        for money in amounts {
            let converted = money.currencyCode == currencyCode ? money : convert(money)
            guard let converted, converted.currencyCode == currencyCode else {
                skipped += 1
                continue
            }
            let (_, overflow) = total.addingReportingOverflow(converted.minorUnits)
            overflowed = overflowed || overflow
            total = total.addingClamped(converted.minorUnits)
        }
        return Valuation(minorUnits: total, skippedOtherCurrency: skipped, hasOverflowed: overflowed)
    }

    var total: Int {
        cards
            .addingClamped(things)
            .addingClamped(owedToYou)
            .subtractingClamped(youOwe)
    }

    /// Other currencies go through `convert` (today's rate); ones it can't convert are skipped and counted.
    static func compute(
        cardBalances: [Money],
        things: [OwnedThing],
        debts: [Debt],
        currencyCode: String,
        convert: (Money) -> Money? = { _ in nil }
    ) -> NetWorth {
        let open = debts.filter(\.isOpen)
        let cards = value(cardBalances, currencyCode: currencyCode, convert: convert)
        let owned = value(things.map(\.value), currencyCode: currencyCode, convert: convert)
        let receivables = value(open.filter { $0.direction == .owedToMe }.map(\.amount), currencyCode: currencyCode, convert: convert)
        let liabilities = value(open.filter { $0.direction == .iOwe }.map(\.amount), currencyCode: currencyCode, convert: convert)
        let components = [cards, owned, receivables, liabilities]
        return NetWorth(cards: cards.minorUnits, things: owned.minorUnits,
                        owedToYou: receivables.minorUnits, youOwe: liabilities.minorUnits,
                        skippedOtherCurrency: components.reduce(0) { $0 + $1.skippedOtherCurrency },
                        hasOverflowedComponents: components.contains { $0.hasOverflowed })
    }
}


/// Frozen observation of the complete net worth visible when the user saves it.
/// Never reconstruct missing historical asset valuations or revalue past totals.
struct NetWorthObservation: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let capturedAt: Date
    let day: String
    let currencyCode: String
    let cards: Int
    let things: Int
    let owedToYou: Int
    let youOwe: Int
    let usesCurrencyConversion: Bool

    static let maximumCount = 3_650

    var total: Int? {
        let assets = cards.addingReportingOverflow(things)
        guard !assets.overflow else { return nil }
        let receivables = assets.partialValue.addingReportingOverflow(owedToYou)
        guard !receivables.overflow else { return nil }
        let result = receivables.partialValue.subtractingReportingOverflow(youOwe)
        return result.overflow ? nil : result.partialValue
    }

    var isValid: Bool {
        capturedAt.timeIntervalSinceReferenceDate.isFinite &&
            StatementBookingEvidence.validDay(day) &&
            Locale.commonISOCurrencyCodes.contains(currencyCode) &&
            things >= 0 && owedToYou >= 0 && youOwe >= 0 && total != nil
    }

    struct DayKey: Hashable {
        let day: String
        let currencyCode: String
    }

    var dayKey: DayKey { DayKey(day: day, currencyCode: currencyCode) }

    static func validStored(_ values: [Self]) -> Bool {
        values.count <= maximumCount &&
            Set(values.map(\.id)).count == values.count &&
            Set(values.map(\.dayKey)).count == values.count &&
            values.allSatisfy(\.isValid)
    }

    static func capture(worth: NetWorth, currencyCode: String, at date: Date,
                        calendar: Calendar, usesCurrencyConversion: Bool) -> Self? {
        guard worth.isComplete,
              date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        let result = Self(id: UUID(), capturedAt: date,
                          day: String(format: "%04d-%02d-%02d", year, month, day),
                          currencyCode: currencyCode, cards: worth.cards, things: worth.things,
                          owedToYou: worth.owedToYou, youOwe: worth.youOwe,
                          usesCurrencyConversion: usesCurrencyConversion)
        return result.isValid ? result : nil
    }
}


/// Read-only projection of frozen observations. A saved local day is placed on a
/// fixed Gregorian timeline, never shifted by the current device time zone.
struct NetWorthTrend {
    struct Point: Identifiable, Equatable {
        let id: UUID
        let day: String
        let date: Date
        let minorUnits: Int
        let usesCurrencyConversion: Bool
    }

    let currencies: [String]
    let currencyCode: String?
    let points: [Point]

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    init(observations: [NetWorthObservation], preferredCurrency: String, selectedCurrency: String?) {
        // Refuse ambiguous or invalid history rather than drawing a partial
        // series that could look authoritative.
        guard NetWorthObservation.validStored(observations) else {
            currencies = []
            currencyCode = nil
            points = []
            return
        }
        let codes = Set(observations.map(\.currencyCode)).sorted()
        currencies = codes
        let code = [selectedCurrency, preferredCurrency].compactMap { $0 }
            .first { codes.contains($0) } ?? codes.first
        currencyCode = code
        let calendar = Self.calendar
        points = observations.filter { $0.currencyCode == code }.compactMap { observation in
            let parts = observation.day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, let total = observation.total,
                  let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
            return Point(id: observation.id, day: observation.day, date: date,
                         minorUnits: total, usesCurrencyConversion: observation.usesCurrencyConversion)
        }.sorted { $0.date < $1.date }
    }

    /// Scrubbing selects an actual observation, never an interpolated balance.
    /// Midpoint ties select the earlier observation.
    func nearest(to date: Date?) -> Point? {
        guard let date, date.timeIntervalSinceReferenceDate.isFinite,
              let first = points.first, let last = points.last,
              date >= first.date, date <= last.date else { return nil }
        return points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }
}
