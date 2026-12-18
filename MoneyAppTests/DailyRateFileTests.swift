import Foundation
import Testing
@testable import MoneyApp

struct DailyRateFileTests {
    let now = ISO8601DateFormatter().date(from: "2026-12-18T12:00:00Z") ?? .now

    @Test("The daily file decodes with upper-case codes and USD as the base")
    func decodes() throws {
        let json = #"{"date":"2026-12-18","usd":{"kzt":461.72687862,"rub":83.5,"eur":0.93,"bad":-1}}"#
        let table = try ExchangeRateService.decodeDailyFile(Data(json.utf8), requestedDay: "2026-12-18", now: now)

        #expect(table.base == "USD")
        #expect(table.rates["USD"] == 1)
        #expect(table.rates["KZT"] == Decimal(string: "461.72687862"))
        #expect(table.rates["RUB"] != nil)
        #expect(table.rates["BAD"] == nil)
    }

    @Test("A file published after the requested day is refused")
    func refusesFuture() {
        let json = #"{"date":"2026-12-19","usd":{"kzt":461.7}}"#
        #expect(throws: (any Error).self) {
            try ExchangeRateService.decodeDailyFile(Data(json.utf8), requestedDay: "2026-12-18", now: now)
        }
    }

    @Test("A file much older than the requested day is refused")
    func refusesStale() {
        let json = #"{"date":"2026-12-01","usd":{"kzt":461.7}}"#
        #expect(throws: (any Error).self) {
            try ExchangeRateService.decodeDailyFile(Data(json.utf8), requestedDay: "2026-12-18", now: now)
        }
    }

    @Test("A file with no rates is refused")
    func refusesEmpty() {
        let json = #"{"date":"2026-12-18","usd":{}}"#
        #expect(throws: (any Error).self) {
            try ExchangeRateService.decodeDailyFile(Data(json.utf8), requestedDay: "2026-12-18", now: now)
        }
    }
}
