@preconcurrency import CloudKit
import Foundation

/// Maps payments and the plan to CloudKit records and back.
/// Record names are the payment's UUID, so edits overwrite the same record.
enum CloudRecords {
    static let paymentType = "Payment"
    static let planType = "Plan"
    static let planRecordName = "plan"

    static func record(for payment: Payment, addedBy: String, zoneID: CKRecordZone.ID) -> CKRecord {
        let record = CKRecord(recordType: paymentType, recordID: CKRecord.ID(recordName: payment.id.uuidString, zoneID: zoneID))
        record["kind"] = payment.kind.rawValue
        record["amount"] = payment.amount.minorUnits
        record["currency"] = payment.amount.currencyCode
        record["planAmount"] = payment.planAmount.minorUnits
        record["planCurrency"] = payment.planAmount.currencyCode
        record["category"] = payment.category.rawValue
        record["note"] = payment.note
        record["date"] = payment.date
        record["addedBy"] = addedBy
        record["billID"] = payment.billID?.uuidString
        return record
    }

    /// Payments from other people get a placeholder card, so they count toward the
    /// plan without changing any of your own card balances.
    static func payment(from record: CKRecord, remoteCardID: UUID) -> Payment? {
        guard
            record.recordType == paymentType,
            let id = UUID(uuidString: record.recordID.recordName),
            let kind = (record["kind"] as? String).flatMap(Payment.Kind.init(rawValue:)),
            let amount = record["amount"] as? Int, amount > 0,
            let currency = record["currency"] as? String, !currency.isEmpty,
            let date = record["date"] as? Date
        else { return nil }
        let planAmount = (record["planAmount"] as? Int).map {
            let planCurrency = (record["planCurrency"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? currency
            return Money(minorUnits: $0, currencyCode: planCurrency)
        }
        guard planAmount.map({ $0.minorUnits >= 0 }) ?? true else { return nil }
        var payment = Payment(
            id: id,
            kind: kind,
            amount: Money(minorUnits: amount, currencyCode: currency),
            planAmount: planAmount,
            category: (record["category"] as? String).flatMap(SpendCategory.init(rawValue:)) ?? .other,
            cardID: remoteCardID,
            note: record["note"] as? String ?? "",
            date: date,
            billID: (record["billID"] as? String).flatMap(UUID.init(uuidString:))
        )
        payment.addedBy = record["addedBy"] as? String ?? String(localized: "Someone")
        // The sender already fixed the rate; keep it so nothing is converted twice.
        if let planAmount, planAmount.currencyCode != currency, planAmount.minorUnits > 0, amount != 0 {
            payment.planRate = planAmount.decimalValue / payment.amount.decimalValue
        }
        return payment
    }

    static func record(for plan: SpendingPlan, name: String, zoneID: CKRecordZone.ID) -> CKRecord {
        let record = CKRecord(recordType: planType, recordID: CKRecord.ID(recordName: planRecordName, zoneID: zoneID))
        record["name"] = name
        record["limit"] = plan.limit.minorUnits
        record["currency"] = plan.limit.currencyCode
        record["start"] = plan.start
        record["end"] = plan.end
        return record
    }

    static func plan(from record: CKRecord) -> SpendingPlan? {
        guard
            record.recordType == planType,
            let limit = record["limit"] as? Int, limit >= 0,
            let currency = record["currency"] as? String, !currency.isEmpty,
            let start = record["start"] as? Date,
            let end = record["end"] as? Date, end > start
        else { return nil }
        return SpendingPlan(limit: Money(minorUnits: limit, currencyCode: currency), start: start, end: end)
    }

    /// Stable fingerprint of what's uploaded, so only changed payments are sent.
    static func signature(of payment: Payment) -> String {
        [
            payment.kind.rawValue,
            String(payment.amount.minorUnits),
            payment.amount.currencyCode,
            String(payment.planAmount.minorUnits),
            payment.planAmount.currencyCode,
            payment.category.rawValue,
            payment.note,
            String(payment.date.timeIntervalSince1970),
            payment.billID?.uuidString ?? "",
        ].joined(separator: "|")
    }

    static func signature(of plan: SpendingPlan) -> String {
        "\(plan.limit.minorUnits)|\(plan.limit.currencyCode)|\(plan.start.timeIntervalSince1970)|\(plan.end.timeIntervalSince1970)"
    }
}
