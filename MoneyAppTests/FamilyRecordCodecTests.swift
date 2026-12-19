@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilyRecordCodecTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func money(_ value: Int) -> Money { Money(minorUnits: value, currencyCode: "USD") }

    private func base(space: UUID, cards: [Card], extra: [FamilyRecordBody] = []) throws -> FamilyRecordSet {
        let plan = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: .current).plan
        let bodies: [FamilyRecordBody] = [.plan(plan)] + cards.map(FamilyRecordBody.card) + extra
        return try FamilyRecordSet(spaceID: space, records: bodies.map { FamilyRecord(spaceID: space, body: $0) })
    }

    private func card(_ name: String = "Shared") -> Card {
        Card(name: name, currencyCode: "USD", tint: .violet, openingBalance: 100_000)
    }

    private func expense(on card: Card, amount: Int = 1500, billID: UUID? = nil) -> Payment {
        Payment(amount: money(amount), category: .groceries, cardID: card.id, note: "Family expense", date: now, billID: billID)
    }

    @Test func isolatedProjectionRoundTripsPaymentAndTransferWithoutDevicePreferences() async throws {
        let id = UUID()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let scope = try FamilySpaceScope(spaceID: id, accountIdentifier: "owner")
        let storage = FamilyLedgerStorage(scope: scope, root: folder)
        let opened = try await storage.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        let source = card("Cash")
        let target = card("Savings")
        let payment = expense(on: source)
        let transfer = Payment(payload: .transfer(destinationCardID: target.id, destinationAmount: money(5_000),
                                                   destinationPlanAmount: nil, destinationPlanRate: nil),
                               amount: money(5_000), category: .other, cardID: source.id, date: now)
        var next = opened.snapshot
        next.cards = [source, target]
        next.payments = [payment, transfer]
        next.defaultCardID = target.id
        next.savingsGoals = [SavingsGoal(cardID: target.id, name: "Holiday", target: money(80_000))]
        next.deletedPaymentIDs = [UUID()]
        let committed = try await storage.commit(next, expecting: opened.revision)
        let records = try FamilyRecordCodec.project(committed)
        let bytes = try JSONEncoder().encode(records)
        let decodedSet = try JSONDecoder().decode(FamilyRecordSet.self, from: bytes)
        #expect(decodedSet == records)
        let shared = try FamilyRecordCodec.snapshot(from: records)
        #expect(Set(shared.payments) == Set(next.payments))
        #expect(Set(shared.cards) == Set(next.cards))
        #expect(shared.savingsGoals == next.savingsGoals)
        #expect(shared.deletedPaymentIDs == next.deletedPaymentIDs)
        #expect(shared.defaultCardID == nil)
        let local = try FamilyRecordCodec.snapshot(from: records, preservingLocal: committed)
        #expect(local.defaultCardID == target.id)
        #expect(local.cards.map(\.id) == [source.id, target.id])
        var changes: [Card.ID: Int] = [:]
        transfer.accumulateMovements(into: &changes)
        #expect(changes[source.id] == -5_000)
        #expect(changes[target.id] == 5_000)
    }

    @Test func duplicateAndCrossSpaceRecordsAreRejected() throws {
        let space = UUID()
        let source = try base(space: space, cards: [card()])
        let records = Array(source.records.values)
        #expect(throws: FamilyRecordError.duplicateRecord) {
            try FamilyRecordSet(spaceID: space, records: records + [records[0]])
        }
        #expect(throws: FamilyRecordError.wrongSpaceOrKey) {
            try FamilyRecordSet(spaceID: UUID(), records: records)
        }
        let forbidden = FamilyRecord(spaceID: space, body: .tombstone(.plan))
        #expect(throws: FamilyRecordError.invalidTombstone) {
            try FamilyRecordSet(spaceID: space, records: [forbidden])
        }
    }

    @Test func independentOfflineExpensesMergeAndConcurrentMoneyEditConflicts() throws {
        let id = UUID()
        let cash = card()
        let initial = try base(space: id, cards: [cash])
        let a = expense(on: cash, amount: 100)
        let b = expense(on: cash, amount: 200)
        let left = try base(space: id, cards: [cash], extra: [.payment(a)])
        let right = try base(space: id, cards: [cash], extra: [.payment(b)])
        guard case .merged(_, let result) = try FamilyRecordSetMerge.resolve(base: initial, local: left, remote: right) else {
            Issue.record("Independent additions must merge")
            return
        }
        #expect(Set(result.payments) == Set([a, b]))

        var editedLeft = a
        editedLeft.amount = money(300)
        editedLeft.planAmount = money(300)
        var editedRight = a
        editedRight.amount = money(400)
        editedRight.planAmount = money(400)
        let first = try base(space: id, cards: [cash], extra: [.payment(editedLeft)])
        let second = try base(space: id, cards: [cash], extra: [.payment(editedRight)])
        guard case .conflicts(let conflicts) = try FamilyRecordSetMerge.resolve(base: left, local: first, remote: second) else {
            Issue.record("Concurrent edits to the same money amount must conflict")
            return
        }
        #expect(conflicts.map(\.key) == [.entity(.payment, a.id)])
    }

    @Test func concurrentBillSettlementsFailCandidateValidation() throws {
        let id = UUID()
        let source = card()
        let bill = Bill(name: "Rent", amount: money(10_000), dueDate: now, paidOn: now)
        let a = expense(on: source, amount: 10_000, billID: bill.id)
        let b = expense(on: source, amount: 10_000, billID: bill.id)
        var unpaid = bill
        unpaid.paidOn = nil
        let initial = try base(space: id, cards: [source], extra: [.bill(unpaid)])
        let left = try base(space: id, cards: [source], extra: [.bill(bill), .payment(a)])
        let right = try base(space: id, cards: [source], extra: [.bill(bill), .payment(b)])
        #expect(throws: FamilyRecordError.duplicateBillPayment) {
            try FamilyRecordSetMerge.resolve(base: initial, local: left, remote: right)
        }
    }

    @Test func knownPaymentDeletionDoesNotBecomeAbsence() throws {
        let id = UUID()
        let source = card()
        let payment = expense(on: source)
        let initial = try base(space: id, cards: [source], extra: [.payment(payment)])
        let deleted = try base(space: id, cards: [source], extra: [.tombstone(.entity(.payment, payment.id))])
        guard case .merged(let set, let snapshot) = try FamilyRecordSetMerge.resolve(base: initial, local: deleted, remote: initial) else {
            Issue.record("Unchanged remote payment must accept explicit deletion")
            return
        }
        #expect(set.records[.entity(.payment, payment.id)]?.body.isTombstone == true)
        #expect(snapshot.deletedPaymentIDs == [payment.id])
        #expect(snapshot.payments.isEmpty)
        let missing = try base(space: id, cards: [source])
        guard case .conflicts = try FamilyRecordSetMerge.resolve(base: initial, local: deleted, remote: missing) else {
            Issue.record("Incomplete remote absence must not acknowledge a deletion")
            return
        }
    }

    @Test func recordTransportUsesOnlyEncryptedPayloadAndPreservesIdentity() throws {
        let space = UUID()
        let value = FamilyRecord(spaceID: space, body: .payment(expense(on: card())))
        let zone = CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: space), ownerName: CKCurrentUserDefaultName)
        let record = try FamilyCloudRecordCodec.encode(value, zoneID: zone)
        #expect(record[FamilyCloudRecordCodec.payloadKey] == nil)
        #expect(record.encryptedValues[FamilyCloudRecordCodec.payloadKey] != nil)
        let response = try FamilyCloudRecordCodec.decode(record, spaceID: space, zoneID: zone)
        #expect(response.value == value)
        let rebuilt = try FamilyCloudRecordCodec.encode(value, zoneID: zone, systemFields: response.systemFields)
        #expect(rebuilt.recordID == record.recordID)
        let wrongZone = CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: UUID()), ownerName: CKCurrentUserDefaultName)
        #expect(throws: FamilyCloudRecordCodec.MappingError.wrongZone) {
            try FamilyCloudRecordCodec.encode(value, zoneID: wrongZone)
        }
    }

    @Test func planGuardIsRequiredAndEncryptedWithoutChangingFinancialValue() throws {
        let space = UUID()
        let value = FamilyRecord(spaceID: space, body: .plan(
            MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: .current).plan))
        let zone = CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: space), ownerName: CKCurrentUserDefaultName)
        #expect(throws: FamilyCloudRecordCodec.MappingError.invalidLedgerHead) {
            try FamilyCloudRecordCodec.encode(value, zoneID: zone)
        }
        let head = UUID()
        let record = try FamilyCloudRecordCodec.encode(value, zoneID: zone, ledgerHead: head)
        #expect(record[FamilyCloudRecordCodec.ledgerHeadKey] == nil)
        #expect(record.encryptedValues[FamilyCloudRecordCodec.ledgerHeadKey] as? String == head.uuidString.lowercased())
        let decoded = try FamilyCloudRecordCodec.decode(record, spaceID: space, zoneID: zone)
        #expect(decoded.value == value)
        #expect(decoded.ledgerHead == head)
        let nextHead = UUID()
        let rebuilt = try FamilyCloudRecordCodec.encode(value, zoneID: zone,
            systemFields: decoded.systemFields, ledgerHead: nextHead)
        #expect(rebuilt.recordID == record.recordID)
        #expect(try FamilyCloudRecordCodec.decode(rebuilt, spaceID: space, zoneID: zone).ledgerHead == nextHead)
        record.encryptedValues[FamilyCloudRecordCodec.ledgerHeadKey] = nil
        #expect(throws: FamilyCloudRecordCodec.MappingError.invalidLedgerHead) {
            try FamilyCloudRecordCodec.decode(record, spaceID: space, zoneID: zone)
        }
    }

}
