import Foundation
import Testing
@testable import MoneyApp

/// Losing someone's money records is the one failure there is no recovering from.
/// A file that is there and cannot be read must never be mistaken for a first run.
@MainActor
struct PersistenceSafetyTests {
    @Test("First launch has no invented financial records; sample fixtures are explicit")
    func initialLedgerIsEmpty() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let ledger = MoneyStore.initialEmptyLedger(now: now, calendar: calendar)
        #expect(ledger.cards.isEmpty)
        #expect(ledger.payments.isEmpty)
        #expect(ledger.bills.isEmpty)
        #expect(ledger.checkItems.isEmpty)
        #expect(ledger.debts.isEmpty)
        #expect(ledger.things.isEmpty)
        #expect(ledger.defaultCardID == nil)
        #expect(ledger.plan.limit.minorUnits == 0)
        let sample = MoneyStore.initialEmptyLedger(now: now, calendar: calendar, debugSample: true)
        #expect(!sample.cards.isEmpty)
        #expect(!sample.payments.isEmpty)
    }

    @Test("A conflicting receipt restore never overwrites the old bytes before ledger commit", arguments: [false, true])
    func restoreReceiptCollision(failCommit: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let source = folder.appending(path: "source")
        let destination = folder.appending(path: "destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var prior = sampleSnapshot()
        let filename = "\(UUID().uuidString).jpg"
        prior.payments[0].attachmentFilename = filename
        var incoming = prior
        incoming.payments[0].note = "Restored receipt"
        let oldBytes = Data([1, 2, 3])
        let incomingBytes = Data([4, 5, 6])
        try oldBytes.write(to: destination.appending(path: filename))
        try incomingBytes.write(to: source.appending(path: filename))
        let archive = try LocalBackupService.createArchive(from: incoming, attachmentFolder: source)
        let preview = try LocalBackupService.inspect(archive)
        let writer = SnapshotWriter(save: { snapshot in
            // Inspect the on-disk state at the exact boundary before ledger replacement.
            #expect(try Data(contentsOf: destination.appending(path: filename)) == oldBytes)
            let staged = try #require(snapshot.payments.first?.attachmentFilename)
            #expect(staged != filename)
            #expect(try Data(contentsOf: destination.appending(path: staged)) == incomingBytes)
            if failCommit { throw CocoaError(.fileWriteNoPermission) }
        })
        let store = MoneyStore(snapshot: prior, writer: writer, receiptDirectory: destination)
        if failCommit {
            #expect(throws: CocoaError.self) { try store.restoreFromBackup(preview) }
            #expect(store.payments.first?.attachmentFilename == filename)
            #expect(AttachmentStore.loadData(filename: filename, in: destination) == oldBytes)
            #expect(AttachmentStore.listFilenames(in: destination) == [filename])
        } else {
            try store.restoreFromBackup(preview)
            let restored = try #require(store.payments.first?.attachmentFilename)
            #expect(restored != filename)
            #expect(AttachmentStore.loadData(filename: restored, in: destination) == incomingBytes)
            #expect(AttachmentStore.listFilenames(in: destination) == [restored])
        }
    }

    @Test("Receipt cleanup retains the actual recovery generation until it advances")
    func recoveryGenerationRetainsReceipts() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let receipts = folder.appending(path: "receipts")
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let filename = "\(UUID().uuidString).jpg"
        let orphan = "\(UUID().uuidString).jpg"
        let bytes = Data([1, 2, 3])
        try bytes.write(to: receipts.appending(path: filename))
        try bytes.write(to: receipts.appending(path: orphan))
        var prior = sampleSnapshot()
        prior.payments[0].attachmentFilename = filename
        try prior.save(in: folder)
        guard case .loaded = MoneySnapshot.load(from: folder) else {
            Issue.record("Expected a valid recovery generation")
            return
        }
        #expect(MoneySnapshot.recoveryAttachmentReferences(in: folder) == Set([filename]))

        var next = prior
        next.payments[0].attachmentFilename = nil
        try next.save(in: folder)
        let writer = SnapshotWriter(save: { try $0.save(in: folder) })
        let store = MoneyStore(snapshot: next, writer: writer, receiptDirectory: receipts,
                               recoverySnapshotDirectory: folder)
        store.deleteAttachmentsPreservingRecovery([filename])
        store.pruneOrphanedAttachments()
        #expect(AttachmentStore.loadData(filename: filename, in: receipts) == bytes)
        #expect(AttachmentStore.loadData(filename: orphan, in: receipts) == nil)

        let backup = folder.appending(path: "money-backup.json")
        try Data([0]).write(to: backup, options: .atomic)
        #expect(MoneySnapshot.recoveryAttachmentReferences(in: folder) == nil)
        store.pruneOrphanedAttachments()
        #expect(AttachmentStore.loadData(filename: filename, in: receipts) == bytes)

        guard case .loaded = MoneySnapshot.load(from: folder) else {
            Issue.record("Expected recovery copy refresh")
            return
        }
        #expect(MoneySnapshot.recoveryAttachmentReferences(in: folder) == Set<String>())
        store.pruneOrphanedAttachments()
        #expect(AttachmentStore.loadData(filename: filename, in: receipts) == nil)
    }

    @Test func reviewedCaughtItemCommitsInboxAndLedgerTogether() throws {
        var seed = sampleSnapshot()
        let account = try #require(seed.cards.first)
        let item = CheckItem(amount: Money(minorUnits: 123, currencyCode: account.currencyCode),
                             merchant: "Captured", source: .bankAlert, suggestedCategory: .groceries,
                             suggestedCardID: account.id, date: .now)
        seed.checkItems.append(item)
        var edited = item.asPayment
        edited.note = "Reviewed"
        let failing = MoneyStore(snapshot: seed, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let before = failing.snapshot
        #expect(!failing.saveReviewedPayment(edited, original: item.asPayment, ledgerGeneration: failing.ledgerGeneration))
        #expect(failing.payments == before.payments)
        #expect(failing.checkItems == before.checkItems)
        #expect(failing.lastChange == nil)

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "captured.json")
        let store = MoneyStore(snapshot: seed, writer: SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        }))
        #expect(store.saveReviewedPayment(edited, original: item.asPayment, ledgerGeneration: store.ledgerGeneration))
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(!disk.checkItems.contains(where: { $0.id == item.id }))
        #expect(disk.payments.contains(where: { $0.id == item.id && $0.note == "Reviewed" }))
    }

    @Test func failedUndoRetainsItsActionAndFinancialState() throws {
        let seed = sampleSnapshot()
        let payment = try #require(seed.payments.first)
        let writer = SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) })
        let store = MoneyStore(snapshot: seed, writer: writer)
        let saved = UndoableChange.saved(payment)
        store.offerUndo(saved)
        let prior = store.snapshot
        store.undoLastChange()
        #expect(store.payments == prior.payments)
        #expect(store.lastChange == saved)
        #expect(store.saveError != nil)

        var deletedSeed = seed
        deletedSeed.payments.removeAll { $0.id == payment.id }
        let deletedStore = MoneyStore(snapshot: deletedSeed, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let deleted = UndoableChange.deleted(payment, billPaidOn: nil, place: .init(of: payment.id, in: seed.payments))
        deletedStore.offerUndo(deleted)
        let deletedPrior = deletedStore.snapshot
        deletedStore.undoLastChange()
        #expect(deletedStore.payments == deletedPrior.payments)
        #expect(deletedStore.lastChange == deleted)
        #expect(deletedStore.saveError != nil)
    }

    @Test func failedMarkPaidLeavesObligationAndLedgerIntact() throws {
        var seed = sampleSnapshot()
        let account = try #require(seed.cards.first)
        let now = Date.now
        let bill = Bill(name: "Fixture", amount: Money(minorUnits: 123, currencyCode: account.currencyCode),
                        dueDate: now, repeats: .monthly)
        seed.bills.append(bill)
        let store = MoneyStore(snapshot: seed, now: now, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let before = store.snapshot
        #expect(!store.markPaid(bill, from: account.id))
        #expect(store.payments == before.payments)
        #expect(store.bills == before.bills)
        #expect(store.lastChange == nil)
        #expect(store.saveError != nil)
    }

    @Test func immediateApplePayRejectsConfirmationAfterLedgerReplacement() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: SnapshotWriter(save: { _ in }))
        let account = try #require(store.cards.first)
        let amount = Money(minorUnits: 123, currencyCode: account.currencyCode)
        let proposal = try #require(store.proposeApplePayCapture(amount: amount, merchant: "Stale fixture", at: store.now))
        #expect(proposal.canConfirmImmediately)
        store.loadSample()
        if !store.cards.contains(where: { $0.id == account.id }) { store.cards.append(account) }
        let before = store.payments
        #expect(store.commitImmediateApplePay(proposal: proposal) == .ineligible)
        #expect(store.payments == before)
    }

    @Test func immediateApplePayRechecksInterveningBankAlert() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: SnapshotWriter(save: { _ in }))
        let account = try #require(store.cards.first)
        let amount = Money(minorUnits: 123, currencyCode: account.currencyCode)
        let proposal = try #require(store.proposeApplePayCapture(amount: amount, merchant: "Race fixture", at: store.now))
        #expect(proposal.canConfirmImmediately)
        #expect(store.catchPayment(amount: amount, merchant: "Race fixture", source: .bankAlert, at: proposal.captureDate, persistImmediately: false))
        let prior = store.payments
        let inbox = store.checkItems
        #expect(store.commitImmediateApplePay(proposal: proposal) == .ineligible)
        #expect(store.payments == prior)
        #expect(store.checkItems == inbox)
    }

    @Test func reviewedVoiceRejectsReplacedLedger() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: nil)
        let generation = store.ledgerGeneration
        store.loadSample()
        let account = try #require(store.activeCards.first)
        let items = try #require(SpokenPaymentParser.review("Coffee 1", fractionDigits: CurrencyInfo.fractionDigits(for: account.currencyCode)))
        #expect(!items.isEmpty)
        let prior = store.payments
        #expect(!store.saveReviewedSpoken(items, cardID: account.id, reviewedCurrency: account.currencyCode, ledgerGeneration: generation))
        #expect(store.payments == prior)
    }

    @Test func reviewedPaymentRequiresDurableWriteAndRollsBackFailure() throws {
        let seed = sampleSnapshot()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "reviewed-payment.json")
        let store = MoneyStore(snapshot: seed, writer: SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        }))
        let account = try #require(store.cards.first)
        let payment = Payment(amount: Money(minorUnits: 123, currencyCode: account.currencyCode),
                              category: .groceries, cardID: account.id, date: store.now)
        #expect(store.saveReviewedPayment(payment, original: nil, ledgerGeneration: store.ledgerGeneration))
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let saved = try #require(disk.payments.first(where: { $0.id == payment.id }))
        #expect(!store.saveReviewedPayment(payment, original: nil, ledgerGeneration: store.ledgerGeneration))

        let failing = MoneyStore(snapshot: disk, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let original = try #require(failing.payments.first(where: { $0.id == saved.id }))
        var edited = original
        edited.note = "Unsaved edit"
        let prior = failing.snapshot
        #expect(!failing.saveReviewedPayment(edited, original: original, ledgerGeneration: failing.ledgerGeneration))
        #expect(failing.payments == prior.payments)
        #expect(failing.plan.limit == prior.plan.limit)
        #expect(failing.bills == prior.bills)
        #expect(failing.saveError != nil)
        let added = Payment(amount: payment.amount, category: .groceries, cardID: account.id, date: failing.now)
        #expect(!failing.saveReviewedPayment(added, original: nil, ledgerGeneration: failing.ledgerGeneration))
        #expect(failing.payments == prior.payments)
    }

    @Test func reviewedPaymentRejectsStaleEditsAndReplacedLedger() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: nil)
        let generation = store.ledgerGeneration
        let original = try #require(store.payments.first)
        var updated = original
        updated.note = "Newer edit"
        #expect(store.saveReviewedPayment(updated, original: original, ledgerGeneration: generation))
        var stale = original
        stale.note = "Stale edit"
        #expect(!store.saveReviewedPayment(stale, original: original, ledgerGeneration: generation))
        let saved = try #require(store.payments.first(where: { $0.id == original.id }))
        #expect(saved.note == updated.note)
        store.delete(saved)
        #expect(!store.saveReviewedPayment(stale, original: saved, ledgerGeneration: generation))
        store.loadSample()
        #expect(store.ledgerGeneration != generation)
        let before = store.payments
        let account = try #require(store.cards.first)
        let new = Payment(amount: Money(minorUnits: 123, currencyCode: account.currencyCode),
                          category: .groceries, cardID: account.id, date: store.now)
        #expect(!store.saveReviewedPayment(new, original: nil, ledgerGeneration: generation))
        #expect(store.payments == before)
    }

    @Test func reviewedCaughtItemRequiresCurrentSourceAndAllowsFixing() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: nil)
        let account = try #require(store.cards.first)
        #expect(store.catchPayment(amount: Money(minorUnits: 123, currencyCode: account.currencyCode), merchant: "Fixture"))
        let item = try #require(store.checkItems.first)
        let original = item.asPayment
        var edited = original
        edited.note = "Reviewed"
        #expect(store.saveReviewedPayment(edited, original: original, ledgerGeneration: store.ledgerGeneration))
        #expect(store.payments.contains(where: { $0.id == item.id && $0.note == "Reviewed" }))
        #expect(!store.checkItems.contains(where: { $0.id == item.id }))
        #expect(!store.saveReviewedPayment(edited, original: original, ledgerGeneration: store.ledgerGeneration))
    }

    @Test func immediateApplePayFreezesPlanCurrencyAndRejectsReplay() throws {
        var seed = sampleSnapshot()
        let account = Card(name: "Euro fixture", currencyCode: "EUR", tint: .violet, openingBalance: 100000)
        seed.cards.append(account)
        let store = MoneyStore(snapshot: seed, writer: SnapshotWriter(save: { _ in }))
        store.rates = RateTable(base: "GBP", rates: ["EUR": 2], updatedAt: store.now)
        let amount = Money(minorUnits: 1000, currencyCode: "EUR")
        let proposal = try #require(store.proposeApplePayCapture(amount: amount, merchant: "FX fixture", at: store.now))
        guard case .committed(let id) = store.commitImmediateApplePay(proposal: proposal) else {
            Issue.record("Expected immediate Apple Pay commit")
            return
        }
        let payment = try #require(store.payments.first(where: { $0.id == id }))
        #expect(payment.amount == amount)
        #expect(payment.planAmount == Money(minorUnits: 500, currencyCode: "GBP"))
        #expect(payment.planRate == Decimal(string: "0.5"))
        guard case .alreadyRecorded = store.commitImmediateApplePay(proposal: proposal) else {
            Issue.record("Expected replay to be ignored")
            return
        }
        #expect(store.payments.filter { $0.id == id }.count == 1)
    }

    @Test("Owned asset saves acknowledge durable success and roll back failed additions and edits")
    func ownedAssetDurableSave() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "owned-asset.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let asset = OwnedThing(name: "Asset fixture", value: Money(minorUnits: 123, currencyCode: store.currencyCode))
        #expect(store.upsertThing(asset))
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(disk.things.contains(asset))

        let failingWriter = SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) })
        let failingStore = MoneyStore(snapshot: disk, writer: failingWriter)
        let prior = failingStore.things
        let priorLimit = failingStore.plan.limit
        let priorBills = failingStore.bills.map(\.id)
        var edited = asset
        edited.name = "Unsaved edit"
        #expect(!failingStore.upsertThing(edited))
        #expect(failingStore.things == prior)
        let added = OwnedThing(name: "Unsaved addition", value: asset.value)
        #expect(!failingStore.upsertThing(added))
        #expect(failingStore.things == prior)
        #expect(failingStore.plan.limit == priorLimit)
        #expect(failingStore.bills.map(\.id) == priorBills)
        #expect(failingStore.saveError != nil)
    }

    @Test("Asset reordering validates identity and rolls back failed writes")
    func assetReorderRollback() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "asset-order.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let first = OwnedThing(name: "First", value: Money(minorUnits: 100, currencyCode: store.currencyCode))
        let second = OwnedThing(name: "Second", value: first.value)
        #expect(store.upsertThing(first))
        #expect(store.upsertThing(second))
        let original = store.things
        let reversed = Array(original.map(\.id).reversed())
        #expect(!store.reorderThings(Array(reversed.dropLast())))
        #expect(!store.reorderThings(Array(repeating: first.id, count: original.count)))
        #expect(store.things == original)
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let failing = MoneyStore(snapshot: disk, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        #expect(!failing.reorderThings(reversed))
        #expect(failing.things == original)
        #expect(failing.saveError != nil)
        #expect(store.reorderThings(reversed))
        let saved = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(saved.things.map(\.id) == reversed)
        #expect(Set(saved.things) == Set(original))
    }

    @Test("Asset deletion is durable and failed deletion retains the original asset")
    func assetDeletionRollback() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "asset-deletion.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let asset = OwnedThing(name: "Asset", value: Money(minorUnits: 500, currencyCode: store.currencyCode))
        #expect(store.upsertThing(asset))
        let snapshot = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let failingStore = MoneyStore(snapshot: snapshot, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let prior = failingStore.things
        #expect(!failingStore.deleteThing(asset))
        #expect(failingStore.things == prior)
        #expect(failingStore.saveError != nil)
        #expect(store.deleteThing(asset))
        #expect(!store.deleteThing(asset))
        let saved = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(!saved.things.contains { $0.id == asset.id })
    }

    @Test("Debt creation, edits, settlement, reopening and deletion are durable")
    func durableDebtLifecycle() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "debts.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let debt = Debt(person: "Person", amount: Money(minorUnits: 100, currencyCode: store.currencyCode), direction: .iOwe)
        #expect(store.upsertDebt(debt))
        #expect(store.settle(debt))
        #expect(!store.settle(debt))
        var edited = debt
        edited.note = "Updated"
        #expect(store.upsertDebt(edited))
        let saved = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let settled = try #require(saved.debts.first { $0.id == debt.id })
        #expect(!settled.isOpen)
        #expect(settled.note == "Updated")
        #expect(store.reopen(settled))
        #expect(!store.reopen(settled))
        #expect(store.deleteDebt(debt))
        #expect(!store.deleteDebt(debt))
        let final = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(!final.debts.contains { $0.id == debt.id })
    }

    @Test("Failed debt mutations preserve open and settled records")
    func debtMutationRollback() throws {
        let seed = MoneyStore(snapshot: sampleSnapshot(), writer: nil)
        let open = Debt(person: "Open", amount: Money(minorUnits: 100, currencyCode: seed.currencyCode), direction: .iOwe)
        let settled = Debt(person: "Settled", amount: open.amount, direction: .owedToMe, settledOn: .now)
        #expect(seed.upsertDebt(open))
        #expect(seed.upsertDebt(settled))
        let store = MoneyStore(snapshot: seed.snapshot, writer: SnapshotWriter(save: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        let prior = store.debts
        let limit = store.plan.limit
        let bills = store.bills.map(\.id)
        var edited = open
        edited.note = "Failed edit"
        #expect(!store.upsertDebt(edited))
        #expect(!store.upsertDebt(Debt(person: "New", amount: open.amount, direction: .iOwe)))
        #expect(!store.settle(open))
        #expect(!store.reopen(settled))
        #expect(!store.deleteDebt(open))
        #expect(store.debts == prior)
        #expect(store.plan.limit == limit)
        #expect(store.bills.map(\.id) == bills)
        #expect(store.saveError != nil)
    }

    @Test("Failed durable import leaves no partially added payments")
    func importRollback() throws {
        let snapshot = sampleSnapshot()
        let writer = SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) })
        let store = MoneyStore(snapshot: snapshot, writer: writer)
        let card = try #require(store.defaultCard)
        let first = ImportedRow(date: store.now, minorUnits: 123, isMoneyIn: false, note: "Import rollback fixture", category: .other)
        let second = ImportedRow(date: store.now, minorUnits: 123, isMoneyIn: false, note: "Import rollback fixture", category: .other)
        #expect(store.importPayments([first, second], into: card.id) == 0)
        #expect(store.payments.map(\.id) == snapshot.payments.map(\.id))
        #expect(store.saveError != nil)
    }

    @Test("Reviewed voice save cannot stamp another currency on its amounts")
    func voiceReviewCurrencyMismatch() throws {
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: nil)
        let card = try #require(store.defaultCard)
        let items = try #require(SpokenPaymentParser.review("coffee 5 and Netflix 11 every month", fractionDigits: 2))
        let prior = store.snapshot
        #expect(!store.saveReviewedSpoken(items, cardID: card.id, reviewedCurrency: "USD"))
        #expect(store.payments.map(\.id) == prior.payments.map(\.id))
        #expect(store.bills.map(\.id) == prior.bills.map(\.id))
        #expect(!store.saveReviewedSpoken(items, cardID: UUID(), reviewedCurrency: card.currencyCode))
    }

    @Test("A failed reviewed voice batch rolls back payments and recurring bills")
    func voiceReviewWriteRollback() throws {
        let writer = SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let card = try #require(store.defaultCard)
        let prior = store.snapshot
        let items = try #require(SpokenPaymentParser.review("coffee 5 and Netflix 11 every month", fractionDigits: 2))
        #expect(!store.saveReviewedSpoken(items, cardID: card.id, reviewedCurrency: card.currencyCode))
        #expect(store.payments.map(\.id) == prior.payments.map(\.id))
        #expect(store.bills.map(\.id) == prior.bills.map(\.id))
        #expect(store.plan.limit == prior.plan.limit)
        #expect(store.saveError != nil)
    }

    @Test("Natural voice saves exactly the reviewed transactions to disk in EN, RU and KK",
          arguments: ["en", "ru", "kk"])
    func naturalVoiceDurableLedger(language: String) throws {
        let transcript: String
        let expectedNotes: [String]
        let expectedAmounts: [Int]
        switch language {
        case "ru":
            transcript = "кофе пять такси двадцать один Netflix десять"
            expectedNotes = ["Кофе", "Такси", "Netflix"]
            expectedAmounts = [500, 2100, 1000]
        case "kk":
            transcript = "кофе бес такси жиырма бір Netflix он"
            expectedNotes = ["Кофе", "Такси", "Netflix"]
            expectedAmounts = [500, 2100, 1000]
        default:
            transcript = "Coffee five point zero five taxi ten Netflix eleven"
            expectedNotes = ["Coffee", "Taxi", "Netflix"]
            expectedAmounts = [505, 1000, 1100]
        }

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "natural-voice.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let prior = sampleSnapshot()
        let store = MoneyStore(snapshot: prior, writer: writer)
        let card = try #require(store.defaultCard)
        let items = try #require(SpokenPaymentParser.reviewCapture(
            transcript, fractionDigits: CurrencyInfo.fractionDigits(for: card.currencyCode), language: language))
        #expect(items.count == expectedNotes.count)
        #expect(items.map(\.note) == expectedNotes)
        #expect(items.map(\.minorUnits) == expectedAmounts)
        try #require(store.saveReviewedSpoken(items, cardID: card.id, reviewedCurrency: card.currencyCode))

        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let added = Array(disk.payments.dropFirst(prior.payments.count))
        #expect(disk.payments.count == prior.payments.count + expectedNotes.count)
        #expect(Array(disk.payments.prefix(prior.payments.count)).map(\.id) == prior.payments.map(\.id))
        #expect(added.map(\.note) == expectedNotes)
        #expect(added.map(\.amount.minorUnits) == expectedAmounts)
        #expect(added.allSatisfy { $0.cardID == card.id && $0.amount.currencyCode == card.currencyCode && $0.kind == .moneyOut })
        #expect(Set(added.map(\.id)).count == expectedNotes.count)
        #expect(disk.bills.isEmpty)
        #expect(store.payments.map(\.id) == disk.payments.map(\.id))
        #expect(store.payments.map(\.note) == disk.payments.map(\.note))
        #expect(store.payments.map(\.amount.minorUnits) == disk.payments.map(\.amount.minorUnits))

        let reopened = MoneyStore(snapshot: disk, writer: nil)
        let restored = Array(reopened.payments.dropFirst(prior.payments.count))
        #expect(restored.map(\.id) == added.map(\.id))
        #expect(restored.map(\.note) == expectedNotes)
        #expect(restored.map(\.amount.minorUnits) == expectedAmounts)
    }

    @Test("Reviewed voice success follows the durable write of the whole batch")
    func voiceReviewDurableSuccess() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "voice.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        })
        let store = MoneyStore(snapshot: sampleSnapshot(), writer: writer)
        let card = try #require(store.defaultCard)
        let count = store.payments.count
        let items = try #require(SpokenPaymentParser.review("coffee 5 and Netflix 11 every month", fractionDigits: 2))
        #expect(store.saveReviewedSpoken(items, cardID: card.id, reviewedCurrency: card.currencyCode))
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        let added = Array(disk.payments.dropFirst(count))
        #expect(added.map(\.amount.minorUnits) == [500, 1100])
        #expect(added.allSatisfy { $0.cardID == card.id && $0.amount.currencyCode == card.currencyCode })
        #expect(disk.bills.contains { $0.name == "Netflix" && $0.amount.minorUnits == 1100 })
        #expect(disk.payments.map(\.id) == store.payments.map(\.id))
    }

    let calendar = Calendar(identifier: .gregorian)

    func cleanDirectory() {
        for url in [MoneySnapshot.fileURL, MoneySnapshot.backupURL] {
            try? FileManager.default.removeItem(at: url)
        }
        let damaged = (try? FileManager.default.contentsOfDirectory(at: MoneySnapshot.directory, includingPropertiesForKeys: nil)) ?? []
        for url in damaged where url.lastPathComponent.hasPrefix("money-damaged-") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func sampleSnapshot() -> MoneySnapshot {
        let card = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let start = calendar.startOfDay(for: .now)
        let end = calendar.date(byAdding: .day, value: 30, to: start) ?? start
        return MoneySnapshot(
            cards: [card],
            payments: [Payment(amount: Money(minorUnits: 1_250, currencyCode: "GBP"), category: .eatingOut, cardID: card.id, note: "Lunch")],
            bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "GBP"), start: start, end: end),
            checkItems: []
        )
    }

    @Test("Nothing saved is a first run")
    func noFileIsEmpty() throws {
        cleanDirectory()
        guard case .empty = MoneySnapshot.load() else {
            Issue.record("An empty documents folder should read as a first run")
            return
        }
    }

    @Test("A good file opens and is backed up")
    func goodFileLoads() throws {
        cleanDirectory()
        try sampleSnapshot().save()
        guard case .loaded(let snapshot) = MoneySnapshot.load() else {
            Issue.record("A file we just wrote should open")
            return
        }
        #expect(snapshot.payments.count == 1)
        #expect(FileManager.default.fileExists(atPath: MoneySnapshot.backupURL.path()))
        cleanDirectory()
    }

    @Test("An unreadable file is never read as empty, and is kept")
    func damagedFileIsKept() throws {
        cleanDirectory()
        try Data("{ not json at all".utf8).write(to: MoneySnapshot.fileURL)

        guard case .damaged(_, let keptAs) = MoneySnapshot.load() else {
            Issue.record("A file that cannot be decoded must report damage, not emptiness")
            return
        }
        let name = try #require(keptAs)
        #expect(FileManager.default.fileExists(atPath: MoneySnapshot.directory.appending(path: name).path()))
        // And the unreadable original is out of the way, so the next save can't
        // quietly write over it.
        #expect(FileManager.default.fileExists(atPath: MoneySnapshot.fileURL.path()) == false)
        cleanDirectory()
    }

    @Test("Yesterday's backup is used when today's file is damaged")
    func backupRecovers() throws {
        cleanDirectory()
        try sampleSnapshot().save()
        _ = MoneySnapshot.load() // writes the backup
        try Data("{".utf8).write(to: MoneySnapshot.fileURL)

        guard case .loaded(let snapshot) = MoneySnapshot.load() else {
            Issue.record("A good backup should be used when the main file is damaged")
            return
        }
        #expect(snapshot.payments.count == 1)
        cleanDirectory()
    }

    @Test("Truncating the file at any point never reads as a first run")
    func truncationIsNeverEmptiness() throws {
        cleanDirectory()
        try sampleSnapshot().save()
        let good = try Data(contentsOf: MoneySnapshot.fileURL)
        try? FileManager.default.removeItem(at: MoneySnapshot.backupURL)

        for cut in stride(from: 1, to: good.count, by: max(1, good.count / 25)) {
            try Data(good.prefix(cut)).write(to: MoneySnapshot.fileURL)
            if case .empty = MoneySnapshot.load() {
                Issue.record("A file truncated to \(cut) bytes read as a first run")
            }
            try? FileManager.default.removeItem(at: MoneySnapshot.backupURL)
        }
        cleanDirectory()
    }

    @Test("Deleting everything leaves nothing, not the sample month")
    func deleteAllIsEmpty() throws {
        cleanDirectory()
        let store = MoneyStore(snapshot: sampleSnapshot(), now: .now, calendar: calendar)
        try store.deleteAll()

        #expect(store.payments.isEmpty)
        #expect(store.cards.isEmpty)
        #expect(store.bills.isEmpty)
        #expect(store.plan.limit.minorUnits == 0)
        cleanDirectory()
    }

    @Test("Files saved before cycles existed still open")
    func oldFilesStillOpen() throws {
        let json = """
        {"cards":[{"id":"\(UUID().uuidString)","name":"Everyday","currencyCode":"GBP","tint":"violet","openingBalance":100000}],
         "payments":[],"bills":[],
         "plan":{"limit":{"minorUnits":100000,"currencyCode":"GBP"},"start":0,"end":2592000,"categoryLimits":[]},
         "checkItems":[]}
        """
        let snapshot = try JSONDecoder().decode(MoneySnapshot.self, from: Data(json.utf8))
        #expect(snapshot.cards[0].isSpendable, "A card saved before spendable existed was lived on")
        #expect(snapshot.plan.rhythm == nil)
        #expect(snapshot.plan.cycleOpeningCash == nil)
        #expect(snapshot.archivedCycles.isEmpty)
    }
}

/// A file written by a newer build decodes what an older build knows, drops what
/// it doesn't, and writes the shorter version back. That turns "update the app"
/// into "your history is gone", so the older build has to recognise it and stop.
@MainActor
struct SchemaVersionTests {
    let calendar = Calendar(identifier: .gregorian)

    func cleanDirectory() {
        for url in [MoneySnapshot.fileURL, MoneySnapshot.backupURL] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    @Test("A file from a newer build is refused, not read and rewritten")
    func newerFileIsRefused() throws {
        cleanDirectory()
        let json = """
        {"version":\(MoneySnapshot.currentVersion + 1),
         "cards":[],"payments":[],"bills":[],
         "plan":{"limit":{"minorUnits":100000,"currencyCode":"GBP"},"start":0,"end":2592000,"categoryLimits":[]},
         "checkItems":[]}
        """
        try Data(json.utf8).write(to: MoneySnapshot.fileURL)

        guard case .tooNew(let version) = MoneySnapshot.load() else {
            Issue.record("A newer file must be recognised rather than decoded")
            return
        }
        #expect(version == MoneySnapshot.currentVersion + 1)
        // And it is still exactly where it was.
        #expect(FileManager.default.fileExists(atPath: MoneySnapshot.fileURL.path()))
        cleanDirectory()
    }

    @Test("A store that refused a newer file writes nothing")
    func blockedStoreDoesNotWrite() throws {
        cleanDirectory()
        let json = """
        {"version":\(MoneySnapshot.currentVersion + 1),
         "cards":[],"payments":[],"bills":[],
         "plan":{"limit":{"minorUnits":100000,"currencyCode":"GBP"},"start":0,"end":2592000,"categoryLimits":[]},
         "checkItems":[]}
        """
        let original = Data(json.utf8)
        try original.write(to: MoneySnapshot.fileURL)

        let store = MoneyStore.launch(now: .now, calendar: calendar)
        #expect(store.isWriteBlocked)
        #expect(store.loadFailure?.needsNewerApp == true)

        store.save()
        let onDisk = try Data(contentsOf: MoneySnapshot.fileURL)
        #expect(onDisk == original, "The newer file was overwritten by a build that couldn't read it")
        cleanDirectory()
    }

    @Test("Our own files carry the current version and round-trip")
    func ownFilesAreVersioned() throws {
        cleanDirectory()
        let start = calendar.startOfDay(for: .now)
        let snapshot = MoneySnapshot(
            cards: [],
            payments: [],
            bills: [],
            plan: SpendingPlan(
                limit: Money(minorUnits: 0, currencyCode: "GBP"),
                start: start,
                end: calendar.date(byAdding: .day, value: 30, to: start) ?? start
            ),
            checkItems: []
        )
        #expect(snapshot.version == MoneySnapshot.currentVersion)
        try snapshot.save()
        guard case .loaded(let reloaded) = MoneySnapshot.load() else {
            Issue.record("Our own file should open")
            return
        }
        #expect(reloaded.version == MoneySnapshot.currentVersion)
        cleanDirectory()
    }
}

@MainActor
struct SnapshotOrderingTests {
    @Test func olderWritesCannotResurrectDeletedData() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "snapshot.json")
        let writer = SnapshotWriter(save: { snapshot in
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        }, remove: {
            try FileManager.default.removeItem(at: file)
        })
        let snapshot = MoneyStore.sampleSnapshot(now: .now, calendar: .current)
        try writer.write(snapshot, sequence: 2)
        let original = try Data(contentsOf: file)
        var stale = snapshot
        stale.payments = []
        try writer.write(stale, sequence: 1)
        #expect(try Data(contentsOf: file) == original)
        try writer.delete(sequence: 3)
        for sequence in 1...3 { try writer.write(stale, sequence: sequence) }
        #expect(!FileManager.default.fileExists(atPath: file.path()))
        try writer.write(snapshot, sequence: 4)
        #expect(FileManager.default.fileExists(atPath: file.path()))
    }
}

@MainActor
struct RecoveryFileTests {
    @Test func damagedRecoveryCopyIsNotFirstRun() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("damaged".utf8).write(to: folder.appending(path: "money.json"))
        if case .damaged = MoneySnapshot.load(from: folder) {} else { Issue.record("Expected damaged data") }
        if case .damaged = MoneySnapshot.load(from: folder) {} else { Issue.record("Recovery copy must prevent first-run") }
    }

    @Test func newerBackupIsNotFirstRun() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{\"version\":999}".utf8).write(to: folder.appending(path: "money-backup.json"))
        if case .tooNew(let version) = MoneySnapshot.load(from: folder) {
            #expect(version == 999)
        } else { Issue.record("Newer backup must be preserved") }
    }
}

@MainActor
struct RefactorRecoveryRegressionTests {
    @Test("A newer backup survives loading an older primary snapshot")
    func newerBackupSurvives() throws {
        let helper = PersistenceSafetyTests()
        helper.cleanDirectory()
        defer { helper.cleanDirectory() }
        var backup = helper.sampleSnapshot()
        backup.version = MoneySnapshot.currentVersion + 1
        let bytes = try JSONEncoder().encode(backup)
        try helper.sampleSnapshot().save()
        try bytes.write(to: MoneySnapshot.backupURL)
        guard case .tooNew(let version) = MoneySnapshot.load() else {
            Issue.record("Newer backup must block older writes")
            return
        }
        #expect(version == backup.version)
        #expect(try Data(contentsOf: MoneySnapshot.backupURL) == bytes)
    }
}


extension PersistenceSafetyTests {
    @Test func invalidEvidenceCannotReplaceReadableLedger() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let seed = sampleSnapshot()
        let payment = try #require(seed.payments.first)
        try seed.save(in: folder)
        let file = folder.appending(path: "money.json")
        let original = try Data(contentsOf: file)

        var replay = seed
        replay.deletedPaymentIDs = [payment.id]
        #expect(!replay.hasConsistentStatementDeletions)
        #expect(throws: CocoaError.self) { try replay.save(in: folder) }
        #expect(try Data(contentsOf: file) == original)

        var invalidSplit = seed
        invalidSplit.payments[0].categoryAllocations = [
            .init(category: payment.category, minorUnits: 1),
            .init(category: .groceries, minorUnits: 1)
        ]
        #expect(!invalidSplit.hasConsistentStatementDeletions)
        #expect(throws: CocoaError.self) { try invalidSplit.save(in: folder) }
        #expect(try Data(contentsOf: file) == original)

        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: file))
        #expect(decoded.payments == seed.payments)
        #expect(decoded.cards == seed.cards)
    }
}


struct BudgetActivationPersistenceTests {
    @Test("Legacy zero balance is not the same as an unconfigured plan")
    func legacyAndExplicitActivation() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        #expect(snapshot.plan.activation == nil)
        #expect(snapshot.budgetActivation == .trackingOnly)
        snapshot.cards = [Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 0)]
        #expect(snapshot.budgetActivation == .active)
        snapshot.version = 30
        let legacy = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(legacy.plan.activation == nil)
        #expect(legacy.budgetActivation == .active)
        snapshot.version = MoneySnapshot.currentVersion
        snapshot.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        let tracking = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(tracking.plan.activation == .trackingOnly)
        #expect(tracking.budgetActivation == .trackingOnly)
        #expect(tracking.cards == snapshot.cards)
        #expect(tracking.payments == snapshot.payments)
        snapshot.plan.activation = .active
        let active = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(active.budgetActivation == .active)
    }

    @Test("An explicit tracking-only plan does not roll or derive an allowance limit")
    func trackingPlanDoesNotRoll() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var plan = SpendingPlan.trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        // A stale placeholder from an earlier day must stay inactive even if it
        // contains data that would otherwise trigger derived-limit computation.
        plan.cycleOpeningCash = 100
        #expect(CycleRoller.roll(plan: plan, bills: [], payments: [], cards: [], now: now, calendar: calendar) == nil)
        #expect(CycleRoller.limit(for: plan, payments: [], cards: []) == nil)
        plan.activation = .active
        #expect(CycleRoller.limit(for: plan, payments: [], cards: [])?.minorUnits == 100)
    }
}

struct TrackingBalanceFoundationTests {
    @Test("Unknown balance survives encoding and differs from confirmed zero")
    func unknownIsNotZero() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let card = Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)
        let restored = try JSONDecoder().decode(Card.self, from: JSONEncoder().encode(card))
        #expect(restored == card)
        #expect(restored.balanceConfidence == .unknown)
        #expect(!restored.hasKnownBalance(at: now))
        #expect(!restored.isSpendable)
        let legacy = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 0)
        let legacyRestored = try JSONDecoder().decode(Card.self, from: JSONEncoder().encode(legacy))
        #expect(legacyRestored.balanceConfidence == nil)
        #expect(legacyRestored.hasKnownBalance(at: now))
        let confirmed = try #require(card.confirmingTrackingBalance(openingOffset: 0, from: now))
        #expect(confirmed.hasKnownBalance(at: now))
        #expect(!confirmed.hasKnownBalance(at: now.addingTimeInterval(-1)))
        #expect(confirmed.id == card.id)
    }

    @Test("Activation retains history and counts today's flows only once")
    func activationKeepsHistory() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let start = calendar.startOfDay(for: now)
        let payday = try #require(calendar.date(byAdding: .day, value: 14, to: start))
        let card = Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)
        var source = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        source.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        source.cards = [card]
        source.defaultCardID = card.id
        source.deletedPaymentIDs = [UUID()]
        source.payments = [
            Payment(amount: Money(minorUnits: 200, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: start.addingTimeInterval(-1)),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 100, currencyCode: "GBP"),
                    category: .income, cardID: card.id, date: start),
            Payment(amount: Money(minorUnits: 50, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: start),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 900, currencyCode: "GBP"),
                    category: .income, cardID: card.id, date: payday)
        ]
        let cash = Money(minorUnits: 500, currencyCode: "GBP")
        let next = try #require(source.preparingBudgetActivation(
            openingCash: cash, payday: payday, rhythm: .monthly, reserve: 25,
            now: now, calendar: calendar))
        #expect(source.plan.activation == .trackingOnly)
        #expect(source.cards == [card])
        #expect(next.cards.first?.id == card.id)
        #expect(next.cards.first?.openingBalance == 700)
        #expect(next.cards.first?.balanceConfidence == .confirmedFrom(start))
        #expect(next.payments == source.payments)
        #expect(next.deletedPaymentIDs == source.deletedPaymentIDs)
        #expect(next.defaultCardID == source.defaultCardID)
        #expect(next.plan.activation == .active)
        #expect(next.plan.cycleOpeningCash == 500)
        #expect(next.plan.limit.minorUnits == 600)
        #expect(next.plan.setAside == 25)
        let cutoff = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        #expect(CycleRoller.spendableCash(at: cutoff, cards: next.cards, payments: next.payments,
                                        currencyCode: "GBP", convert: { _ in nil }) == 550)
        let restored = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(next))
        #expect(restored.cards == next.cards)
        #expect(restored.plan == next.plan)
        #expect(restored.payments == source.payments)
        #expect(next.preparingBudgetActivation(openingCash: cash, payday: payday, rhythm: .monthly,
                                               now: now, calendar: calendar) == nil)
    }

    @Test("Activation rejects ambiguous currency, transfers and overflow")
    func rejectsUnsafeInputs() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let start = calendar.startOfDay(for: now)
        let payday = try #require(calendar.date(byAdding: .day, value: 14, to: start))
        let card = Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)
        var source = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        source.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        source.cards = [card]
        func candidate(_ snapshot: MoneySnapshot, units: Int = 500) -> MoneySnapshot? {
            snapshot.preparingBudgetActivation(openingCash: Money(minorUnits: units, currencyCode: "GBP"),
                                               payday: payday, rhythm: .monthly, now: now, calendar: calendar)
        }
        #expect(candidate(source, units: 0)?.plan.cycleOpeningCash == 0)
        source.payments = [Payment(amount: Money(minorUnits: 100, currencyCode: "USD"),
                                   category: .other, cardID: card.id, date: start)]
        #expect(candidate(source) == nil)
        source.payments = [Payment(kind: .move, amount: Money(minorUnits: 100, currencyCode: "GBP"),
                                   category: .other, cardID: card.id, date: start)]
        #expect(candidate(source) == nil)
        source.payments = [Payment(kind: .moneyIn, amount: Money(minorUnits: Int.max, currencyCode: "GBP"),
                                   category: .income, cardID: card.id, date: start)]
        #expect(candidate(source) == nil)
        source.payments = []
        source.cards.append(Card.trackingAccount(name: "Second", currencyCode: "GBP", tint: .mint))
        #expect(candidate(source) == nil)
    }

    @Test("Unknown accounts cannot supply an active allowance")
    func unknownBlocksClaims() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let card = Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)
        var source = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        source.cards = [card]
        source.plan.activation = .active
        #expect(!source.hasConsistentBalanceConfidence)
        #expect(CycleRoller.limit(for: source.plan, payments: [], cards: [card]) == nil)
        #expect(CycleRoller.roll(plan: source.plan, bills: [], payments: [], cards: [card],
                                now: source.plan.end, calendar: calendar) == nil)
        let data = try JSONEncoder().encode(source)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MoneySnapshot.self, from: data) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prior = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        try prior.save(in: folder)
        let file = folder.appending(path: "money.json")
        let before = try Data(contentsOf: file)
        #expect(throws: CocoaError.self) { try source.save(in: folder) }
        #expect(try Data(contentsOf: file) == before)
        source.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        let tracking = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(source))
        #expect(tracking.cards == [card])
        #expect(tracking.budgetActivation == .trackingOnly)
        source.version = 30
        let older = try JSONEncoder().encode(source)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MoneySnapshot.self, from: older) }
    }
}

@MainActor
struct TrackingReadModelTests {
    private func makeStore() -> MoneyStore {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        snapshot.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        snapshot.cards = [Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)]
        snapshot.defaultCardID = snapshot.cards.first?.id
        return MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
    }

    @Test("Tracking-only account has no authoritative budget or cash")
    func trackingAvailability() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        #expect(store.budgetActivation == .trackingOnly)
        #expect(!store.hasActivatedBudget)
        #expect(store.availableAllowance == nil)
        #expect(store.availableForecast == nil)
        #expect(store.availableSpendableCash == nil)
        #expect(store.availableBalance(of: card) == nil)
        let summaries = store.cardSummaries(locale: Locale(identifier: "en_GB"))
        #expect(summaries.first(where: { $0.id == .card(card.id) })?.isBalanceAvailable == false)
        #expect(summaries.first(where: { $0.id == .all })?.isBalanceAvailable == false)
        #expect(store.widgetSnapshot.hasPlan == false)
        #expect(store.widgetSnapshot.tomorrowAmount == nil)
        #expect(store.widgetSnapshot.quickAddPresets?.isEmpty == true)
        #expect(!SpendTodayIntent.isReady(in: store, hasFinishedOnboarding: true))
        #expect(!Reminders.hasPlan(store))
        #expect(store.netWorth.hasUnknownAccountBalances)
        #expect(!store.netWorth.isComplete)
        #expect(!store.saveNetWorthObservation())
        #expect(!store.reconcileAccount(cardID: card.id, actualBalance: .zero("GBP")))
        store.setSpendable(true, forCardID: card.id)
        #expect(store.cards == [card])
        #expect(!store.upsertCard(Card(id: card.id, name: card.name, currencyCode: card.currencyCode,
                                      tint: card.tint, openingBalance: 0)))
        #expect(!store.upsertCard(Card(name: "Extra", currencyCode: "GBP", tint: .violet, openingBalance: 0)))
        #expect(store.cards == [card])
        #expect(Reminders.buildRequests(for: store).isEmpty)
        #expect(Reminders.morningRequest(for: store) == nil)
        let prior = store.plan
        store.updatePlan(payday: store.now.addingTimeInterval(86400 * 10), rhythm: .monthly)
        #expect(store.plan == prior)
        #expect(!store.commitPlanDraft(payday: store.now.addingTimeInterval(86400 * 10),
                                       rhythm: .monthly, spendable: [card.id: true], setAside: 0))
        #expect(store.plan == prior)
    }

    @Test("Tracking spending uses actual outflows without a plan or invented FX")
    func recordedSpending() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        #expect(store.recordedSpendingToday == .zero("GBP"))
        store.payments = [
            Payment(amount: Money(minorUnits: 240, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: store.startOfToday),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 1000, currencyCode: "GBP"),
                    category: .income, cardID: card.id, date: store.startOfToday),
            Payment(amount: Money(minorUnits: 990, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: store.effectiveDateCutoff)
        ]
        #expect(store.recordedSpendingToday?.minorUnits == 240)
        store.payments.append(Payment(amount: Money(minorUnits: 100, currencyCode: "USD"),
                                      category: .other, cardID: card.id, date: store.startOfToday))
        #expect(store.recordedSpendingToday == nil)
        // Cache unavailable values too, then invalidate on mutation and midnight.
        #expect(store.recordedSpendingToday == nil)
        store.payments.removeLast()
        #expect(store.recordedSpendingToday?.minorUnits == 240)
        store.now = try #require(store.calendar.date(byAdding: .day, value: 1, to: store.now))
        #expect(store.recordedSpendingToday?.minorUnits == 990)
    }

    @Test("Tracking charts use civil months and Add never invents an allowance")
    func trackingChartsAndAdd() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        let month = try #require(store.calendar.dateInterval(of: .month, for: store.now))
        let earlier = month.start.addingTimeInterval(-1)
        store.payments = [
            Payment(amount: Money(minorUnits: 120, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: earlier),
            Payment(amount: Money(minorUnits: 240, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: store.startOfToday),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 1000, currencyCode: "GBP"),
                    category: .income, cardID: card.id, date: store.startOfToday),
            Payment(amount: Money(minorUnits: 500, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: store.effectiveDateCutoff)
        ]
        let model = store.chartsModel(offset: 0, customRange: nil)
        #expect(model.usesCalendarPeriods)
        #expect(model.isCurrentPeriod)
        #expect(!model.isCurrentCycle)
        #expect(model.interval == month)
        #expect(model.totalSpent == 240)
        #expect(model.cycleLimit == nil)
        #expect(model.utilization == nil)
        #expect(model.paceRemaining == nil)
        #expect(store.chartsModel(offset: -1, customRange: nil).totalSpent == 120)
        let range = HistoryDateRange(start: earlier, end: store.startOfToday)
        let selected = store.chartsModel(offset: 0, customRange: range)
        #expect(selected.totalSpent == 360)
        #expect(selected.cycleLimit == nil)
        #expect(store.delayedBillCost(days: 0) == nil)

        let draft = AddPaymentModel(editing: nil, currencyCode: "GBP")
        draft.cardID = card.id
        #expect(draft.availableBalanceBefore(card, in: store) == nil)
        #expect(draft.meter(in: store) == nil)
        draft.kind = .moneyIn
        #expect(draft.meter(in: store) == .moneyIn)
    }

    @Test("Legacy known zero remains available")
    func legacyKnownZero() throws {
        let store = makeStore()
        let card = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 0)
        store.cards = [card]
        store.plan = MoneySnapshot.empty(currencyCode: "GBP", now: store.now, calendar: store.calendar).plan
        #expect(store.hasActivatedBudget)
        #expect(store.availableBalance(of: card) == .zero("GBP"))
        #expect(store.cardSummaries.first(where: { $0.id == .card(card.id) })?.isBalanceAvailable == true)
        #expect(store.availableSpendableCash == .zero("GBP"))
        #expect(store.availableAllowance != nil)
        #expect(store.netWorth.isComplete)
    }
}

@MainActor
struct BudgetActivationTransactionTests {
    private func fixture(in folder: URL, failWrite: Bool = false) throws -> (MoneyStore, MoneySnapshot) {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let start = calendar.startOfDay(for: now)
        let card = Card.trackingAccount(name: "Everyday", currencyCode: "GBP", tint: .violet)
        var snapshot = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        snapshot.plan = .trackingPlaceholder(currencyCode: "GBP", now: now, calendar: calendar)
        snapshot.cards = [card]
        snapshot.defaultCardID = card.id
        snapshot.widgetLedgerID = UUID()
        snapshot.deletedPaymentIDs = [UUID()]
        snapshot.payments = [
            Payment(amount: Money(minorUnits: 200, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: start.addingTimeInterval(-1)),
            Payment(amount: Money(minorUnits: 50, currencyCode: "GBP"), category: .other,
                    cardID: card.id, date: start)
        ]
        try snapshot.save(in: folder)
        let writer = SnapshotWriter(save: { next in
            if failWrite { throw CocoaError(.fileWriteNoPermission) }
            try next.save(in: folder)
        })
        return (MoneyStore(snapshot: snapshot, now: now, calendar: calendar,
                           writer: writer, snapshotIsPersisted: true), snapshot)
    }

    private func review(_ store: MoneyStore) throws -> MoneyStore.BudgetActivationReview {
        let payday = try #require(store.calendar.date(byAdding: .day, value: 14, to: store.startOfToday))
        return try #require(store.reviewBudgetActivation(
            openingCash: Money(minorUnits: 500, currencyCode: "GBP"), payday: payday, rhythm: .monthly))
    }

    @Test("Activation publishes only after a durable write and never repeats", arguments: [false, true])
    func durableActivation(failWrite: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, prior) = try fixture(in: folder, failWrite: failWrite)
        let url = folder.appending(path: "money.json")
        let bytes = try Data(contentsOf: url)
        let generation = store.ledgerGeneration
        let pending = try review(store)
        #expect(store.cards == prior.cards)
        #expect(store.plan == prior.plan)
        #expect(try Data(contentsOf: url) == bytes)
        let outcome = store.commitBudgetActivation(pending)
        #expect(store.payments == prior.payments)
        #expect(store.deletedPaymentIDs == prior.deletedPaymentIDs)
        #expect(store.widgetLedgerID == prior.widgetLedgerID)
        #expect(store.defaultCardID == prior.defaultCardID)
        if failWrite {
            #expect(outcome == .writeFailed)
            #expect(store.cards == prior.cards)
            #expect(store.plan == prior.plan)
            #expect(store.ledgerGeneration == generation)
            #expect(try Data(contentsOf: url) == bytes)
            // The source is still durable: the review can be retried rather
            // than becoming permanently blocked by the candidate's write error.
            #expect(store.commitBudgetActivation(pending) == .writeFailed)
            #expect(try Data(contentsOf: url) == bytes)
        } else {
            #expect(outcome == .saved)
            #expect(store.ledgerGeneration != generation)
            #expect(store.plan.activation == .active)
            #expect(store.availableBalance(of: store.cards[0])?.minorUnits == 450)
            let restored = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: url))
            #expect(restored.cards == store.cards)
            #expect(restored.plan == store.plan)
            #expect(restored.payments == prior.payments)
            #expect(restored.widgetLedgerID == prior.widgetLedgerID)
            #expect(store.commitBudgetActivation(pending) == .unavailable)
        }
    }

    @Test("Confirmed anchor refuses historical movement edits and import before any mutation")
    func protectedHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, _) = try fixture(in: folder)
        let pending = try review(store)
        #expect(store.commitBudgetActivation(pending) == .saved)
        let historical = try #require(store.payments.first)
        let current = try #require(store.payments.last)
        let card = try #require(store.cards.first)
        let prior = store.snapshot
        let bytes = try Data(contentsOf: folder.appending(path: "money.json"))
        let balance = store.availableBalance(of: card)
        #expect(balance?.minorUnits == 450)
        #expect(store.protectsBalanceHistory(historical))
        #expect(!store.protectsBalanceHistory(current))
        #expect(!store.canDeletePayment(historical))
        #expect(store.canDeletePayment(current))

        var edited = historical
        edited.amount = Money(minorUnits: 100, currencyCode: "GBP")
        #expect(!store.save(edited))
        edited = historical
        edited.date = store.startOfToday
        #expect(!store.save(edited))
        edited = current
        edited.date = historical.date
        #expect(!store.save(edited))

        let insertion = Payment(amount: historical.amount, category: .other,
                                cardID: card.id, date: historical.date)
        #expect(!store.save(insertion))
        store.delete(historical)
        let deleted = store.bulkDeletePaymentsDetailed(paymentIDs: [historical.id])
        #expect(deleted.updated == 0)
        #expect(deleted.skipped == 1)
        #expect(throws: (any Error).self) { try store.commitImportedPayments([insertion]) }
        let postAnchor = Payment(amount: current.amount, category: .other,
                                 cardID: card.id, date: current.date)
        #expect(throws: (any Error).self) {
            try store.commitImportedPayments([postAnchor], preservingBalanceOf: card.id)
        }
        #expect(!store.supportsLegacySync)
        #expect(!store.applySyncedSnapshot(prior))
        #expect(store.payments == prior.payments)
        #expect(store.cards == prior.cards)
        #expect(store.plan == prior.plan)
        #expect(store.availableBalance(of: card) == balance)
        #expect(try Data(contentsOf: folder.appending(path: "money.json")) == bytes)

        // Metadata does not alter cash history, and the boundary day is editable.
        edited = historical
        edited.note = "Corrected description"
        #expect(store.save(edited))
        #expect(store.availableBalance(of: card) == balance)
        #expect(store.payments.first?.note == "Corrected description")
        #expect(store.allowsAnchoredPaymentChange(from: nil, to: postAnchor))
    }

    @Test("Anchor guards cover both transfer legs and legacy history remains editable")
    func protectedTransferLegs() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, _) = try fixture(in: folder)
        let pending = try review(store)
        #expect(store.commitBudgetActivation(pending) == .saved)
        let anchored = try #require(store.cards.first)
        let legacy = Card(name: "Other", currencyCode: "GBP", tint: .violet, openingBalance: 500)
        store.cards.append(legacy)
        let past = store.startOfToday.addingTimeInterval(-1)
        let amount = Money(minorUnits: 10, currencyCode: "GBP")
        let move = Payment(kind: .move, amount: amount, category: .other, cardID: legacy.id,
                           date: past, destinationCardID: anchored.id, destinationAmount: amount)
        #expect(store.protectsBalanceHistory(move))
        #expect(!store.allowsAnchoredPaymentChange(from: nil, to: move))
        let ordinary = Payment(amount: amount, category: .other, cardID: legacy.id, date: past)
        #expect(store.allowsAnchoredPaymentChange(from: nil, to: ordinary))
        var reassigned = ordinary
        reassigned.cardID = anchored.id
        #expect(!store.allowsAnchoredPaymentChange(from: ordinary, to: reassigned))
        var invalid = anchored
        invalid.balanceAdjustments = [BalanceAdjustment(date: past, delta: amount, planDelta: amount)]
        #expect(!invalid.hasValidBalanceConfidence)
    }

    @Test("Changed ledger, midnight and destructive start cannot reuse an activation review")
    func staleReview() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, prior) = try fixture(in: folder)
        let pending = try review(store)
        let nextDay = try #require(store.calendar.date(byAdding: .day, value: 1, to: store.now))
        let originalNow = store.now
        store.now = nextDay
        #expect(store.commitBudgetActivation(pending) == .staleReview)
        store.now = originalNow
        store.payments[0].note = "Edited after review"
        #expect(store.commitBudgetActivation(pending) == .staleReview)
        let legacy = Card(name: "New", currencyCode: "GBP", tint: .violet, openingBalance: 0)
        #expect(!store.start(with: prior.plan, bills: [], card: legacy))
        #expect(store.payments.count == prior.payments.count)
        #expect(store.payments[0].note == "Edited after review")
        #expect(store.plan == prior.plan)
    }
}


@MainActor
struct TrackingLedgerCreationTests {
    @Test("Initial tracking creation writes before publication and cannot replace a ledger", arguments: [false, true])
    func durableCreation(failWrite: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let initial = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        let writer = SnapshotWriter(save: { next in
            if failWrite { throw CocoaError(.fileWriteNoPermission) }
            try next.save(in: folder)
        })
        let store = MoneyStore(snapshot: initial, now: now, calendar: calendar, writer: writer)
        let generation = store.ledgerGeneration
        let url = folder.appending(path: "money.json")
        #expect(!store.beginTrackingLedger(currencyCode: "INVALID", accountName: "Everyday"))
        #expect(!store.beginTrackingLedger(currencyCode: "GBP", accountName: "  "))
        #expect(store.beginTrackingLedger(currencyCode: "GBP", accountName: "Everyday") == !failWrite)
        if failWrite {
            #expect(store.cards.isEmpty)
            #expect(store.plan == initial.plan)
            #expect(store.ledgerGeneration == generation)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        } else {
            let account = try #require(store.cards.first)
            #expect(store.ledgerGeneration != generation)
            #expect(store.plan.activation == .trackingOnly)
            #expect(account.balanceConfidence == .unknown)
            #expect(store.defaultCardID == account.id)
            #expect(store.recordedSpendingToday == .zero("GBP"))
            #expect(store.availableBalance(of: account) == nil)
            let bytes = try Data(contentsOf: url)
            let restored = try JSONDecoder().decode(MoneySnapshot.self, from: bytes)
            #expect(restored.cards == [account])
            #expect(restored.plan == store.plan)
            #expect(restored.defaultCardID == account.id)
            #expect(!store.beginTrackingLedger(currencyCode: "USD", accountName: "Other"))
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test("Tracking creation refuses existing records even without an account")
    func refusesNonemptyLedger() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "GBP", now: now, calendar: calendar)
        snapshot.deletedPaymentIDs = [UUID()]
        let writer = SnapshotWriter(save: { _ in throw CocoaError(.fileWriteUnknown) })
        let store = MoneyStore(snapshot: snapshot, now: now, calendar: calendar, writer: writer)
        #expect(!store.beginTrackingLedger(currencyCode: "GBP", accountName: "Everyday"))
        #expect(store.deletedPaymentIDs == snapshot.deletedPaymentIDs)
        #expect(store.saveError == nil)
    }
}


@MainActor
struct ValueFirstJourneyTests {
    @Test("Existing onboarding drafts retain their original route")
    func preservesDraftRouting() {
        #expect(ValueFirstEntryPolicy.usesLegacyDraft(hasDraft: true))
        #expect(!ValueFirstEntryPolicy.usesLegacyDraft(hasDraft: false))
    }

    @Test("Tracking captures, import, relaunch and budget activation preserve records")
    func trackingJourney() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12)))
        let initial = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
        let writer = SnapshotWriter(save: { try $0.save(in: folder) })
        let store = MoneyStore(snapshot: initial, now: now, calendar: calendar, writer: writer)
        let preSetup = store.ledgerGeneration
        try #require(store.beginTrackingLedger(currencyCode: "GBP", accountName: "Everyday"))
        #expect(store.payments.isEmpty)
        #expect(!store.hasActivatedBudget)
        #expect(Reminders.buildRequests(for: store).isEmpty)

        let card = try #require(store.defaultCard)
        let generation = store.ledgerGeneration
        let account = card.id
        let manual = Payment(amount: Money(minorUnits: 240, currencyCode: "GBP"),
                             category: .groceries, cardID: account, note: "Manual", date: now)
        #expect(!store.saveReviewedPayment(manual, original: nil, ledgerGeneration: preSetup))
        try #require(store.saveReviewedPayment(manual, original: nil, ledgerGeneration: generation))
        #expect(!store.saveReviewedPayment(manual, original: nil, ledgerGeneration: generation))
        let items = try #require(SpokenPaymentParser.reviewCapture("coffee 2.5 and Netflix 11", fractionDigits: 2, language: "en"))
        #expect(items.count == 2)
        #expect(!store.saveReviewedSpoken(items, cardID: account, reviewedCurrency: "USD", ledgerGeneration: generation))
        try #require(store.saveReviewedSpoken(items, cardID: account, reviewedCurrency: "GBP", ledgerGeneration: generation))
        // Snap uses this same reviewed-payment writer for an OCR-confirmed
        // ordinary expense. Camera and attachment handling require device QA.
        let receipt = Payment(amount: Money(minorUnits: 400, currencyCode: "GBP"),
                              category: .other, cardID: account, note: "Receipt", date: now)
        try #require(store.saveReviewedPayment(receipt, original: nil, ledgerGeneration: generation))
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let row = ImportedRow(date: yesterday, minorUnits: 600, isMoneyIn: false, note: "Statement", category: .other)
        #expect(store.importPayments([row], into: account, preserveBalance: true) == 0)
        #expect(store.importPayments([row], into: account) == 1)
        #expect(store.importPayments([row], into: account) == 0)
        #expect(store.payments.count == 5)
        #expect(store.recordedSpendingToday?.minorUnits == 1990)
        #expect(store.availableBalance(of: card) == nil)
        #expect(store.availableAllowance == nil)

        let url = folder.appending(path: "money.json")
        let saved = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: url))
        #expect(saved.payments == store.payments)
        #expect(saved.cards == [card])
        #expect(saved.plan.activation == .trackingOnly)
        let resumed = MoneyStore(snapshot: saved, now: now, calendar: calendar, writer: writer, snapshotIsPersisted: true)
        #expect(resumed.defaultCardID == account)
        #expect(!resumed.beginTrackingLedger(currencyCode: "USD", accountName: "Replacement"))
        #expect(resumed.recordedSpendingToday?.minorUnits == 1990)
        #expect(!resumed.saveReviewedPayment(manual, original: manual, ledgerGeneration: generation))
        let payday = try #require(calendar.date(byAdding: .day, value: 14, to: now))
        let review = try #require(resumed.reviewBudgetActivation(openingCash: Money(minorUnits: 10_000, currencyCode: "GBP"),
                                                                payday: payday, rhythm: .monthly))
        let beforeActivation = resumed.ledgerGeneration
        #expect(resumed.commitBudgetActivation(review) == .saved)
        #expect(resumed.hasActivatedBudget)
        #expect(resumed.payments == saved.payments)
        #expect(resumed.availableBalance(of: card)?.minorUnits == 8010)
        #expect(!resumed.saveReviewedSpoken(items, cardID: account, reviewedCurrency: "GBP", ledgerGeneration: beforeActivation))
        let activated = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: url))
        #expect(activated.plan.activation == .active)
        #expect(activated.payments == saved.payments)
        #expect(activated.widgetLedgerID == saved.widgetLedgerID)

        // A post-activation zero-delta confirmation records immutable
        // observation evidence without touching the anchor or cash arithmetic.
        let confirmed = try #require(resumed.card(id: account))
        let known = try #require(resumed.availableBalance(of: confirmed))
        #expect(resumed.reconcileAccount(cardID: account, actualBalance: known, note: "Verified", expectedRecorded: known))
        let checked = try #require(resumed.card(id: account))
        #expect(checked.balanceConfidence == confirmed.balanceConfidence)
        #expect(checked.balanceAdjustments == confirmed.balanceAdjustments)
        #expect(checked.reconciliationCheckpoints?.count == 1)
        #expect(checked.reconciliationCheckpoints?.first?.actualBalance == known)
        #expect(resumed.availableBalance(of: checked) == known)
        let disk = try JSONDecoder().decode(MoneySnapshot.self, from: Data(contentsOf: url))
        #expect(disk.cards.first?.reconciliationCheckpoints == checked.reconciliationCheckpoints)
        #expect(disk.hasConsistentStatementDeletions)
        #expect(disk.payments == saved.payments)

        var invalid = saved
        invalid.cards[0].reconciliationCheckpoints = checked.reconciliationCheckpoints
        #expect(!invalid.hasConsistentBalanceConfidence)
        #expect(!invalid.hasConsistentStatementDeletions)
    }
}
