import Darwin
import Foundation
import OSLog

extension MoneyStore {
    // MARK: Search and sections

    /// Cached earliest payment date so `HistoryView.body` avoids O(N) scans per redraw.
    var earliestPaymentDate: Date? {
        let payments = self.payments
        if let cached = earliestPaymentCache, cached.paymentsRevision == paymentsRevision { return cached.value }
        let value = payments.min { $0.date < $1.date }?.date
        earliestPaymentCache = (paymentsRevision, value)
        return value
    }

    /// Flat, pre-sorted History search index. All ASCII keys live in a single contiguous
    /// byte buffer so warm scans run a single `withUnsafeBufferPointer` outside the loop
    /// with zero per-item closures, zero ARC traffic, and single-pass `DaySection` emission.
    struct SearchIndex {
        let payments: [Payment]
        let dayStarts: [Date]
        let keys: [String]
        let isASCII: [Bool]
        let asciiBytes: ContiguousArray<UInt8>
        let byteOffsets: [Int]
        let byteLengths: [Int]
    }

    struct SearchIndexCacheKey: Equatable {
        let paymentsRevision: Int
        let cardsRevision: Int
        let categoriesRevision: Int
        // A clock tick doesn't change any indexed text or payment date.
        // Capture the zone separately for autoupdating calendars.
        let zoneIdentifier: String
        let calendar: Calendar
        let languageKey: String
    }

    struct NLSearchCacheKey: Equatable {
        let query: String
        let languageKey: String
        let categoriesRevision: Int
        let startOfToday: Date
        let calendar: Calendar
    }

    struct DaySectionsKey: Equatable {
        var paymentsRevision: Int
        var cardsRevision: Int
        var categoriesRevision: Int
        var planRevision: Int
        var clockRevision: Int
        var languageKey: String
        var query: String
        var tokens: [HistoryToken]
        var filter: HistoryFilter
        var range: HistoryDateRange?
        var naturalFilter: NaturalLanguageSearchParser.NaturalSearchFilter? = nil
    }

    /// Cached natural-language query parsing keyed by query, active language, custom categories,
    /// and calendar day so unrelated redraws in `HistoryView.body` never re-run regexes.
    func parsedNaturalSearch(_ query: String, locale: Locale? = nil) -> NaturalLanguageSearchParser.ParsedQuery {
        let (now, calendar, customCategories) = (self.now, self.calendar, self.customCategories)
        let languageKey = AppLanguage.activeCacheKey(locale: locale)
        let key = NLSearchCacheKey(
            query: query,
            languageKey: languageKey,
            categoriesRevision: categoriesRevision,
            startOfToday: calendar.startOfDay(for: now),
            calendar: calendar
        )
        if let cached = nlSearchCache, cached.key == key {
            return cached.value
        }
        let parsed = NaturalLanguageSearchParser.parse(
            query,
            now: now,
            calendar: calendar,
            customCategories: customCategories,
            locale: locale ?? AppLanguage.activeEffectiveLocale()
        )
        nlSearchParseCount &+= 1
        nlSearchCache = (key, parsed)
        return parsed
    }

    /// The search index, rebuilt only when payments, cards, custom categories, or active
    /// app language change — never on exchange-rate refreshes or unrelated redraws.
    private func indexedPayments(locale: Locale? = nil) -> SearchIndex {
        // Read the inputs before the cache hit, so Observation still tracks them.
        let (payments, cards) = (self.payments, self.cards)
        _ = customCategories
        let resolvedLocale = locale ?? AppLanguage.activeEffectiveLocale()
        let languageKey = AppLanguage.activeCacheKey(locale: locale)
        let key = SearchIndexCacheKey(
            paymentsRevision: paymentsRevision,
            cardsRevision: cardsRevision,
            categoriesRevision: categoriesRevision,
            zoneIdentifier: calendar.timeZone.identifier,
            calendar: calendar,
            languageKey: languageKey
        )
        if let cached = searchIndexCache, cached.key == key { return cached.value }

        var cardNames: [Card.ID: String] = [:]
        cardNames.reserveCapacity(cards.count)
        for card in cards { cardNames[card.id] = card.name }
        // A dozen categories, not ten thousand: look each title up once in the active locale.
        var categoryTitles: [SpendCategory: String] = [:]
        var amountTitles: [Money: String] = [:]
        let calendar = self.calendar
        var lastDay: DateInterval?

        struct RawEntry {
            let index: Int
            let payment: Payment
            let dayStart: Date
            let key: String
        }
        var rawEntries: [RawEntry] = []
        rawEntries.reserveCapacity(payments.count)
        for (index, payment) in payments.enumerated() {
            let dayStart: Date
            if let lastDay, payment.date >= lastDay.start, payment.date < lastDay.end {
                dayStart = lastDay.start
            } else if let interval = calendar.dateInterval(of: .day, for: payment.date) {
                lastDay = interval
                dayStart = interval.start
            } else {
                dayStart = calendar.startOfDay(for: payment.date)
                lastDay = nil
            }
            let title: String
            if let known = categoryTitles[payment.category] {
                title = known
            } else {
                title = categoryName(payment.category, locale: resolvedLocale)
                categoryTitles[payment.category] = title
            }
            let amountTitle: String
            if let known = amountTitles[payment.amount] {
                amountTitle = known
            } else {
                amountTitle = payment.amount.decimalValue.description
                amountTitles[payment.amount] = amountTitle
            }
            // A separator no one can type, so a match can't span two fields.
            let source = cardNames[payment.cardID] ?? ""
            // Transfers remain findable by either card.
            let destination = payment.destinationCardID.flatMap { cardNames[$0] } ?? ""
            var raw = "\(payment.note)\u{1F}\(title)\u{1F}\(amountTitle)\u{1F}\(source)\u{1F}\(destination)"
            if let allocations = payment.categoryAllocations {
                for part in allocations where part.category != payment.category {
                    let name = categoryTitles[part.category] ?? categoryName(part.category, locale: resolvedLocale)
                    categoryTitles[part.category] = name
                    raw += "\u{1F}" + name
                }
            }
            let foldedKey = Self.folded(raw, locale: resolvedLocale)
            rawEntries.append(RawEntry(index: index, payment: payment, dayStart: dayStart, key: foldedKey))
        }
        // Pre-sort once in exact DaySection order (dayStart desc, payment.date desc, store index desc)
        // so warm searches emit DaySections in a single linear pass with zero dictionary/sort overhead.
        rawEntries.sort { lhs, rhs in
            if lhs.dayStart != rhs.dayStart { return lhs.dayStart > rhs.dayStart }
            if lhs.payment.date != rhs.payment.date { return lhs.payment.date > rhs.payment.date }
            return lhs.index > rhs.index
        }

        let count = rawEntries.count
        var sortedPayments: [Payment] = []
        var dayStarts: [Date] = []
        var keys: [String] = []
        var isASCII: [Bool] = []
        var asciiBytes = ContiguousArray<UInt8>()
        var byteOffsets: [Int] = []
        var byteLengths: [Int] = []
        sortedPayments.reserveCapacity(count)
        dayStarts.reserveCapacity(count)
        keys.reserveCapacity(count)
        isASCII.reserveCapacity(count)
        byteOffsets.reserveCapacity(count)
        byteLengths.reserveCapacity(count)
        asciiBytes.reserveCapacity(count * 40)

        for entry in rawEntries {
            sortedPayments.append(entry.payment)
            dayStarts.append(entry.dayStart)
            keys.append(entry.key)
            let utf8 = entry.key.utf8
            let ascii = utf8.allSatisfy { $0 < 128 && $0 != 13 }
            isASCII.append(ascii)
            let offset = asciiBytes.count
            byteOffsets.append(offset)
            asciiBytes.append(contentsOf: utf8)
            byteLengths.append(asciiBytes.count - offset)
        }

        let value = SearchIndex(
            payments: sortedPayments,
            dayStarts: dayStarts,
            keys: keys,
            isASCII: isASCII,
            asciiBytes: asciiBytes,
            byteOffsets: byteOffsets,
            byteLengths: byteLengths
        )
        searchIndexBuildCount &+= 1
        searchIndexCache = (key, value)
        return value
    }

    /// Case, accents and width set aside, as `localizedStandardContains` does,
    /// but once per payment instead of once per comparison.
    static func folded(_ text: String, locale: Locale = .current) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .precomposedStringWithCanonicalMapping
    }

    /// History grouped by day, newest first, filtered by search text, tokens, kind, and optional natural-language conditions.
    func daySections(
        matching search: String,
        tokens: [HistoryToken] = [],
        filter: HistoryFilter,
        range: HistoryDateRange? = nil,
        naturalFilter: NaturalLanguageSearchParser.NaturalSearchFilter? = nil,
        locale: Locale? = nil
    ) -> [DaySection] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let payments = self.payments
        _ = (cards, customCategories, calendar, plan)
        let resolvedLocale = locale ?? AppLanguage.activeEffectiveLocale()
        let languageKey = AppLanguage.activeCacheKey(locale: locale)
        let key = DaySectionsKey(
            paymentsRevision: paymentsRevision,
            cardsRevision: cardsRevision,
            categoriesRevision: categoriesRevision,
            planRevision: planRevision,
            clockRevision: clockRevision,
            languageKey: languageKey,
            query: query,
            tokens: tokens,
            filter: filter,
            range: range,
            naturalFilter: naturalFilter
        )
        // The body runs this again on every pass, with the same arguments.
        if let cached = daySectionsCache, cached.key == key { return cached.value }
        let interval = Self.performanceSignposter.beginInterval("HistorySectionsRebuild", id: Self.performanceSignposter.makeSignpostID())
        defer { Self.performanceSignposter.endInterval("HistorySectionsRebuild", interval) }

        // Compile the token sets and calendar bounds once, not once per payment.
        var categories: Set<SpendCategory> = naturalFilter?.categories ?? []
        var cardIDs: Set<Card.ID> = []
        for token in tokens {
            switch token {
            case .category(let category): categories.insert(category)
            case .card(let id, _): cardIDs.insert(id)
            }
        }
        let effectiveFilter = filter != .all ? filter : (naturalFilter?.kind ?? .all)
        let effectiveRange = range ?? naturalFilter?.range
        let effectiveCurrency = naturalFilter?.currencyCode
        let effectiveAmount = naturalFilter?.amountCondition

        let calendar = self.calendar
        let bounds = effectiveRange.map {
            calendar.startOfDay(for: min($0.start, $0.end))...calendar.startOfDay(for: max($0.start, $0.end))
        }
        let unrestricted = effectiveFilter == .all && categories.isEmpty && cardIDs.isEmpty && effectiveCurrency == nil && effectiveAmount == nil
        let currency = currencyCode

        func passesFilters(_ payment: Payment) -> Bool {
            unrestricted || (effectiveFilter.includes(payment)
                && (categories.isEmpty || payment.allocatedCategories.contains(where: { categories.contains($0) }))
                && (cardIDs.isEmpty || cardIDs.contains(payment.cardID)
                    || (payment.kind == .move && payment.destinationCardID.map { cardIDs.contains($0) } == true))
                && (effectiveCurrency == nil || payment.amount.currencyCode == effectiveCurrency)
                && (effectiveAmount == nil || effectiveAmount?.matches(payment.amount) == true))
        }

        let sections: [DaySection]
        if query.isEmpty {
            // Keep store order within each bucket. Calendar day intervals handle DST
            // and non-Gregorian calendars; sequential dates reuse the last interval.
            var grouped: [Date: [Payment]] = [:]
            var lastDay: DateInterval?
            for payment in payments where passesFilters(payment) {
                let day: Date
                if let lastDay, payment.date >= lastDay.start, payment.date < lastDay.end {
                    day = lastDay.start
                } else if let interval = calendar.dateInterval(of: .day, for: payment.date) {
                    lastDay = interval
                    day = interval.start
                } else {
                    day = calendar.startOfDay(for: payment.date)
                    lastDay = nil
                }
                guard bounds?.contains(day) ?? true else { continue }
                grouped[day, default: []].append(payment)
            }
            sections = grouped.keys.sorted(by: >).map { day in
                let bucket = grouped[day] ?? []
                var ascending = true
                if bucket.count > 1 {
                    for j in 1..<bucket.count where bucket[j - 1].date > bucket[j].date {
                        ascending = false
                        break
                    }
                }
                let items = ascending ? Array(bucket.reversed()) : bucket.newestFirst()
                var out = 0
                for p in items where p.isSpending {
                    if let value = EverydayInsights.frozenValue(p, currency: currency) {
                        out = out.addingClamped(value)
                    }
                }
                return DaySection(day: day, payments: items, totalOut: Money(minorUnits: out, currencyCode: currency))
            }
        } else {
            let foldedQuery = Self.folded(query, locale: resolvedLocale)
            let foldedNeedle = ContiguousArray(foldedQuery.utf8)
            let index = indexedPayments(locale: locale)
            let needleCount = foldedNeedle.count
            let asciiNeedle = foldedNeedle.allSatisfy { $0 < 128 }
            var built: [DaySection] = []
            var currentDay: Date?
            var currentItems: [Payment] = []
            var currentOut = 0
            let totalCount = index.payments.count
            index.asciiBytes.withUnsafeBufferPointer { flatBuf in
                foldedNeedle.withUnsafeBufferPointer { nBuf in
                    let flatBase = flatBuf.baseAddress
                    let nBase = nBuf.baseAddress
                    let singleByte = needleCount == 1 ? Int32(nBase?[0] ?? 0) : 0
                    for i in 0..<totalCount {
                        let matched: Bool
                        // Both haystack and needle are NFC-precomposed and folded.
                        // Use flat UTF-8 byte scan as an O(1)-overhead pre-filter for all scripts,
                        // then confirm exact Swift grapheme-cluster semantics on non-ASCII candidates.
                        if needleCount > 0, let flatBase, let nBase {
                            let hLen = index.byteLengths[i]
                            if hLen < needleCount {
                                matched = false
                            } else {
                                let byteHit = needleCount == 1
                                    ? memchr(flatBase + index.byteOffsets[i], singleByte, hLen) != nil
                                    : memmem(flatBase + index.byteOffsets[i], hLen, nBase, needleCount) != nil
                                if !byteHit {
                                    matched = false
                                } else if asciiNeedle && index.isASCII[i] {
                                    matched = true
                                } else {
                                    matched = index.keys[i].contains(foldedQuery)
                                }
                            }
                        } else {
                            matched = index.keys[i].contains(foldedQuery)
                        }
                        if matched {
                            let payment = index.payments[i]
                            let dayStart = index.dayStarts[i]
                            if passesFilters(payment), bounds?.contains(dayStart) ?? true {
                                if currentDay != dayStart {
                                    if let day = currentDay {
                                        built.append(DaySection(day: day, payments: currentItems, totalOut: Money(minorUnits: currentOut, currencyCode: currency)))
                                    }
                                    currentDay = dayStart
                                    currentItems = [payment]
                                    currentOut = payment.isSpending ? (EverydayInsights.frozenValue(payment, currency: currency) ?? 0) : 0
                                } else {
                                    currentItems.append(payment)
                                    if payment.isSpending, let value = EverydayInsights.frozenValue(payment, currency: currency) {
                                        currentOut = currentOut.addingClamped(value)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let day = currentDay {
                built.append(DaySection(day: day, payments: currentItems, totalOut: Money(minorUnits: currentOut, currencyCode: currency)))
            }
            sections = built
        }
        daySectionsCache = (key, sections)
        return sections
    }

    /// Cached day totals keep the calendar strip independent of search and scroll state.
    var historySpendingByDay: [Date: Money] {
        let (payments, calendar, currencyCode) = (self.payments, self.calendar, self.currencyCode)
        if let cached = dayTotalsCache,
           cached.paymentsRevision == paymentsRevision,
           cached.planRevision == planRevision,
           cached.clockRevision == clockRevision {
            return cached.value
        }
        var sums: [Date: Int] = [:]
        var lastDay: DateInterval?
        for payment in payments where payment.isSpending {
            let dayStart: Date
            if let cached = lastDay, payment.date >= cached.start && payment.date < cached.end {
                dayStart = cached.start
            } else {
                dayStart = calendar.startOfDay(for: payment.date)
                if let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) {
                    lastDay = DateInterval(start: dayStart, end: nextDay)
                }
            }
            if let value = EverydayInsights.frozenValue(payment, currency: currencyCode) {
                sums[dayStart, default: 0] = sums[dayStart, default: 0].addingClamped(value)
            }
        }
        let value = sums.mapValues { Money(minorUnits: $0, currencyCode: currencyCode) }
        dayTotalsCache = (paymentsRevision, planRevision, clockRevision, value)
        return value
    }

    func suggestedSpelling(for search: String, locale: Locale? = nil) -> String? {
        let query = MerchantRule.normalized(search)
        guard (5...32).contains(query.count) else { return nil }
        // Use the search index already built for the empty results page.
        for payment in indexedPayments(locale: locale).payments.prefix(128) where payment.addedBy == nil && !payment.note.isEmpty {
            if MerchantRule.closeSpelling(query, MerchantRule.normalized(payment.note)) { return payment.note }
        }
        return nil
    }

    /// Shown as soon as History's search opens: the most-used categories this
    /// period, then each card when there's more than one. Often the search ends here.
    func suggestedHistoryTokens(excluding chosen: [HistoryToken]) -> [HistoryToken] {
        let (payments, plan, cards) = (self.payments, self.plan, self.cards)
        if let cached = suggestionsCache,
           cached.paymentsRevision == paymentsRevision,
           cached.planRevision == planRevision,
           cached.cardsRevision == cardsRevision,
           cached.chosen == chosen {
            return cached.value
        }
        var counts: [SpendCategory: Int] = [:]
        for payment in payments where plan.contains(payment.date) && payment.isSpending {
            for category in payment.allocatedCategories { counts[category, default: 0] += 1 }
        }
        let categories = counts.sorted { $0.value > $1.value }.prefix(4).map { HistoryToken.category($0.key) }
        let cardTokens = cards.count > 1 ? cards.map { HistoryToken.card($0.id, name: $0.name) } : []
        let value = (categories + cardTokens).filter { !chosen.contains($0) }
        suggestionsCache = (paymentsRevision, planRevision, cardsRevision, chosen, value)
        return value
    }
}
