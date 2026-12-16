import AppIntents
import CoreTransferable
import Foundation

/// A payment as Siri and Apple Intelligence see it. Rows on screen are tagged with
/// `.appEntityIdentifier`, so "send this to Aisha" or "what was that?" works on what
/// you're looking at, and other apps receive a plain-text line.
struct PaymentEntity: AppEntity, Transferable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Payment"
    static let defaultQuery = PaymentQuery()

    let id: UUID
    let title: String
    let amountText: String
    let date: Date

    init(payment: Payment, locale: Locale = .current, resolvedTitle: String? = nil) {
        id = payment.id
        title = resolvedTitle ?? payment.displayTitle
        let amount = payment.amount.formatted(locale: locale)
        amountText = payment.kind == .moneyIn ? "+\(amount)" : "−\(amount)"
        date = payment.date
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(amountText) · \(date.formatted(date: .abbreviated, time: .shortened))"
        )
    }

    /// "Coffee −£4.50, 29 Nov 2026"
    var shareText: String {
        "\(title) \(amountText), \(date.formatted(date: .abbreviated, time: .omitted))"
    }

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.shareText)
    }
}
