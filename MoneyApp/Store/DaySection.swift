import Foundation

/// One day in History: its payments and the day's money-out total.
struct DaySection: Identifiable, Hashable, Sendable {
    let day: Date
    let payments: [Payment]
    let totalOut: Money

    var id: Date { day }
}
