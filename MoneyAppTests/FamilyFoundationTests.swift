import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilyFoundationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func testRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "KoppiFamilyTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func stableNamespacesSeparateAccountsAndSpaces() throws {
        let id = UUID()
        let a = try FamilySpaceScope(spaceID: id, accountIdentifier: "../account/A")
        let again = try FamilySpaceScope(spaceID: id, accountIdentifier: "../account/A")
        let b = try FamilySpaceScope(spaceID: id, accountIdentifier: "../account/B")
        let other = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "../account/A")
        let root = testRoot()
        #expect(a == again)
        #expect(a.ledgerDirectory(in: root) == again.ledgerDirectory(in: root))
        #expect(a.ledgerDirectory(in: root) != b.ledgerDirectory(in: root))
        #expect(a.ledgerDirectory(in: root) != other.ledgerDirectory(in: root))
        #expect(a.ledgerDirectory(in: root).deletingLastPathComponent().deletingLastPathComponent() == root)
        #expect(throws: FamilySpaceScope.ScopeError.missingAccountIdentity) {
            try FamilySpaceScope(spaceID: id, accountIdentifier: " ")
        }
    }

    @Test func explicitEmptyCreationAndStaleRevisions() async throws {
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let disk = FamilyLedgerStorage(scope: scope, root: root)
        await #expect(throws: FamilyLedgerStorage.StorageError.notFound) {
            try await disk.openExisting()
        }
        let first = try await disk.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        #expect(first.snapshot.cards.isEmpty)
        #expect(first.snapshot.payments.isEmpty)
        await #expect(throws: FamilyLedgerStorage.StorageError.alreadyExists) {
            try await disk.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        }
        let committed = try await disk.commit(first.snapshot, expecting: first.revision)
        #expect(first.revision != committed.revision)
        await #expect(throws: FamilyLedgerStorage.StorageError.staleRevision) {
            try await disk.commit(first.snapshot, expecting: first.revision)
        }
        var withDeletion = committed.snapshot
        withDeletion.deletedPaymentIDs.append(UUID())
        let deleted = try await disk.commit(withDeletion, expecting: committed.revision)
        let droppingDeletion = committed.snapshot
        await #expect(throws: FamilyLedgerStorage.StorageError.invalidSnapshot) {
            try await disk.commit(droppingDeletion, expecting: deleted.revision)
        }
        await disk.close()
        await #expect(throws: FamilyLedgerStorage.StorageError.closed) {
            try await disk.commit(deleted.snapshot, expecting: deleted.revision)
        }
    }

    @Test func sameSpaceIDOnDifferentAccountsDoesNotShareDiskOrRevision() async throws {
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let a = try FamilySpaceScope(spaceID: id, accountIdentifier: "owner")
        let b = try FamilySpaceScope(spaceID: id, accountIdentifier: "participant")
        let left = FamilyLedgerStorage(scope: a, root: root)
        let right = FamilyLedgerStorage(scope: b, root: root)
        let original = try await left.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        await #expect(throws: FamilyLedgerStorage.StorageError.notFound) {
            try await right.openExisting()
        }
        _ = try await right.createEmpty(currencyCode: "EUR", now: now, calendar: .current)
        await #expect(throws: FamilyLedgerStorage.StorageError.staleRevision) {
            try await right.commit(original.snapshot, expecting: original.revision)
        }
        let reopened = try await right.openExisting()
        #expect(reopened.snapshot.plan.currencyCode == "EUR")
        let source = try await left.openExisting()
        #expect(source.snapshot.plan.currencyCode == "USD")
    }

    @Test func corruptLedgerIsNotRecreated() async throws {
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let directory = scope.ledgerDirectory(in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: directory.appending(path: "money.json"))
        let disk = FamilyLedgerStorage(scope: scope, root: root)
        await #expect(throws: FamilyLedgerStorage.StorageError.recoveryRequired) {
            try await disk.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path())
        #expect(names.contains { $0.hasPrefix("money-damaged-") })
        #expect(!names.contains("money.json"))
    }

    @Test func mergePreservesIndependentChangesAndDetectsConflict() {
        typealias State = FamilyRecordState<Int>
        #expect(FamilyRecordMerge.resolve(base: State.live(100), local: .live(120), remote: .live(100)) == .resolved(.live(120)))
        #expect(FamilyRecordMerge.resolve(base: State.absent, local: .live(100), remote: .absent) == .resolved(.live(100)))
        #expect(FamilyRecordMerge.resolve(base: State.live(100), local: .live(110), remote: .live(120)) == .conflict(local: .live(110), remote: .live(120)))
        #expect(FamilyRecordMerge.resolve(base: State.live(100), local: .tombstone, remote: .live(100)) == .resolved(.tombstone))
        #expect(FamilyRecordMerge.resolve(base: State.live(100), local: .tombstone, remote: .live(120)) == .conflict(local: .tombstone, remote: .live(120)))
        #expect(FamilyRecordMerge.resolve(base: State.tombstone, local: .live(100), remote: .tombstone) == .conflict(local: .live(100), remote: .tombstone))
        #expect(FamilyRecordMerge.resolve(base: State.live(100), local: .absent, remote: .live(100)) == .conflict(local: .absent, remote: .live(100)))
    }
}
