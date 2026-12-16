import Foundation

/// Payments added in one sitting share a time, as imported days do. Their place in
/// the store then says which came later, so every list shows them the same way.
extension Sequence where Element == Payment {
    func newestFirst() -> [Payment] {
        enumerated()
            .sorted { ($0.element.date, $0.offset) > ($1.element.date, $1.offset) }
            .map(\.element)
    }

    func oldestFirst() -> [Payment] {
        enumerated()
            .sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }
            .map(\.element)
    }

    var newest: Payment? {
        reduce(nil) { latest, payment in
            guard let latest, payment.date < latest.date else { return payment }
            return latest
        }
    }
}
