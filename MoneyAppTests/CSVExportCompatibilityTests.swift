import Foundation
import Testing
@testable import MoneyApp

struct CSVExportCompatibilityTests {
    @Test func markedCSVKeepsExactLegacyWireFormatting() throws {
        let id = UUID()
        let category = try #require(CustomCategory(id: id, name: "=Original", systemImage: "tag", tint: .ink))
        let duplicate = try #require(CustomCategory(id: id, name: "Do not use", systemImage: "tag", tint: .ink))
        let account = Card(name: "Checking, personal", currencyCode: "KWD", tint: .violet, openingBalance: 0)
        let destination = Card(name: "Vault", currencyCode: "JPY", tint: .mint, openingBalance: 0)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let expense = Payment(amount: Money(minorUnits: 1234, currencyCode: "KWD"),
            category: category.category, cardID: account.id, note: "=formula", date: date)
        let move = Payment(kind: .move, amount: Money(minorUnits: 2500, currencyCode: "KWD"),
            category: category.category, cardID: account.id, date: date.addingTimeInterval(60),
            destinationCardID: destination.id, destinationAmount: Money(minorUnits: 25, currencyCode: "JPY"))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let first = formatter.string(from: date)
        let second = formatter.string(from: move.date)
        let header = "Date,Amount,Currency,Type,What for,Card,Description,Destination account,Destination amount,Destination currency,Koppi CSV v1"
        let expected = "\u{FEFF}" + header + "\r\n" +
            "\(first),-1.234,KWD,expense,'=Original,\"Checking, personal\",'=formula,,,,\r\n" +
            "\(second),2.500,KWD,move,'=Original,\"Checking, personal\",,Vault,25,JPY,\r\n"
        #expect(CSVExporter.csv(payments: [move, expense], cards: [account, destination],
                                customCategories: [category, duplicate]) == expected)
    }
}
