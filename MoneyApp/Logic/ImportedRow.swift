import Foundation

/// One payment read from a bank or app export, before it's saved.
struct ImportedRow: Identifiable, Hashable, Sendable {
    let id = UUID()
    var date: Date
    /// Always positive; `isMoneyIn` carries the direction.
    var minorUnits: Int
    var isMoneyIn: Bool
    var note: String
    var category: SpendCategory
    /// Explicit source currency, if provided by the file. Otherwise use the import default.
    var currencyCode: String? = nil
    var statementProvenance: StatementProvenance? = nil
    /// The source's assertion, not an authenticated settlement guarantee.
    var lifecycle: TransactionLifecycle = .unspecified
}


/// Advisory matching only. A nearby bank posting date and equal merchant/amount
/// do not establish identity. Only an explicit review can attach previously
/// unclaimed bank evidence to a compatible local payment.
enum StatementMatchReview {
    struct Candidate: Equatable {
        let id: UUID
        let date: Date
        let note: String
        let canLink: Bool
        let evidence: [StatementProvenance]
    }
    enum Choice: Hashable {
        case keep, skip
        case link(UUID)

        var excludesAddition: Bool { self != .keep }
    }

    /// Bind a decision to the exact account, eligible rows and ledger candidates
    /// that were shown, rather than accepting a stale row ID alone.
    struct Snapshot: Equatable {
        let cardID: Card.ID
        let currency: String
        let rows: [ImportedRow]
        let matches: [UUID: [Candidate]]

        /// Each authoritative row can claim at most one candidate, and each
        /// existing payment can be claimed only once per reviewed batch.
        func linkAssignments(_ choices: [UUID: Choice]) -> [UUID: UUID]? {
            guard Set(choices.keys) == Set(matches.keys) else { return nil }
            var assignments: [UUID: UUID] = [:]
            var used = Set<UUID>()
            for (rowID, choice) in choices {
                guard case .link(let paymentID) = choice else { continue }
                guard matches[rowID]?.contains(where: { $0.id == paymentID && $0.canLink }) == true,
                      used.insert(paymentID).inserted else { return nil }
                assignments[rowID] = paymentID
            }
            return assignments
        }
    }

    static func snapshot(rows: [ImportedRow], payments: [Payment], cardID: Card.ID,
                         currency: String, calendar: Calendar) -> Snapshot {
        Snapshot(cardID: cardID, currency: currency, rows: rows,
                 matches: candidates(rows: rows, payments: payments, cardID: cardID,
                                     currency: currency, calendar: calendar))
    }

    static func candidates(rows: [ImportedRow], payments: [Payment], cardID: Card.ID,
                           currency: String, calendar: Calendar) -> [UUID: [Candidate]] {
        struct Key: Hashable {
            let units: Int
            let incoming: Bool
            let note: String
            let day: Date
        }
        var index: [Key: [Candidate]] = [:]
        let idCounts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        let identityCounts = Dictionary(grouping: payments.flatMap(\.statementIdentities), by: { $0 }).mapValues(\.count)
        for payment in payments where payment.cardID == cardID && payment.amount.currencyCode == currency &&
            payment.kind != .move && payment.amount.minorUnits > 0 &&
            payment.addedBy == nil && idCounts[payment.id] == 1 && payment.date.timeIntervalSinceReferenceDate.isFinite {
            let note = MerchantRule.normalized(payment.note)
            guard !note.isEmpty else { continue }
            let key = Key(units: payment.amount.minorUnits, incoming: payment.kind == .moneyIn,
                          note: note, day: calendar.startOfDay(for: payment.date))
            index[key, default: []].append(Candidate(id: payment.id, date: payment.date, note: payment.note,
                canLink: payment.hasConsistentStatementEvidence && payment.statementIdentities.allSatisfy { identityCounts[$0] == 1 },
                evidence: payment.allStatementProvenance))
        }
        let paymentByID = Dictionary(payments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [UUID: [Candidate]] = [:]
        for row in rows where row.minorUnits > 0 && row.date.timeIntervalSinceReferenceDate.isFinite && (row.currencyCode == nil ||
            row.currencyCode?.isEmpty == true || row.currencyCode?.caseInsensitiveCompare(currency) == .orderedSame) {
            let note = MerchantRule.normalized(row.note)
            guard !note.isEmpty else { continue }
            let day = calendar.startOfDay(for: row.date)
            var matches: [Candidate] = []
            for offset in [-2, -1, 0, 1, 2] {
                guard let candidateDay = calendar.date(byAdding: .day, value: offset, to: day) else { continue }
                let key = Key(units: row.minorUnits, incoming: row.isMoneyIn, note: note, day: candidateDay)
                matches.append(contentsOf: index[key, default: []].compactMap { candidate -> Candidate? in
                    guard let existing = paymentByID[candidate.id] else { return nil }
                    let incoming = row.statementProvenance?.identity
                    if incoming == nil && existing.billID != nil { return nil }
                    if let incoming, existing.statementIdentities.contains(where: {
                        incoming.source == $0.source && incoming.accountDigest == $0.accountDigest &&
                            incoming.referenceDigest != $0.referenceDigest
                    }) { return nil }
                    // Keep the original date, amount, category and notes. A
                    // cross-day link would conflict with authoritative replay.
                    return Candidate(id: candidate.id, date: candidate.date, note: candidate.note,
                        canLink: candidate.canLink &&
                            (row.statementProvenance.map { existing.canAttachStatementEvidence($0) } ?? false) &&
                            offset == 0 && row.lifecycle.canEnterStatementLedger, evidence: candidate.evidence)
                })
            }
            if !matches.isEmpty {
                result[row.id] = matches.sorted {
                    $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date < $1.date
                }
            }
        }
        return result
    }
}
