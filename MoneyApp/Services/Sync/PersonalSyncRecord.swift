import Foundation

/// One independently versioned record in the private `PersonalLedger` CloudKit zone.
struct PersonalSyncRecord: Codable, Equatable, Sendable {
    static let metaKey = "meta"

    enum Kind: String, Codable, CaseIterable, Sendable {
        case meta = "PersonalLedgerMeta"
        case card = "PersonalCard"
        case payment = "PersonalPayment"
        case bill = "PersonalBill"
        case savingsGoal = "PersonalSavingsGoal"
        case debt = "PersonalDebt"
        case ownedThing = "PersonalOwnedThing"
        case customCategory = "PersonalCustomCategory"
        case favoritePayment = "PersonalFavoritePayment"
        case recurringIncome = "PersonalRecurringIncome"
        case merchantRule = "PersonalMerchantRule"
        case tripBudget = "PersonalTripBudget"
    }

    var key: String
    var kind: Kind
    var payload: Data
    var updatedAt: Date
    var schemaVersion: Int
    /// Optional binary attachment payload synced as a CKAsset on payment records.
    var attachmentData: Data? = nil

    static func recordKey(kind: Kind, id: UUID) -> String {
        "\(kind.rawValue):\(id.uuidString)"
    }
}

/// Singleton metadata record for plan and cycle state.
struct PersonalLedgerMeta: Codable, Equatable, Sendable {
    var plan: SpendingPlan
    var defaultCardID: Card.ID?
    var archivedCycles: [CycleSummary]
    var unseenCycleSummary: CycleSummary?
    var deletedStatementIdentities: [StatementIdentity]? = nil
    var deletedPaymentIDs: [UUID]? = nil
    var netWorthHistory: [NetWorthObservation]? = nil
}

/// Durable local sync checkpoint persisted alongside the financial ledger.
struct PersonalSyncState: Codable, Equatable, Sendable {
    var isEnabled: Bool = false
    var accountRecordName: String? = nil
    var zoneChangeToken: Data? = nil
    /// Canonical encoded payload of each record at the last successful sync (the 3-way merge base).
    var basePayloads: [String: Data] = [:]
    /// Per-record modification timestamps tracked locally for conflict tie-breaking.
    var localUpdatedAt: [String: Date] = [:]
    /// Tombstones for locally deleted records awaiting push.
    var tombstones: [String: Date] = [:]
    var lastSyncedAt: Date? = nil
    var deviceID: String = UUID().uuidString

    static var fileURL: URL {
        MoneySnapshot.directory.appending(path: "personal-sync-state.json")
    }

    static func load(from url: URL = fileURL) -> PersonalSyncState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(PersonalSyncState.self, from: data) else {
            return PersonalSyncState()
        }
        return state
    }

    func save(to url: URL = fileURL) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func delete(at url: URL = fileURL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Deterministic serialization between `MoneySnapshot` and per-entity `PersonalSyncRecord`s.
enum PersonalSyncCodec {
    private static var encoder: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }

    static func records(
        from snapshot: MoneySnapshot,
        timestamps: [String: Date],
        now: Date
    ) throws -> [String: PersonalSyncRecord] {
        guard snapshot.hasConsistentStatementDeletions else { throw PersonalSyncError.corruptedRemoteData }
        // Until attachment staging, asset conflict and rollback are implemented,
        // pause the prototype rather than orphaning or uploading partial receipts.
        guard snapshot.payments.allSatisfy({ $0.attachmentFilename == nil }) else {
            throw PersonalSyncError.cloudError(String(localized: "Sync with receipt attachments is not supported yet."))
        }
        var out: [String: PersonalSyncRecord] = [:]
        let version = MoneySnapshot.currentVersion

        func put<T: Encodable>(key: String, kind: PersonalSyncRecord.Kind, value: T) throws {
            let data = try encoder.encode(value)
            out[key] = PersonalSyncRecord(
                key: key,
                kind: kind,
                payload: data,
                updatedAt: timestamps[key] ?? now,
                schemaVersion: version
            )
        }

        let meta = PersonalLedgerMeta(
            plan: snapshot.plan,
            defaultCardID: snapshot.defaultCardID,
            archivedCycles: snapshot.archivedCycles,
            unseenCycleSummary: snapshot.unseenCycleSummary,
            deletedStatementIdentities: snapshot.deletedStatementIdentities.isEmpty ? nil : snapshot.deletedStatementIdentities,
            deletedPaymentIDs: snapshot.deletedPaymentIDs.isEmpty ? nil : snapshot.deletedPaymentIDs,
            netWorthHistory: snapshot.netWorthHistory.isEmpty ? nil : snapshot.netWorthHistory
        )
        try put(key: PersonalSyncRecord.metaKey, kind: .meta, value: meta)

        for item in snapshot.cards {
            try put(key: PersonalSyncRecord.recordKey(kind: .card, id: item.id), kind: .card, value: item)
        }
        for item in snapshot.payments {
            let key = PersonalSyncRecord.recordKey(kind: .payment, id: item.id)
            let data = try encoder.encode(item)
            out[key] = PersonalSyncRecord(
                key: key,
                kind: .payment,
                payload: data,
                updatedAt: timestamps[key] ?? now,
                schemaVersion: version
            )
        }
        for item in snapshot.bills {
            try put(key: PersonalSyncRecord.recordKey(kind: .bill, id: item.id), kind: .bill, value: item)
        }
        for item in snapshot.savingsGoals {
            try put(key: PersonalSyncRecord.recordKey(kind: .savingsGoal, id: item.id), kind: .savingsGoal, value: item)
        }
        for item in snapshot.debts {
            try put(key: PersonalSyncRecord.recordKey(kind: .debt, id: item.id), kind: .debt, value: item)
        }
        for item in snapshot.things {
            try put(key: PersonalSyncRecord.recordKey(kind: .ownedThing, id: item.id), kind: .ownedThing, value: item)
        }
        for item in snapshot.customCategories {
            try put(key: PersonalSyncRecord.recordKey(kind: .customCategory, id: item.id), kind: .customCategory, value: item)
        }
        for item in snapshot.favoritePayments {
            try put(key: PersonalSyncRecord.recordKey(kind: .favoritePayment, id: item.id), kind: .favoritePayment, value: item)
        }
        for item in snapshot.recurringIncomes {
            try put(key: PersonalSyncRecord.recordKey(kind: .recurringIncome, id: item.id), kind: .recurringIncome, value: item)
        }
        for item in snapshot.merchantRules {
            try put(key: PersonalSyncRecord.recordKey(kind: .merchantRule, id: item.id), kind: .merchantRule, value: item)
        }
        for item in snapshot.tripBudgets {
            try put(key: PersonalSyncRecord.recordKey(kind: .tripBudget, id: item.id), kind: .tripBudget, value: item)
        }
        return out
    }

    /// Reconstructs and validates a complete `MoneySnapshot` from merged records.
    /// Returns `nil` if required metadata is missing or if schema version is unsupported.
    static func snapshot(
        from records: [String: PersonalSyncRecord],
        preservingCheckItems checkItems: [CheckItem]
    ) -> MoneySnapshot? {
        let decoder = JSONDecoder()
        for (key, record) in records {
            guard key == record.key, record.schemaVersion >= 0,
                  record.schemaVersion <= MoneySnapshot.currentVersion,
                  record.updatedAt.timeIntervalSinceReferenceDate.isFinite,
                  record.attachmentData == nil,
                  (record.kind == .meta) == (key == PersonalSyncRecord.metaKey) else { return nil }
        }
        guard let metaRecord = records[PersonalSyncRecord.metaKey],
              let meta = try? decoder.decode(PersonalLedgerMeta.self, from: metaRecord.payload) else {
            return nil
        }

        var cards: [Card] = []
        var payments: [Payment] = []
        var bills: [Bill] = []
        var savingsGoals: [SavingsGoal] = []
        var debts: [Debt] = []
        var things: [OwnedThing] = []
        var customCategories: [CustomCategory] = []
        var favoritePayments: [FavoritePayment] = []
        var recurringIncomes: [RecurringIncome] = []
        var merchantRules: [MerchantRule] = []
        var tripBudgets: [TripBudget] = []

        for record in records.values.sorted(by: { $0.key < $1.key }) {
            switch record.kind {
            case .meta: break
            case .card:
                guard let value = try? decoder.decode(Card.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .card, id: value.id) else { return nil }
                cards.append(value)
            case .payment:
                guard let value = try? decoder.decode(Payment.self, from: record.payload),
                      value.attachmentFilename == nil,
                      record.key == PersonalSyncRecord.recordKey(kind: .payment, id: value.id) else { return nil }
                payments.append(value)
            case .bill:
                guard let value = try? decoder.decode(Bill.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .bill, id: value.id) else { return nil }
                bills.append(value)
            case .savingsGoal:
                guard let value = try? decoder.decode(SavingsGoal.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .savingsGoal, id: value.id) else { return nil }
                savingsGoals.append(value)
            case .debt:
                guard let value = try? decoder.decode(Debt.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .debt, id: value.id) else { return nil }
                debts.append(value)
            case .ownedThing:
                guard let value = try? decoder.decode(OwnedThing.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .ownedThing, id: value.id) else { return nil }
                things.append(value)
            case .customCategory:
                guard let value = try? decoder.decode(CustomCategory.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .customCategory, id: value.id) else { return nil }
                customCategories.append(value)
            case .favoritePayment:
                guard let value = try? decoder.decode(FavoritePayment.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .favoritePayment, id: value.id) else { return nil }
                favoritePayments.append(value)
            case .recurringIncome:
                guard let value = try? decoder.decode(RecurringIncome.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .recurringIncome, id: value.id) else { return nil }
                recurringIncomes.append(value)
            case .merchantRule:
                guard let value = try? decoder.decode(MerchantRule.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .merchantRule, id: value.id) else { return nil }
                merchantRules.append(value)
            case .tripBudget:
                guard let value = try? decoder.decode(TripBudget.self, from: record.payload),
                      record.key == PersonalSyncRecord.recordKey(kind: .tripBudget, id: value.id) else { return nil }
                tripBudgets.append(value)
            }
        }

        // Preserve deterministic ordering across devices.
        payments.sort { $0.date > $1.date || ($0.date == $1.date && $0.id.uuidString < $1.id.uuidString) }
        bills.sort { $0.dueDate < $1.dueDate || ($0.dueDate == $1.dueDate && $0.id.uuidString < $1.id.uuidString) }

        guard Set(cards.map(\.id)).count == cards.count,
              Set(payments.map(\.id)).count == payments.count,
              Locale.commonISOCurrencyCodes.contains(meta.plan.currencyCode),
              meta.plan.start.timeIntervalSinceReferenceDate.isFinite,
              meta.plan.end.timeIntervalSinceReferenceDate.isFinite,
              meta.plan.start < meta.plan.end,
              meta.plan.limit.minorUnits >= 0,
              (meta.plan.setAside ?? 0) >= 0,
              cards.allSatisfy({ Locale.commonISOCurrencyCodes.contains($0.currencyCode) }) else { return nil }
        let accounts = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.currencyCode) })
        guard payments.allSatisfy({ payment in
            guard payment.addedBy == nil, payment.amount.minorUnits > 0,
                  payment.date.timeIntervalSinceReferenceDate.isFinite,
                  accounts[payment.cardID] == payment.amount.currencyCode else { return false }
            if payment.kind == .move {
                guard let destination = payment.destinationCardID, destination != payment.cardID,
                      let received = payment.destinationAmount, received.minorUnits > 0,
                      accounts[destination] == received.currencyCode,
                      payment.billID == nil else { return false }
                return received.currencyCode != payment.amount.currencyCode || received == payment.amount
            }
            return payment.destinationCardID == nil && payment.destinationAmount == nil
        }), bills.allSatisfy({ $0.amount.minorUnits > 0 && Locale.commonISOCurrencyCodes.contains($0.amount.currencyCode) }),
              meta.defaultCardID.map({ accounts[$0] != nil }) ?? true else { return nil }
        let validDefaultCardID = meta.defaultCardID

        let snapshot = MoneySnapshot(
            version: MoneySnapshot.currentVersion,
            cards: cards,
            payments: payments,
            bills: bills,
            plan: meta.plan,
            checkItems: checkItems,
            debts: debts,
            things: things,
            archivedCycles: meta.archivedCycles,
            unseenCycleSummary: meta.unseenCycleSummary,
            defaultCardID: validDefaultCardID,
            customCategories: customCategories,
            savingsGoals: savingsGoals,
            favoritePayments: favoritePayments,
            recurringIncomes: recurringIncomes,
            merchantRules: merchantRules,
            tripBudgets: tripBudgets,
            deletedStatementIdentities: meta.deletedStatementIdentities ?? [],
            deletedPaymentIDs: meta.deletedPaymentIDs ?? [],
            netWorthHistory: meta.netWorthHistory ?? []
        )
        return snapshot.hasConsistentStatementDeletions ? snapshot : nil
    }
}
