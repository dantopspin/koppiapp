import Foundation

/// Calendar-day semantics are shared across all bill presentations.
enum BillDisplayStatus: Equatable {
    case paid, overdue, today, tomorrow, upcoming

    init(due: Date, now: Date, calendar: Calendar, paid: Bool = false) {
        if paid { self = .paid; return }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                            to: calendar.startOfDay(for: due)).day ?? 0
        switch days {
        case ..<0: self = .overdue
        case 0: self = .today
        case 1: self = .tomorrow
        default: self = .upcoming
        }
    }

    var needsAttention: Bool { self == .overdue || self == .tomorrow || self == .today }

    func label(due: Date, now: Date, calendar: Calendar, locale: Locale, compact: Bool = false) -> String {
        let sameYear = calendar.isDate(due, equalTo: now, toGranularity: .year)
        let date = sameYear
            ? due.formatted(.dateTime.day().month(.abbreviated).locale(locale))
            : due.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
        switch self {
        case .paid: return AppLanguage.localized("Paid", locale: locale)
        case .overdue:
            return compact ? AppLanguage.localized("Overdue", locale: locale)
                : AppLanguage.localized("Overdue · \(date)", locale: locale)
        case .today:
            return compact ? AppLanguage.localized("Today", locale: locale)
                : AppLanguage.localized("Today · \(date)", locale: locale)
        case .tomorrow:
            return AppLanguage.localized("Tomorrow · \(date)", locale: locale)
        case .upcoming: return date
        }
    }
}
