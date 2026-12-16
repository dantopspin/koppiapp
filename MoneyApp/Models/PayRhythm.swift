import Foundation

/// How often money arrives. It decides when a pay cycle ends and the next one opens.
enum PayRhythm: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case monthly, everyTwoWeeks, weekly, changes

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .monthly: "Monthly"
        case .everyTwoWeeks: "2 weeks"
        case .weekly: "Weekly"
        case .changes: "Varies"
        }
    }

    var defaultDaysToPayday: Int {
        switch self {
        case .monthly, .changes: 30
        case .everyTwoWeeks: 14
        case .weekly: 7
        }
    }

    /// The payday after `date`. `changes` has no fixed length, so it carries the
    /// length of the cycle that just ended forward.
    func nextPayday(after date: Date, lastCycleDays: Int, calendar: Calendar, monthlyAnchorDay: Int? = nil) -> Date {
        let start = calendar.startOfDay(for: date)
        let components: DateComponents = switch self {
        case .weekly: DateComponents(day: 7)
        case .everyTwoWeeks: DateComponents(day: 14)
        case .monthly: DateComponents(month: 1)
        case .changes: DateComponents(day: max(1, lastCycleDays))
        }
        let next: Date
        if self == .monthly {
            let anchor = monthlyAnchorDay ?? calendar.component(.day, from: start)
            let candidate = Self.monthlyBoundary(from: start, by: 1, anchorDay: anchor, calendar: calendar)
            let days = calendar.dateComponents([.day], from: start, to: candidate).day ?? 0
            // Westward timezone travel can shift a 1st-of-month end onto the previous
            // month's last day, making a +1 month boundary snap back to a 1-day cycle.
            next = days < 15
                ? Self.monthlyBoundary(from: start, by: 2, anchorDay: anchor, calendar: calendar)
                : candidate
        } else {
            next = calendar.date(byAdding: components, to: start) ?? start
        }
        // A rhythm must always move forward, or rolling would never finish.
        return next > start ? next : (calendar.date(byAdding: .day, value: 1, to: start) ?? start)
    }

    /// Shift directly to the target month, then clamp the intended day only there.
    static func monthlyBoundary(from date: Date, by months: Int, anchorDay: Int, calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: date)
        guard months != 0 else { return start }
        guard let shifted = calendar.date(byAdding: .month, value: months, to: start),
              let days = calendar.range(of: .day, in: .month, for: shifted) else { return start }
        let targetDay = min(max(anchorDay, days.lowerBound), days.upperBound - 1)
        let delta = targetDay - calendar.component(.day, from: shifted)
        return calendar.date(byAdding: .day, value: delta, to: shifted) ?? shifted
    }

    /// The rhythm a cycle of this many days looks most like. Used to fill in plans
    /// saved before the rhythm was recorded.
    static func inferred(fromDays days: Int) -> PayRhythm {
        switch days {
        case ..<11: .weekly
        case 11..<21: .everyTwoWeeks
        default: .monthly
        }
    }
}
