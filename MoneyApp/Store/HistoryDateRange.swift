import Foundation

/// A from–to filter for History. Both ends are whole days, inclusive.
struct HistoryDateRange: Equatable, Hashable, Sendable {
    var start: Date
    var end: Date

    func contains(_ date: Date, calendar: Calendar) -> Bool {
        let day = calendar.startOfDay(for: date)
        return day >= calendar.startOfDay(for: min(start, end)) && day <= calendar.startOfDay(for: max(start, end))
    }

    /// "3 Nov – 15 Nov", with the year only when it isn't this year.
    func formatted(calendar: Calendar, now: Date, locale: Locale = .current) -> String {
        let sameYear = calendar.isDate(start, equalTo: now, toGranularity: .year)
            && calendar.isDate(end, equalTo: now, toGranularity: .year)
        var style: Date.FormatStyle = sameYear ? .dateTime.day().month() : .dateTime.day().month().year()
        style.locale = locale
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        if calendar.isDate(start, inSameDayAs: end) {
            return start.formatted(style)
        }
        return "\(start.formatted(style)) – \(end.formatted(style))"
    }

    /// An inclusive range from payday through today, not the calendar month.
    static func currentCycle(plan: SpendingPlan, today: Date, calendar: Calendar) -> Self {
        let end = min(calendar.startOfDay(for: today), calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: plan.end)) ?? today)
        return Self(start: min(calendar.startOfDay(for: plan.start), end), end: end)
    }

    static func confirmationLabel(for range: Self?, cycle: Self?, today: Date, calendar: Calendar, locale: Locale = .current) -> String {
        guard let range else { return String(localized: "Apply: All dates", locale: locale) }
        func matches(_ other: Self) -> Bool {
            calendar.isDate(range.start, inSameDayAs: other.start) && calendar.isDate(range.end, inSameDayAs: other.end)
        }
        if let cycle, matches(cycle) { return String(localized: "Apply: This cycle", locale: locale) }
        for preset in Preset.allCases where matches(preset.range(today: today, calendar: calendar)) {
            var resource = preset.title
            resource.locale = locale
            let title = String(localized: resource)
            return String(localized: "Apply: \(title)", locale: locale)
        }
        let title = range.formatted(calendar: calendar, now: today, locale: locale)
        return String(localized: "Apply: \(title)", locale: locale)
    }

    /// Keep the action label short; the full range remains in its accessibility label and form.
    static func compactConfirmationLabel(for range: Self?, cycle: Self?, today: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let full = confirmationLabel(for: range, cycle: cycle, today: today, calendar: calendar, locale: locale)
        guard full.count > 24, let range else { return full }
        var style: Date.FormatStyle = .dateTime.month(.abbreviated).day()
        style.locale = locale
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        if !calendar.isDate(range.start, equalTo: range.end, toGranularity: .year) {
            return String(localized: "Apply: Custom dates", locale: locale)
        }
        let title = calendar.isDate(range.start, inSameDayAs: range.end)
            ? range.start.formatted(style)
            : "\(range.start.formatted(style))–\(range.end.formatted(style))"
        let short = String(localized: "Apply: \(title)", locale: locale)
        return short.count <= 24 ? short : String(localized: "Apply: Custom dates", locale: locale)
    }

    /// Quick picks shown above the two date pickers.
    enum Preset: CaseIterable, Identifiable {
        case last7Days, thisMonth, lastMonth, last3Months

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .last7Days: "Last 7 days"
            case .thisMonth: "This month"
            case .lastMonth: "Last month"
            case .last3Months: "Last 3 months"
            }
        }

        func range(today: Date, calendar: Calendar) -> HistoryDateRange {
            let day = calendar.startOfDay(for: today)
            let monthStart = calendar.dateInterval(of: .month, for: day)?.start ?? day
            switch self {
            case .last7Days:
                return HistoryDateRange(start: calendar.date(byAdding: .day, value: -6, to: day) ?? day, end: day)
            case .thisMonth:
                return HistoryDateRange(start: monthStart, end: day)
            case .lastMonth:
                let start = calendar.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
                let end = calendar.date(byAdding: .day, value: -1, to: monthStart) ?? monthStart
                return HistoryDateRange(start: start, end: end)
            case .last3Months:
                return HistoryDateRange(start: calendar.date(byAdding: .month, value: -3, to: day) ?? day, end: day)
            }
        }
    }
}
