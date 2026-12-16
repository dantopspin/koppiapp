import Foundation

/// Bounded local rollback evidence, never a duplicate of the imported rows.
struct StatementImportReceipt: Codable, Sendable {
    let version: Int
    let batchID: UUID
    let paymentIDs: [UUID]
    let documentDigest: String?
    let priorPlan: SpendingPlan
    let afterPlan: SpendingPlan
    let cutoff: Date
    let ledgerDigest: String

    var isWellFormed: Bool {
        version == 1 && !paymentIDs.isEmpty && paymentIDs.count <= 500 &&
            Set(paymentIDs).count == paymentIDs.count &&
            cutoff.timeIntervalSinceReferenceDate.isFinite &&
            priorPlan.start == afterPlan.start && priorPlan.end == afterPlan.end &&
            priorPlan.currencyCode == afterPlan.currencyCode &&
            ledgerDigest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }
}

/// Everything the store saves to disk.
struct MoneySnapshot: Codable, Sendable {
    /// The shape of the saved file.
    ///
    /// Fields are added with `decodeIfPresent`, so an older file opens in a newer
    /// build. The other direction is the dangerous one: a newer file opened by an
    /// older build decodes what it knows, drops what it doesn't, and writes the
    /// shorter version back over it. This number lets a build recognise a file it
    /// is too old to understand and refuse to touch it.
    ///
    /// Bump it when a change can't survive that round trip.
    // Explicit tracking-only state and account balance confidence must not be dropped by older readers.
    static let currentVersion = 31

    var version: Int
    var statementImportReceipt: StatementImportReceipt?
    var widgetLedgerID: UUID?
    var tripBudgets: [TripBudget]
    var merchantRules: [MerchantRule]
    var favoritePayments: [FavoritePayment]
    var recurringIncomes: [RecurringIncome]
    var customCategories: [CustomCategory]
    var cards: [Card]
    var payments: [Payment]
    /// Authoritative source IDs intentionally removed from this ledger. No raw bank data.
    var deletedStatementIdentities: [StatementIdentity]
    /// Local payment IDs prevent replay of stale drafts and queued widget requests.
    var deletedPaymentIDs: [UUID]
    var bills: [Bill]
    var plan: SpendingPlan
    var checkItems: [CheckItem]
    var debts: [Debt]
    var things: [OwnedThing]
    var netWorthHistory: [NetWorthObservation]
    var savingsGoals: [SavingsGoal]
    /// Pay cycles that have closed, oldest first.
    var archivedCycles: [CycleSummary]
    /// The cycle that closed and has not been shown to anyone yet. Today shows it
    /// once and clears it, so it survives a force quit between rolling and reading.
    var unseenCycleSummary: CycleSummary?
    /// The card bills and caught payments come out of. `nil` falls back to the
    /// first spendable card, so there is never an arbitrary choice.
    var defaultCardID: Card.ID?

    init(
        version: Int = MoneySnapshot.currentVersion,
        cards: [Card],
        payments: [Payment],
        bills: [Bill],
        plan: SpendingPlan,
        checkItems: [CheckItem],
        debts: [Debt] = [],
        things: [OwnedThing] = [],
        archivedCycles: [CycleSummary] = [],
        unseenCycleSummary: CycleSummary? = nil,
        defaultCardID: Card.ID? = nil,
        customCategories: [CustomCategory] = [],
        savingsGoals: [SavingsGoal] = [],
        favoritePayments: [FavoritePayment] = [],
        recurringIncomes: [RecurringIncome] = [],
        merchantRules: [MerchantRule] = [],
        tripBudgets: [TripBudget] = [],
        widgetLedgerID: UUID? = nil,
        deletedStatementIdentities: [StatementIdentity] = [],
        deletedPaymentIDs: [UUID] = [],
        netWorthHistory: [NetWorthObservation] = [],
        statementImportReceipt: StatementImportReceipt? = nil
    ) {
        self.statementImportReceipt = statementImportReceipt
        self.widgetLedgerID = widgetLedgerID
        self.version = version
        self.merchantRules = merchantRules
        self.tripBudgets = tripBudgets
        self.favoritePayments = favoritePayments
        self.recurringIncomes = recurringIncomes
        self.customCategories = customCategories
        self.cards = cards
        self.payments = payments
        self.deletedStatementIdentities = deletedStatementIdentities
        self.deletedPaymentIDs = deletedPaymentIDs
        self.bills = bills
        self.plan = plan
        self.checkItems = checkItems
        self.debts = debts
        self.things = things
        self.netWorthHistory = netWorthHistory
        self.savingsGoals = savingsGoals
        self.archivedCycles = archivedCycles
        self.unseenCycleSummary = unseenCycleSummary
        self.defaultCardID = defaultCardID
    }

    /// Nothing at all: what "delete everything" leaves behind, and where a file
    /// that could not be read starts again from. Never the sample month — asking
    /// to erase your data and being shown invented payments is its own kind of loss.
    static func empty(currencyCode: String, now: Date, calendar: Calendar) -> MoneySnapshot {
        let today = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: PayRhythm.monthly.defaultDaysToPayday, to: today) ?? today
        return MoneySnapshot(
            cards: [],
            payments: [],
            bills: [],
            plan: SpendingPlan(
                limit: .zero(currencyCode),
                start: today,
                end: end,
                rhythm: .monthly,
                cycleOpeningCash: 0
            ),
            checkItems: []
        )
    }

    /// Existing account-backed plans remain active even if the actual balance
    /// is zero. Empty legacy snapshots have no confirmed plan. This is a read
    /// policy only; it does not turn an inaccessible file into a fresh ledger.
    var budgetActivation: BudgetActivationState {
        plan.activation ?? (cards.isEmpty ? .trackingOnly : .active)
    }

    /// Older readers cannot retain explicit confidence. An active plan must
    /// not rely on an unknown account or a balance before its anchor.
    var hasConsistentBalanceConfidence: Bool {
        guard version >= 31 || plan.activation == nil else { return false }
        return cards.allSatisfy { card in
            guard card.hasValidBalanceConfidence else { return false }
            guard card.balanceConfidence != nil else { return true }
            guard version >= 31 else { return false }
            return plan.activation == .trackingOnly ||
                (plan.activation == .active && (!card.isActive || card.hasKnownBalance(at: plan.start)))
        }
    }

    /// Pure first-slice candidate: one local account in the ledger currency.
    /// Confirmed cash is the actual balance immediately BEFORE today's
    /// movements, not the current balance. Earlier movements determine the
    /// compatibility offset; today's movements remain in the new cycle.
    /// No persistence or live UI call. Later callers must guard revisions,
    /// date boundary, privacy/sharing, entitlement and durable publication.
    func preparingBudgetActivation(
        openingCash: Money, payday: Date, rhythm: PayRhythm,
        reserve: Int = 0, now: Date, calendar: Calendar
    ) -> Self? {
        guard plan.activation == .trackingOnly, version == Self.currentVersion,
              hasConsistentStatementDeletions, hasConsistentBalanceConfidence,
              cards.count == 1, let card = cards.first,
              card.balanceConfidence == .unknown, card.isActive,
              defaultCardID == nil || defaultCardID == card.id,
              card.currencyCode == plan.currencyCode, openingCash.currencyCode == card.currencyCode,
              Locale.commonISOCurrencyCodes.contains(card.currencyCode),
              openingCash.minorUnits >= 0, openingCash.minorUnits < Int.max,
              reserve >= 0, now.timeIntervalSinceReferenceDate.isFinite,
              payday.timeIntervalSinceReferenceDate.isFinite,
              archivedCycles.isEmpty, unseenCycleSummary == nil,
              statementImportReceipt == nil, savingsGoals.isEmpty, netWorthHistory.isEmpty else { return nil }
        let start = calendar.startOfDay(for: now)
        let end = calendar.startOfDay(for: payday)
        guard end > start,
              let cutoff = calendar.date(byAdding: .day, value: 1, to: start), cutoff > start,
              let days = calendar.dateComponents([.day], from: start, to: end).day,
              (1...366).contains(days),
              bills.allSatisfy({ $0.amount.currencyCode == card.currencyCode }),
              Set(payments.map(\.id)).count == payments.count else { return nil }

        var priorFlow = 0
        var todayIncome = 0
        var todayExpenses = 0
        var movement = 0
        for payment in payments {
            guard payment.cardID == card.id, payment.addedBy == nil,
                  payment.kind != .move, payment.destinationCardID == nil,
                  payment.destinationAmount == nil,
                  payment.amount.currencyCode == card.currencyCode,
                  payment.planAmount == payment.amount, payment.amount.minorUnits > 0,
                  payment.date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            let amount = payment.amount.minorUnits
            let delta = payment.kind == .moneyIn ? amount : -amount
            if payment.date < cutoff {
                let next = movement.addingReportingOverflow(delta)
                guard !next.overflow else { return nil }
                movement = next.partialValue
            }
            if payment.date < start {
                let next = priorFlow.addingReportingOverflow(delta)
                guard !next.overflow else { return nil }
                priorFlow = next.partialValue
            } else if payment.date < cutoff {
                if payment.kind == .moneyIn {
                    let next = todayIncome.addingReportingOverflow(amount)
                    guard !next.overflow else { return nil }
                    todayIncome = next.partialValue
                } else {
                    let next = todayExpenses.addingReportingOverflow(amount)
                    guard !next.overflow else { return nil }
                    todayExpenses = next.partialValue
                }
            }
        }
        let offset = openingCash.minorUnits.subtractingReportingOverflow(priorFlow)
        let limit = openingCash.minorUnits.addingReportingOverflow(todayIncome)
        guard !offset.overflow, !limit.overflow, limit.partialValue < Int.max,
              todayExpenses < Int.max, reserve <= limit.partialValue,
              let confirmed = card.confirmingTrackingBalance(openingOffset: offset.partialValue, from: start)
        else { return nil }
        let balance = offset.partialValue.addingReportingOverflow(movement)
        guard !balance.overflow, balance.partialValue != Int.min, balance.partialValue != Int.max else { return nil }

        var candidate = self
        candidate.cards = [confirmed]
        candidate.defaultCardID = confirmed.id
        candidate.plan.activation = .active
        candidate.plan.start = start
        candidate.plan.end = end
        candidate.plan.rhythm = rhythm
        candidate.plan.monthlyAnchorDay = rhythm == .monthly ? calendar.component(.day, from: end) : nil
        candidate.plan.cycleOpeningCash = openingCash.minorUnits
        candidate.plan.limit = Money(minorUnits: limit.partialValue, currencyCode: card.currencyCode)
        candidate.plan.setAside = reserve == 0 ? nil : reserve
        candidate.plan.pendingPaydayIncome = nil
        guard candidate.hasConsistentBalanceConfidence,
              CycleRoller.limit(for: candidate.plan, payments: candidate.payments,
                                cards: candidate.cards, incomeBefore: cutoff) == candidate.plan.limit
        else { return nil }
        return candidate
    }

    private enum CodingKeys: String, CodingKey {
        case widgetLedgerID, version, customCategories, favoritePayments, recurringIncomes, merchantRules, tripBudgets, statementImportReceipt
        case cards, payments, bills, plan, checkItems, debts, things, netWorthHistory
        case archivedCycles, unseenCycleSummary, defaultCardID, savingsGoals, deletedStatementIdentities, deletedPaymentIDs
    }

    /// A file from a build that is newer than this one.
    struct TooNew: Error {
        var version: Int
    }

    /// Files saved before debts, owned things and cycles existed still open.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Files written before versioning carry no number and are version 0.
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        guard version <= MoneySnapshot.currentVersion else { throw TooNew(version: version) }
        // Corrupt optional review metadata must not make an otherwise valid
        // ledger unreadable. Discard it; never infer a replacement receipt.
        statementImportReceipt = try? container.decodeIfPresent(StatementImportReceipt.self, forKey: .statementImportReceipt)
        if statementImportReceipt?.isWellFormed != true { statementImportReceipt = nil }
        widgetLedgerID = try container.decodeIfPresent(UUID.self, forKey: .widgetLedgerID)
        tripBudgets = try container.decodeIfPresent([TripBudget].self, forKey: .tripBudgets) ?? []
        merchantRules = try container.decodeIfPresent([MerchantRule].self, forKey: .merchantRules) ?? []
        favoritePayments = try container.decodeIfPresent([FavoritePayment].self, forKey: .favoritePayments) ?? []
        recurringIncomes = try container.decodeIfPresent([RecurringIncome].self, forKey: .recurringIncomes) ?? []
        customCategories = try container.decodeIfPresent([CustomCategory].self, forKey: .customCategories) ?? []
        cards = try container.decode([Card].self, forKey: .cards)
        payments = try container.decode([Payment].self, forKey: .payments)
        deletedStatementIdentities = try container.decodeIfPresent([StatementIdentity].self, forKey: .deletedStatementIdentities) ?? []
        deletedPaymentIDs = try container.decodeIfPresent([UUID].self, forKey: .deletedPaymentIDs) ?? []
        bills = try container.decode([Bill].self, forKey: .bills)
        plan = try container.decode(SpendingPlan.self, forKey: .plan)
        checkItems = try container.decodeIfPresent([CheckItem].self, forKey: .checkItems) ?? []
        debts = try container.decodeIfPresent([Debt].self, forKey: .debts) ?? []
        things = try container.decodeIfPresent([OwnedThing].self, forKey: .things) ?? []
        netWorthHistory = try container.decodeIfPresent([NetWorthObservation].self, forKey: .netWorthHistory) ?? []
        savingsGoals = try container.decodeIfPresent([SavingsGoal].self, forKey: .savingsGoals) ?? []
        archivedCycles = try container.decodeIfPresent([CycleSummary].self, forKey: .archivedCycles) ?? []
        unseenCycleSummary = try container.decodeIfPresent(CycleSummary.self, forKey: .unseenCycleSummary)
        defaultCardID = try container.decodeIfPresent(Card.ID.self, forKey: .defaultCardID)
        guard hasConsistentBalanceConfidence else {
            throw DecodingError.dataCorruptedError(forKey: .cards, in: container, debugDescription: "Inconsistent account balance confidence")
        }
        guard hasConsistentStatementDeletions else {
            throw DecodingError.dataCorruptedError(forKey: .deletedStatementIdentities, in: container, debugDescription: "Conflicting payment deletion identities")
        }
    }

    var hasConsistentStatementDeletions: Bool {
        // Existing save/backup validation must not accept a ledger that its
        // own decoder rejects because balance confidence was lost or invalid.
        guard hasConsistentBalanceConfidence else { return false }
        let deleted = Set(deletedStatementIdentities)
        let deletedIDs = Set(deletedPaymentIDs)
        let liveIdentities = payments.flatMap(\.statementIdentities)
        // Legacy duplicate primary references remain reviewable conflicts.
        let counts = Dictionary(grouping: liveIdentities, by: { $0 }).mapValues(\.count)
        let aliasesAreUnique = payments.allSatisfy { payment in
            let aliases = payment.additionalStatementProvenance ?? []
            return aliases.isEmpty || (payment.hasConsistentStatementEvidence &&
                payment.statementIdentities.allSatisfy { counts[$0] == 1 })
        }
        let bookingsAreValid = payments.allSatisfy { payment in
            payment.allStatementProvenance.allSatisfy { $0.booking?.isValid ?? true }
        }
        let balancesAreValid = cards.allSatisfy {
            StatementBalanceEvidence.validStored($0.statementBalances ?? [], currency: $0.currencyCode) &&
            ReconciliationCheckpoint.validStored($0.reconciliationCheckpoints ?? [], currency: $0.currencyCode)
        }
        let spendingCategories = Set(SpendCategory.spending + customCategories.filter { !$0.isIncome }.map(\.category))
        let allocationsAreValid = payments.allSatisfy { payment in
            payment.hasValidCategoryAllocations && (payment.categoryAllocations?.allSatisfy { spendingCategories.contains($0.category) } ?? true)
        }
        return Bill.validInstallmentGroups(bills) && payments.allSatisfy(\.hasValidReceiptEvidence) && payments.allSatisfy(\.hasValidTransferFeeLink) && payments.allSatisfy(\.hasValidRefundLink) && payments.allSatisfy(\.hasValidHistoricalFX) && allocationsAreValid && NetWorthObservation.validStored(netWorthHistory) && balancesAreValid && bookingsAreValid && aliasesAreUnique && deleted.count == deletedStatementIdentities.count &&
            deleted.isDisjoint(with: liveIdentities) &&
            deletedIDs.count == deletedPaymentIDs.count && deletedIDs.isDisjoint(with: payments.map(\.id))
    }

    // The plan is compared separately by value (its category-limit dictionary
    // has non-string keys). These arrays have stable Codable field order after
    // sorting JSON object keys. A changed encoder representation fails closed.
    private struct ReversalEvidence: Encodable {
        let cards: [Card]
        let payments: [Payment]
        let bills: [Bill]
        let deletedPaymentIDs: [UUID]
        let deletedStatementIdentities: [StatementIdentity]
    }

    func statementReversalDigest() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let evidence = ReversalEvidence(cards: cards, payments: payments, bills: bills,
            deletedPaymentIDs: deletedPaymentIDs, deletedStatementIdentities: deletedStatementIdentities)
        guard let bytes = try? encoder.encode(evidence) else { return nil }
        return StatementProvenance.fingerprint(bytes)
    }

    // MARK: Files

    static var directory: URL { URL.documentsDirectory }
    static let setupDraftName = "setup-draft.json"
    static var fileURL: URL { directory.appending(path: "money.json") }
    /// The last file that opened cleanly. Written after every successful load.
    static var backupURL: URL { directory.appending(path: "money-backup.json") }
    /// Written before "Delete all data" removes anything, removed once it's all gone.
    /// While it's there, nothing saved before the delete may load: a crash between
    /// removing one copy and the next would otherwise bring the other one back.
    static let erasingName = "money-erasing"
    private static let erasedName = "money-erased"

    /// What `load` found. A file that is there but unreadable is never treated as
    /// "no data": that is how a person's whole history gets replaced by a blank
    /// one and then overwritten by the next save.
    enum LoadOutcome: Sendable {
        /// Opened, from the main file or from the backup.
        case loaded(MoneySnapshot)
        /// Nothing saved yet. A first run.
        case empty
        case erased
        /// A file was there and could not be read. It has been kept under `keptAs`.
        case damaged(reason: String, keptAs: String?)
        /// A file written by a newer build. It is left exactly where it is: the
        /// records in it are fine, this build just can't read them, and writing
        /// over it would turn "update the app" into "your history is gone".
        case tooNew(version: Int)
    }

    static func load() -> LoadOutcome {
        load(from: directory)
    }

    /// Receipt files are part of the last known-good recovery generation, too.
    /// Nil means the recovery file could not be inspected; cleanup must fail closed.
    static func recoveryAttachmentReferences(in directory: URL) -> Set<String>? {
        let backup = directory.appending(path: "money-backup.json")
        do {
            let data = try Data(contentsOf: backup)
            let snapshot = try JSONDecoder().decode(Self.self, from: data)
            return Set(snapshot.payments.compactMap(\.attachmentFilename))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch CocoaError.fileNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    /// Only an explicit file-not-found error is an empty store. Protected data
    /// and other I/O failures must never trigger first-run or backup replacement.
    static func load(from directory: URL) -> LoadOutcome {
        let main = directory.appending(path: "money.json")
        let backup = directory.appending(path: "money-backup.json")
        func read(_ url: URL) throws -> Data? {
            do { return try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            catch CocoaError.fileNoSuchFile { return nil }
        }
        if FileManager.default.fileExists(atPath: directory.appending(path: erasingName).path(percentEncoded: false)) {
            // A delete didn't finish. Finish it; never load what it was removing. If that
            // fails too, the marker stays, so every later launch tries again rather than
            // reading what's left.
            do {
                try finishDeleting(in: directory)
                return .erased
            } catch {
                return .damaged(reason: error.localizedDescription, keptAs: nil)
            }
        }
        do {
            guard let data = try read(main) else {
                guard let copy = try read(backup) else {
                    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    if let damaged = files.first(where: { $0.lastPathComponent.hasPrefix("money-damaged-") && $0.pathExtension == "json" }) {
                        return .damaged(reason: "A recovery copy exists.", keptAs: damaged.lastPathComponent)
                    }
                    return files.contains(where: { $0.lastPathComponent == erasedName }) ? .erased : .empty
                }
                return .loaded(try JSONDecoder().decode(MoneySnapshot.self, from: copy))
            }
            do {
                let snapshot = try JSONDecoder().decode(MoneySnapshot.self, from: data)
                struct VersionProbe: Decodable { let version: Int? }
                var shouldWriteBackup = true
                if let existing = try read(backup) {
                    if let probe = try? JSONDecoder().decode(VersionProbe.self, from: existing),
                       let backupVersion = probe.version, backupVersion > currentVersion {
                        return .tooNew(version: backupVersion)
                    }
                    shouldWriteBackup = existing != data
                }
                if shouldWriteBackup {
                    try? data.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
                return .loaded(snapshot)
            } catch let error as TooNew {
                return .tooNew(version: error.version)
            } catch {
                if let copy = try read(backup) {
                    // Never replace a newer or inaccessible backup with an empty store.
                    let snapshot = try JSONDecoder().decode(MoneySnapshot.self, from: copy)
                    guard keepAside(data, in: directory) != nil else {
                        return .damaged(reason: error.localizedDescription, keptAs: nil)
                    }
                    return .loaded(snapshot)
                }
                return .damaged(reason: error.localizedDescription, keptAs: keepAside(data, in: directory))
            }
        } catch let error as TooNew {
            return .tooNew(version: error.version)
        } catch {
            return .damaged(reason: error.localizedDescription, keptAs: nil)
        }
    }

    /// Moves an unreadable file out of the way under a dated name and returns it.
    /// Nothing is ever deleted: it may be the only copy of someone's records.
    private static func keepAside(_ data: Data, in directory: URL) -> String? {
        let stamp = ISO8601DateFormatter().string(from: .now).replacing(":", with: "-")
        let name = "money-damaged-\(stamp)-\(UUID().uuidString).json"
        let url = directory.appending(path: name)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            try FileManager.default.removeItem(at: directory.appending(path: "money.json"))
            return name
        } catch {
            return nil
        }
    }

    func save(in directory: URL = MoneySnapshot.directory) throws {
        guard !FileManager.default.fileExists(atPath: directory.appending(path: Self.erasingName).path()) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Never replace a readable ledger with one our own decoder rejects.
        guard hasConsistentStatementDeletions else { throw CocoaError(.fileWriteUnknown) }
        let data = try JSONEncoder().encode(self)
        try data.write(to: directory.appending(path: "money.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? Self.removeIfPresent(directory.appending(path: Self.erasedName))
    }

    /// Once deletion begins, retain the marker across failures so launch can finish it.
    static func deleteSaved(in directory: URL = MoneySnapshot.directory) throws {
        let marker = directory.appending(path: erasingName)
        try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try finishDeleting(in: directory)
    }

    /// Removes every saved copy and all ancillary local stores, the main file last, then the marker.
    /// Throws with the marker still there if any copy or ancillary store couldn't be removed.
    private static func finishDeleting(in directory: URL) throws {
        let damaged = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("money-damaged-") && $0.pathExtension == "json" }
        // Ancillary local stores inside `directory` (or App Group when erasing the primary store).
        try removeIfPresent(directory.appending(path: "Attachments", directoryHint: .isDirectory))
        try removeIfPresent(directory.appending(path: setupDraftName))
        try removeIfPresent(directory.appending(path: "personal-sync-state.json"))
        if directory.standardizedFileURL == MoneySnapshot.directory.standardizedFileURL {
            try PendingWidgetQuickAdd.deleteAll()
            try removeIfPresent(WidgetSnapshot.fileURL)
        }
        // The main file last: until it goes, the records are still whole.
        for url in damaged + [directory.appending(path: "money-backup.json"), directory.appending(path: "money.json")] {
            try removeIfPresent(url)
        }
        // Remember the completed erase until a new ledger exists. A process exit
        // before the onboarding reset must not turn this into a first-run sample.
        try Data().write(to: directory.appending(path: erasedName), options: .atomic)
        try removeIfPresent(directory.appending(path: erasingName))
    }

    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}
