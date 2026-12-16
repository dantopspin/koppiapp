import Foundation

/// Read-only agenda. Forecasts never become ledger obligations just by viewing them.
enum UpcomingBillsCalendar {
    struct Entry: Identifiable {
        enum ID: Hashable {
            case recorded(UUID)
            case projected(UUID, Date)
        }

        let bill: Bill
        let isProjected: Bool
        var id: ID {
            isProjected ? .projected(bill.recurringID, bill.dueDate) : .recorded(bill.id)
        }
    }

    struct Day: Identifiable {
        let date: Date
        let entries: [Entry]
        var id: Date { date }
    }

    static func month(offset: Int, today: Date, calendar: Calendar) -> DateInterval? {
        guard (0..<12).contains(offset),
              let current = calendar.dateInterval(of: .month, for: today),
              let date = calendar.date(byAdding: .month, value: offset, to: current.start)
        else { return nil }
        return calendar.dateInterval(of: .month, for: date)
    }

    static func days(bills: [Bill], month: DateInterval, today: Date, calendar: Calendar) -> [Day] {
        let start = max(month.start, calendar.startOfDay(for: today))
        let recorded = Set(bills.map(\.id))
        let expanded = CycleRoller.materialize(bills, before: month.end, calendar: calendar)
        let entries = expanded.filter {
            !$0.isPaid && $0.dueDate >= start && $0.dueDate < month.end
        }.map { Entry(bill: $0, isProjected: !recorded.contains($0.id)) }
        return grouped(entries, calendar: calendar)
    }

    static func overdue(bills: [Bill], today: Date, calendar: Calendar) -> [Day] {
        grouped(bills.filter {
            !$0.isPaid && $0.dueDate < calendar.startOfDay(for: today)
        }.map { Entry(bill: $0, isProjected: false) }, calendar: calendar)
    }

    private static func grouped(_ entries: [Entry], calendar: Calendar) -> [Day] {
        Dictionary(grouping: entries) { calendar.startOfDay(for: $0.bill.dueDate) }
            .map { date, entries in
                Day(date: date, entries: entries.sorted {
                    if $0.bill.dueDate != $1.bill.dueDate { return $0.bill.dueDate < $1.bill.dueDate }
                    if $0.bill.name != $1.bill.name { return $0.bill.name < $1.bill.name }
                    return $0.bill.recurringID.uuidString < $1.bill.recurringID.uuidString
                })
            }
            .sorted { $0.date < $1.date }
    }
}
