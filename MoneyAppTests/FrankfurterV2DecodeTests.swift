import Foundation
import Testing
@testable import MoneyApp

struct FrankfurterV2DecodeTests {
    let now = ISO8601DateFormatter().date(from: "2026-12-18T12:00:00Z") ?? .now

    @Test("A v2 list decodes into a USD table that includes KZT and RUB")
    func decodes() throws {
        let json = #"[{"date":"2026-12-09","base":"USD","quote":"CNY","rate":6.6673},{"date":"2026-12-09","base":"USD","quote":"KZT","rate":465.15},{"date":"2026-12-09","base":"USD","quote":"RUB","rate":82.89}]"#
        let table = try ExchangeRateService.decodeHistorical(Data(json.utf8), requestedDay: "2026-12-09", now: now)

        #expect(table.base == "USD")
        #expect(table.rates["USD"] == 1)
        #expect(table.rates["KZT"] == Decimal(string: "465.15"))
        #expect(table.rates["RUB"] == Decimal(string: "82.89"))
    }

    @Test("A weekend request may use the previous working day's rates")
    func weekend() throws {
        let json = #"[{"date":"2026-12-18","base":"USD","quote":"KZT","rate":464.47}]"#
        let table = try ExchangeRateService.decodeHistorical(Data(json.utf8), requestedDay: "2026-12-20", now: now)
        #expect(table.rates["KZT"] != nil)
    }

    @Test("Rates dated after the requested day, or too old, are refused")
    func refusesOutOfWindow() {
        let future = #"[{"date":"2026-12-19","base":"USD","quote":"KZT","rate":464}]"#
        let old = #"[{"date":"2026-12-01","base":"USD","quote":"KZT","rate":464}]"#
        #expect(throws: (any Error).self) {
            try ExchangeRateService.decodeHistorical(Data(future.utf8), requestedDay: "2026-12-18", now: now)
        }
        #expect(throws: (any Error).self) {
            try ExchangeRateService.decodeHistorical(Data(old.utf8), requestedDay: "2026-12-18", now: now)
        }
    }

    @Test("An empty list, a wrong base or a zero rate is refused")
    func refusesBad() {
        for json in ["[]",
                     #"[{"date":"2026-12-18","base":"EUR","quote":"KZT","rate":464}]"#,
                     #"[{"date":"2026-12-18","base":"USD","quote":"KZT","rate":0}]"#] {
            #expect(throws: (any Error).self) {
                try ExchangeRateService.decodeHistorical(Data(json.utf8), requestedDay: "2026-12-18", now: now)
            }
        }
    }

    @Test("Mixed dates and crypto codes in one list keep only that day's currencies")
    func mixedList() throws {
        let json = #"[{"date":"2026-12-16","base":"USD","quote":"AAVE","rate":0.01168},{"date":"2026-12-17","base":"USD","quote":"KZT","rate":463.5},{"date":"2026-12-17","base":"USD","quote":"CNY","rate":6.7037},{"date":"2026-12-16","base":"USD","quote":"BTC","rate":0.000022981},{"date":"2026-12-17","base":"USD","quote":"RUB","rate":80.5}]"#
        let table = try ExchangeRateService.decodeHistorical(Data(json.utf8), requestedDay: "2026-12-17", now: now)

        #expect(table.rates["KZT"] == Decimal(string: "463.5"))
        #expect(table.rates["CNY"] != nil)
        #expect(table.rates["AAVE"] == nil)
        #expect(table.rates["BTC"] == nil)
    }
}
