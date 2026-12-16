import AppIntents
import Foundation

/// Finds payments for Siri. Runs in the app process against the live store.
struct PaymentQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [PaymentEntity.ID]) async throws -> [PaymentEntity] {
        guard ExternalFinancePrivacy.allowsDisclosure() else { return [] }
        guard !MoneyStore.shared.isWriteBlocked else { throw CocoaError(.fileReadUnknown) }
        let wanted = Set(identifiers)
        return MoneyStore.shared.payments
            .filter { wanted.contains($0.id) }
            .map { PaymentEntity(payment: $0, resolvedTitle: MoneyStore.shared.displayTitle(for: $0)) }
    }

    /// The most recent payments, for pickers in Shortcuts.
    @MainActor
    func suggestedEntities() async throws -> [PaymentEntity] {
        guard ExternalFinancePrivacy.allowsDisclosure() else { return [] }
        guard !MoneyStore.shared.isWriteBlocked else { throw CocoaError(.fileReadUnknown) }
        return MoneyStore.shared.payments
            .newestFirst()
            .prefix(10)
            .map { PaymentEntity(payment: $0, resolvedTitle: MoneyStore.shared.displayTitle(for: $0)) }
    }
}
