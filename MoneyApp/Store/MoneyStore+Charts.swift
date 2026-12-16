import Foundation
import OSLog

struct ChartsCacheKey: Equatable {
    let paymentsRevision: Int
    let planRevision: Int
    let billsRevision: Int
    let archivedCyclesRevision: Int
    let ratesRevision: Int
    let clockRevision: Int
    let offset: Int
    let range: HistoryDateRange?
    var cardsRevision: Int = 0
}

extension MoneyStore {
    /// One current presentation model. Category focus and chart style do not
    /// change the underlying figures; actual store inputs still invalidate it.
    func chartsModel(offset: Int, customRange: HistoryDateRange?) -> ChartsModel {
        _ = (payments, plan, bills, archivedCycles, rates, now, calendar, cards)
        let key = ChartsCacheKey(
            paymentsRevision: paymentsRevision,
            planRevision: planRevision,
            billsRevision: billsRevision,
            archivedCyclesRevision: archivedCyclesRevision,
            ratesRevision: ratesRevision,
            clockRevision: clockRevision,
            offset: offset,
            range: customRange,
            cardsRevision: cardsRevision
        )
        if let cached = chartsCache, cached.key == key {
            return cached.value
        }
        let interval = Self.performanceSignposter.beginInterval("ChartsModelRebuild", id: Self.performanceSignposter.makeSignpostID())
        defer { Self.performanceSignposter.endInterval("ChartsModelRebuild", interval) }
        let value = ChartsModel(store: self, offset: offset, customRange: customRange)
        chartsCache = (key, value)
        return value
    }
}
