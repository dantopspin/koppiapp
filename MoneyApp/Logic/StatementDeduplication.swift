import Foundation

/// Deterministic, read-only classification. Authoritative identities never
/// fall back to automatic merchant/amount matching. Conflicts block the batch.
enum StatementDeduplication {
    struct Result {
        var newRows: [ImportedRow]
        var conflictIDs: Set<UUID>
        var lifecycleBlockedIDs: Set<UUID> = []
        var deletedIDs: Set<UUID> = []
    }

    private struct Signature: Hashable {
        let day: Date
        let minorUnits: Int
        let incoming: Bool
        let note: String
    }

    static func classify(_ rows: [ImportedRow], payments: [Payment], currency: String,
                         cardID: Card.ID?, calendar: Calendar,
                         deletedIdentities: Set<StatementIdentity> = []) -> Result {
        func key(_ date: Date, _ amount: Int, _ incoming: Bool, _ note: String) -> Signature {
            Signature(day: calendar.startOfDay(for: date), minorUnits: amount, incoming: incoming,
                      note: note.trimmingCharacters(in: .whitespacesAndNewlines)
                        .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")))
        }
        let lifecycleBlockedIDs = Set(rows.filter { !$0.lifecycle.canEnterStatementLedger }.map(\.id))
        let eligible = rows.filter {
            $0.lifecycle.canEnterStatementLedger && $0.minorUnits > 0 && ($0.currencyCode == nil || $0.currencyCode?.isEmpty == true ||
                $0.currencyCode?.caseInsensitiveCompare(currency) == .orderedSame)
        }
        let rowCounts = Dictionary(grouping: rows, by: \.id).mapValues(\.count)
        var conflicts = Set(eligible.filter { row in
            rowCounts[row.id] != 1 || !row.date.timeIntervalSinceReferenceDate.isFinite ||
                (row.statementProvenance?.identity.map { $0.source != row.statementProvenance?.source } ?? false) ||
                !(row.statementProvenance?.booking?.matches(
                    amount: Money(minorUnits: row.minorUnits, currencyCode: currency), incoming: row.isMoneyIn) ?? true)
        }.map(\.id))
        let paymentCounts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        var existing: [StatementIdentity: [Payment]] = [:]
        for payment in payments {
            for identity in payment.statementIdentities {
                existing[identity, default: []].append(payment)
            }
        }
        var incomingCounts: [StatementIdentity: Int] = [:]
        for row in eligible {
            if let identity = row.statementProvenance?.identity {
                incomingCounts[identity, default: 0] += 1
            }
        }
        var deletedIDs = Set<UUID>()
        var exactCopies = Set<UUID>()
        var reserved = Set<UUID>()
        for row in eligible {
            guard !conflicts.contains(row.id), let identity = row.statementProvenance?.identity else { continue }
            guard incomingCounts[identity] == 1 else { conflicts.insert(row.id); continue }
            let matches = existing[identity] ?? []
            if deletedIdentities.contains(identity) {
                if matches.isEmpty { deletedIDs.insert(row.id) }
                else { conflicts.insert(row.id) }
                continue
            }
            if matches.isEmpty { continue }
            guard matches.count == 1, let payment = matches.first,
                  paymentCounts[payment.id] == 1,
                  payment.hasConsistentStatementEvidence,
                  !payment.allStatementProvenance.contains(where: { evidence in
                      guard evidence.identity == identity, let previous = evidence.booking,
                            let incoming = row.statementProvenance?.booking else { return false }
                      return !previous.isCompatible(with: incoming)
                  }),
                  payment.date.timeIntervalSinceReferenceDate.isFinite,
                  payment.addedBy == nil,
                  payment.kind == (row.isMoneyIn ? .moneyIn : .moneyOut),
                  payment.amount.currencyCode == currency, payment.amount.minorUnits == row.minorUnits,
                  cardID == nil || payment.cardID == cardID,
                  calendar.isDate(payment.date, inSameDayAs: row.date) else {
                conflicts.insert(row.id)
                continue
            }
            exactCopies.insert(row.id)
            reserved.insert(payment.id)
        }
        // Retain the legacy occurrence-based behavior only for rows that
        // lack an authoritative identity. Reserve proven copies first.
        var counts: [Signature: Int] = [:]
        for payment in payments where !reserved.contains(payment.id) &&
            payment.addedBy == nil &&
            (cardID == nil || payment.cardID == cardID) &&
            payment.amount.currencyCode == currency && payment.kind != .move &&
            payment.date.timeIntervalSinceReferenceDate.isFinite {
            counts[key(payment.date, payment.amount.minorUnits, payment.kind == .moneyIn, payment.note), default: 0] += 1
        }
        let fresh = eligible.filter { row in
            guard !conflicts.contains(row.id), !exactCopies.contains(row.id), !deletedIDs.contains(row.id) else { return false }
            if row.statementProvenance?.identity != nil { return true }
            let signature = key(row.date, row.minorUnits, row.isMoneyIn, row.note)
            if let count = counts[signature], count > 0 {
                counts[signature] = count - 1
                return false
            }
            return true
        }
        return Result(newRows: fresh, conflictIDs: conflicts, lifecycleBlockedIDs: lifecycleBlockedIDs, deletedIDs: deletedIDs)
    }
}
