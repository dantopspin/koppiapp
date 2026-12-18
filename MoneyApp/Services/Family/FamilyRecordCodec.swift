import CryptoKit
import Foundation

/// Stable, opaque CloudKit identity. Record names contain no monetary values,
/// notes, display names, or raw statement references.
struct FamilyRecordKey: Codable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case plan, card, payment, bill, savingsGoal, recurringIncome, customCategory
        case debt, ownedThing, tripBudget, archivedCycle, netWorthObservation, statementDeletion
    }

    let kind: Kind
    let identifier: String

    static let plan = Self(kind: .plan, identifier: "root")

    static func entity(_ kind: Kind, _ id: UUID) -> Self {
        Self(kind: kind, identifier: id.uuidString.lowercased())
    }

    static func statementDeletion(_ identity: StatementIdentity) -> Self {
        // These are already source-scoped digests, never raw bank identifiers.
        let encoded = [identity.source.rawValue, identity.accountDigest, identity.referenceDigest]
            .map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(encoded.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Self(kind: .statementDeletion, identifier: digest)
    }

    var recordName: String { "kf1-\(kind.rawValue)-\(identifier)" }

    var isValid: Bool {
        switch kind {
        case .plan: return self == .plan
        case .statementDeletion: return Self.isDigest(identifier)
        default: return UUID(uuidString: identifier)?.uuidString.lowercased() == identifier
        }
    }

    var canTombstone: Bool { kind != .plan && kind != .statementDeletion }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Typed values, not arbitrary JSON fragments. Equality is semantic: a
/// dictionary or Set encoded in a different order is not a financial edit.
/// Keep payment legs, balance anchors and reconciliation evidence together.
enum FamilyRecordBody: Codable, Equatable, Sendable {
    case plan(SpendingPlan)
    case card(Card)
    case payment(Payment)
    case bill(Bill)
    case savingsGoal(SavingsGoal)
    case recurringIncome(RecurringIncome)
    case customCategory(CustomCategory)
    case debt(Debt)
    case ownedThing(OwnedThing)
    case tripBudget(TripBudget)
    case archivedCycle(CycleSummary)
    case netWorthObservation(NetWorthObservation)
    case statementDeletion(StatementIdentity)
    case tombstone(FamilyRecordKey)

    var key: FamilyRecordKey {
        switch self {
        case .plan: .plan
        case .card(let value): .entity(.card, value.id)
        case .payment(let value): .entity(.payment, value.id)
        case .bill(let value): .entity(.bill, value.id)
        case .savingsGoal(let value): .entity(.savingsGoal, value.id)
        case .recurringIncome(let value): .entity(.recurringIncome, value.id)
        case .customCategory(let value): .entity(.customCategory, value.id)
        case .debt(let value): .entity(.debt, value.id)
        case .ownedThing(let value): .entity(.ownedThing, value.id)
        case .tripBudget(let value): .entity(.tripBudget, value.id)
        case .archivedCycle(let value): .entity(.archivedCycle, value.id)
        case .netWorthObservation(let value): .entity(.netWorthObservation, value.id)
        case .statementDeletion(let value): .statementDeletion(value)
        case .tombstone(let key): key
        }
    }

    var isTombstone: Bool {
        if case .tombstone = self { return true }
        return false
    }
}

struct FamilyRecord: Codable, Equatable, Sendable {
    static let currentSchema = 1
    let schema: Int
    let ledgerSchema: Int
    let spaceID: UUID
    let body: FamilyRecordBody

    init(spaceID: UUID, body: FamilyRecordBody) {
        schema = Self.currentSchema
        ledgerSchema = MoneySnapshot.currentVersion
        self.spaceID = spaceID
        self.body = body
    }

    var key: FamilyRecordKey { body.key }

    func validate(in expectedSpaceID: UUID) throws {
        guard schema == Self.currentSchema, ledgerSchema == MoneySnapshot.currentVersion else {
            throw FamilyRecordError.unsupportedSchema
        }
        guard spaceID == expectedSpaceID, key.isValid else { throw FamilyRecordError.wrongSpaceOrKey }
        if body.isTombstone, !key.canTombstone { throw FamilyRecordError.invalidTombstone }
        if case .statementDeletion(let identity) = body {
            guard FamilyRecordKey.isDigest(identity.accountDigest),
                  FamilyRecordKey.isDigest(identity.referenceDigest) else {
                throw FamilyRecordError.invalidLedger
            }
        }
    }
}

enum FamilyRecordError: String, Error, Codable, Equatable, Sendable {
    case unsupportedSchema
    case wrongSpaceOrKey
    case duplicateRecord
    case invalidTombstone
    case missingPlan
    case invalidLedger
    case duplicateBillPayment
    case unsupportedAttachment
    case inconsistentDeletion
}

/// A complete known version of the ledger, never a partial CloudKit delta.
/// Construct only after assembling and verifying all parts of a candidate.
struct FamilyRecordSet: Codable, Equatable, Sendable {
    let spaceID: UUID
    let records: [FamilyRecordKey: FamilyRecord]

    init(spaceID: UUID, records: [FamilyRecord]) throws {
        var mapped: [FamilyRecordKey: FamilyRecord] = [:]
        for record in records {
            try record.validate(in: spaceID)
            guard mapped.updateValue(record, forKey: record.key) == nil else {
                throw FamilyRecordError.duplicateRecord
            }
        }
        self.spaceID = spaceID
        self.records = mapped
    }

    private enum CodingKeys: String, CodingKey { case spaceID, records }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(spaceID: container.decode(UUID.self, forKey: .spaceID),
                      records: container.decode([FamilyRecord].self, forKey: .records))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(spaceID, forKey: .spaceID)
        try container.encode(records.values.sorted(by: { $0.key.recordName < $1.key.recordName }), forKey: .records)
    }
}

enum FamilyRecordCodec {
    /// No raw MoneyStore.shared or personal-snapshot export API. Only a
    /// Family storage handle can project records. The coordinator must also
    /// ensure the handle still belongs to an active authorized session.
    /// previousLocal is the last DURABLY committed local projection, not an
    /// arbitrary partial remote result.
    static func project(
        _ ledger: FamilyLedgerStorage.Opened,
        previousLocal: FamilyRecordSet? = nil
    ) throws -> FamilyRecordSet {
        let snapshot = ledger.snapshot
        let spaceID = ledger.spaceID
        try validate(snapshot)
        guard previousLocal.map({ $0.spaceID == spaceID }) ?? true else {
            throw FamilyRecordError.wrongSpaceOrKey
        }
        var bodies: [FamilyRecordBody] = [.plan(snapshot.plan)]
        bodies += snapshot.cards.map(FamilyRecordBody.card)
        bodies += snapshot.payments.map(FamilyRecordBody.payment)
        bodies += snapshot.bills.map(FamilyRecordBody.bill)
        bodies += snapshot.savingsGoals.map(FamilyRecordBody.savingsGoal)
        bodies += snapshot.recurringIncomes.map(FamilyRecordBody.recurringIncome)
        bodies += snapshot.customCategories.map(FamilyRecordBody.customCategory)
        bodies += snapshot.debts.map(FamilyRecordBody.debt)
        bodies += snapshot.things.map(FamilyRecordBody.ownedThing)
        bodies += snapshot.tripBudgets.map(FamilyRecordBody.tripBudget)
        bodies += snapshot.archivedCycles.map(FamilyRecordBody.archivedCycle)
        bodies += snapshot.netWorthHistory.map(FamilyRecordBody.netWorthObservation)
        bodies += snapshot.deletedStatementIdentities.map(FamilyRecordBody.statementDeletion)
        bodies += snapshot.deletedPaymentIDs.map { .tombstone(.entity(.payment, $0)) }
        let current = try FamilyRecordSet(spaceID: spaceID, records: bodies.map { FamilyRecord(spaceID: spaceID, body: $0) })
        guard let previousLocal else { return current }
        var combined = current.records
        for (key, prior) in previousLocal.records {
            if let next = combined[key] {
                // Same identity is never resurrected, even on a local edit.
                guard !prior.body.isTombstone || next.body.isTombstone else {
                    throw FamilyRecordError.inconsistentDeletion
                }
            } else {
                // An immutable deletion fact must survive every local version.
                guard key.canTombstone else { throw FamilyRecordError.inconsistentDeletion }
                combined[key] = FamilyRecord(spaceID: spaceID, body: .tombstone(key))
            }
        }
        return try FamilyRecordSet(spaceID: spaceID, records: Array(combined.values))
    }

    /// Builds a complete candidate before any write/acknowledgement. Local-only
    /// preferences and capture queues can come only from the same Family space.
    static func snapshot(
        from set: FamilyRecordSet,
        preservingLocal local: FamilyLedgerStorage.Opened? = nil
    ) throws -> MoneySnapshot {
        guard local.map({ $0.spaceID == set.spaceID }) ?? true else {
            throw FamilyRecordError.wrongSpaceOrKey
        }
        guard let root = set.records[.plan], case .plan(let plan) = root.body else {
            throw FamilyRecordError.missingPlan
        }
        var result = MoneySnapshot(cards: [], payments: [], bills: [], plan: plan, checkItems: [])
        for (key, record) in set.records.sorted(by: { $0.key.recordName < $1.key.recordName }) {
            try record.validate(in: set.spaceID)
            guard record.key == key else { throw FamilyRecordError.wrongSpaceOrKey }
            switch record.body {
            case .plan: break
            case .card(let value): result.cards.append(value)
            case .payment(let value): result.payments.append(value)
            case .bill(let value): result.bills.append(value)
            case .savingsGoal(let value): result.savingsGoals.append(value)
            case .recurringIncome(let value): result.recurringIncomes.append(value)
            case .customCategory(let value): result.customCategories.append(value)
            case .debt(let value): result.debts.append(value)
            case .ownedThing(let value): result.things.append(value)
            case .tripBudget(let value): result.tripBudgets.append(value)
            case .archivedCycle(let value): result.archivedCycles.append(value)
            case .netWorthObservation(let value): result.netWorthHistory.append(value)
            case .statementDeletion(let value): result.deletedStatementIdentities.append(value)
            case .tombstone(let key):
                if key.kind == .payment, let id = UUID(uuidString: key.identifier) {
                    result.deletedPaymentIDs.append(id)
                }
            }
        }
        // Sorting input records is deterministic; preserve device-local card
        // and owned-asset ordering for identities the device already knows.
        result.payments.sort { $0.date != $1.date ? $0.date > $1.date : $0.id.uuidString < $1.id.uuidString }
        result.bills.sort { $0.dueDate != $1.dueDate ? $0.dueDate < $1.dueDate : $0.id.uuidString < $1.id.uuidString }
        result.archivedCycles.sort { $0.start != $1.start ? $0.start < $1.start : $0.id.uuidString < $1.id.uuidString }
        result.netWorthHistory.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id.uuidString < $1.id.uuidString }
        if let prior = local?.snapshot {
            result.cards = preservingOrder(result.cards, previous: prior.cards)
            result.things = preservingOrder(result.things, previous: prior.things)
            result.checkItems = prior.checkItems
            result.merchantRules = prior.merchantRules
            result.favoritePayments = prior.favoritePayments
            result.defaultCardID = prior.defaultCardID.flatMap { id in result.cards.contains(where: { $0.id == id }) ? id : nil }
            result.unseenCycleSummary = prior.unseenCycleSummary.flatMap { unseen in result.archivedCycles.first(where: { $0.id == unseen.id }) }
            guard Set(prior.deletedPaymentIDs).isSubset(of: Set(result.deletedPaymentIDs)),
                  Set(prior.deletedStatementIdentities).isSubset(of: Set(result.deletedStatementIdentities)) else {
                throw FamilyRecordError.inconsistentDeletion
            }
        }
        try validate(result)
        return result
    }

    private static func preservingOrder<T: Identifiable>(_ values: [T], previous: [T]) -> [T] {
        // IDs come from validated unique record keys.
        let byID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        let known = Set(previous.map(\.id))
        return previous.compactMap { byID[$0.id] } + values.filter { !known.contains($0.id) }
    }

    /// Reuse existing ledger/backup validation and reject the legacy-only
    /// shapes that cannot have valid multi-device financial meaning.
    static func validate(_ snapshot: MoneySnapshot) throws {
        guard snapshot.version == MoneySnapshot.currentVersion,
              snapshot.widgetLedgerID == nil, snapshot.statementImportReceipt == nil,
              snapshot.payments.allSatisfy({ $0.addedBy == nil }) else {
            throw FamilyRecordError.invalidLedger
        }
        guard snapshot.payments.allSatisfy({ $0.attachmentFilename == nil && $0.receiptEvidence == nil }) else {
            throw FamilyRecordError.unsupportedAttachment
        }
        do {
            try LocalBackupService.validateSnapshotSemantics(snapshot, bundledAttachments: [])
        } catch { throw FamilyRecordError.invalidLedger }
        guard LedgerIntegrityAudit.inspect(snapshot).issues.isEmpty,
              snapshot.plan.start.timeIntervalSinceReferenceDate.isFinite,
              snapshot.plan.end.timeIntervalSinceReferenceDate.isFinite,
              snapshot.plan.start < snapshot.plan.end || snapshot.plan.budgetActivationIsTrackingPlaceholder,
              snapshot.plan.categoryLimits.values.allSatisfy({ $0 >= 0 }),
              Set(snapshot.customCategories.map(\.id)).count == snapshot.customCategories.count,
              Set(snapshot.archivedCycles.map(\.id)).count == snapshot.archivedCycles.count,
              snapshot.payments.allSatisfy({ $0.date.timeIntervalSinceReferenceDate.isFinite }),
              snapshot.bills.allSatisfy({ $0.dueDate.timeIntervalSinceReferenceDate.isFinite }) else {
            throw FamilyRecordError.invalidLedger
        }
        let accounts = Dictionary(uniqueKeysWithValues: snapshot.cards.map { ($0.id, $0.currencyCode) })
        guard snapshot.savingsGoals.allSatisfy({ accounts[$0.cardID] == $0.target.currencyCode }),
              snapshot.recurringIncomes.allSatisfy({ accounts[$0.cardID] == $0.amount.currencyCode }) else {
            throw FamilyRecordError.invalidLedger
        }
        // A bill occurrence has one linked settlement. Concurrent duplicate
        // settlements are not silently counted twice or arbitrarily discarded.
        let links = snapshot.payments.compactMap(\.billID)
        guard Set(links).count == links.count else { throw FamilyRecordError.duplicateBillPayment }
    }
}

private extension SpendingPlan {
    var budgetActivationIsTrackingPlaceholder: Bool {
        activation == .trackingOnly && start == end && limit.minorUnits == 0
    }
}
