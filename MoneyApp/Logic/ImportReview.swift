import Foundation

/// Reconciliation deltas have no merchant identity. A date is a reason to ask,
/// never proof that a statement entry was already reflected in the balance.
struct ImportReview: Equatable {
    enum Choice: Hashable { case separate, covered, skip }
    let cardID: Card.ID
    let balance: Money
    let cutoff: Date
    let planCurrency: String
    let corrections: [BalanceAdjustment]
    let rows: [ImportedRow]
    let overlaps: [ImportedRow]
    let indices: [UUID: Int]

    init(card: Card, balance: Money, planCurrency: String, rows: [ImportedRow], calendar: Calendar, cutoff: Date) {
        cardID = card.id
        self.balance = balance
        self.cutoff = cutoff
        self.planCurrency = planCurrency
        self.rows = rows
        let adjustments = card.balanceAdjustments ?? []
        corrections = adjustments
        let ordered = adjustments.indices.filter {
            adjustments[$0].delta.minorUnits != 0 && adjustments[$0].date < cutoff && adjustments[$0].actualBalance != nil && adjustments[$0].recordedBalance != nil
        }.sorted { adjustments[$0].date < adjustments[$1].date }
        var matches: [UUID: Int] = [:]
        for row in rows where !ordered.isEmpty && row.date < cutoff {
            let day = calendar.startOfDay(for: row.date)
            var low = 0
            var high = ordered.count
            while low < high {
                let mid = low + (high - low) / 2
                if adjustments[ordered[mid]].date < day { low = mid + 1 } else { high = mid }
            }
            if low < ordered.count { matches[row.id] = ordered[low] }
        }
        indices = matches
        overlaps = rows.filter { matches[$0.id] != nil }
    }

    struct Resolution {
        let adjustments: [BalanceAdjustment]
        let additions: [ImportedRow]
        let result: Money
    }

    /// Limit replacement to the first reconciliation following a payment.
    /// A missing or ambiguous frozen conversion must be reviewed separately.
    func canCover(_ row: ImportedRow) -> Bool {
        guard let index = indices[row.id] else { return false }
        let item = corrections[index]
        return balance.currencyCode == planCurrency && item.planDelta == item.delta &&
            item.delta.currencyCode == balance.currencyCode &&
            (item.delta.minorUnits > 0) == row.isMoneyIn &&
            item.delta.minorUnits.magnitude >= row.minorUnits.magnitude
    }

    func resolve(_ choices: [UUID: Choice]) -> Resolution? {
        var remaining = corrections.map { $0.delta.minorUnits }
        var result = balance
        var additions: [ImportedRow] = []
        for row in rows {
            let signed = row.isMoneyIn ? row.minorUnits : -row.minorUnits
            if let index = indices[row.id] {
                guard let choice = choices[row.id] else { return nil }
                switch choice {
                case .skip: continue
                case .covered:
                    guard canCover(row), remaining[index].magnitude >= signed.magnitude else { return nil }
                    remaining[index] -= signed
                    additions.append(row)
                    continue
                case .separate: break
                }
            }
            if row.date >= cutoff { additions.append(row); continue }
            let (next, overflow) = result.minorUnits.addingReportingOverflow(signed)
            guard !overflow else { return nil }
            result.minorUnits = next
            additions.append(row)
        }
        var revised: [BalanceAdjustment] = []
        for (index, item) in corrections.enumerated() {
            guard remaining[index] != item.delta.minorUnits else { revised.append(item); continue }
            // Keep a zero-value receipt when the user attached a note.
            guard remaining[index] != 0 || item.note?.isEmpty == false else { continue }
            guard let actual = item.actualBalance else { return nil }
            let (before, overflow) = actual.minorUnits.subtractingReportingOverflow(remaining[index])
            guard !overflow else { return nil }
            let delta = Money(minorUnits: remaining[index], currencyCode: planCurrency)
            revised.append(BalanceAdjustment(date: item.date, delta: delta, planDelta: delta,
                recordedBalance: Money(minorUnits: before, currencyCode: planCurrency),
                actualBalance: actual, note: item.note))
        }
        return Resolution(adjustments: revised, additions: additions, result: result)
    }
}


/// Preflight for history already reflected in a user-entered current balance.
/// Dated reconciliation corrections need the separate overlap-review workflow.
struct HistoryMigrationReview: Equatable {
    let card: Card
    let balance: Money
    let cutoff: Date
    let rows: [ImportedRow]
    let adjustedOpeningBalance: Int

    init?(card: Card, balance: Money, rows: [ImportedRow], cutoff: Date) {
        guard card.isActive, balance.currencyCode == card.currencyCode,
              (card.balanceAdjustments ?? []).isEmpty,
              cutoff.timeIntervalSinceReferenceDate.isFinite else { return nil }
        var opening = card.openingBalance
        for row in rows {
            guard row.minorUnits > 0, row.date.timeIntervalSinceReferenceDate.isFinite,
                  row.date < cutoff, row.currencyCode == nil || row.currencyCode == card.currencyCode else { return nil }
            let movement = row.isMoneyIn ? row.minorUnits : -row.minorUnits
            let next = opening.subtractingReportingOverflow(movement)
            guard !next.overflow else { return nil }
            opening = next.partialValue
        }
        self.card = card
        self.balance = balance
        self.cutoff = cutoff
        self.rows = rows
        self.adjustedOpeningBalance = opening
    }
}
