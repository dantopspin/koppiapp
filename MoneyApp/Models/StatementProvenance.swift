import Foundation
import CryptoKit

/// Source-scoped identity. Raw bank account numbers and external identifiers
/// are never stored in these fields. Digests are pseudonymous, not anonymous.
struct StatementIdentity: Codable, Hashable, Sendable {
    let source: StatementFileFormat
    let accountDigest: String
    let referenceDigest: String

    static func make(source: StatementFileFormat, account: [String], reference: String) -> Self? {
        guard !account.isEmpty, account.allSatisfy({ usable($0) && !$0.contains("*") &&
            $0.range(of: #"(?i)x{3,}[0-9]{2,}"#, options: .regularExpression) == nil
        }), usable(reference) else { return nil }
        return Self(source: source,
                    accountDigest: digest(["koppi-account-v1", source.rawValue] + account),
                    referenceDigest: digest(["koppi-reference-v1", source.rawValue, reference]))
    }

    private static func usable(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 512 &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
        !["NOTPROVIDED", "NONREF", "UNKNOWN", "N/A", "NONE", "NULL", "0", "-"].contains(value.uppercased())
    }

    /// Length-prefix each component so delimiters in identifiers cannot collide.
    private static func digest(_ values: [String]) -> String {
        var hasher = SHA256()
        for value in values {
            let bytes = Data(value.utf8)
            var size = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &size) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // ISO 13616 country-format facts, independently encoded as ASCII regexes.
    // Snapshot: SWIFT registry release 103 (September 2026), cross-checked against
    // https://ibanformat.com/iban-length-by-country/ and
    // https://ibantool.com/data/iban-lengths (2026-12-06 reference).
    // Update deliberately when a new country format is registered.
    private static let ibanBBANPatterns: [String: String] = [
        "AD": "[0-9]{8}[A-Z0-9]{12}", "AE": "[0-9]{19}",
        "AL": "[0-9]{8}[A-Z0-9]{16}", "AT": "[0-9]{16}",
        "AZ": "[A-Z]{4}[A-Z0-9]{20}", "BA": "[0-9]{16}",
        "BE": "[0-9]{12}", "BG": "[A-Z]{4}[0-9]{6}[A-Z0-9]{8}",
        "BH": "[A-Z]{4}[A-Z0-9]{14}", "BI": "[0-9]{23}",
        "BR": "[A-Z0-9]{8}[0-9]{15}[A-Z0-9]{2}", "BY": "[A-Z0-9]{4}[0-9]{4}[A-Z0-9]{16}",
        "CH": "[0-9]{5}[A-Z0-9]{12}", "CR": "[0-9]{18}",
        "CY": "[0-9]{8}[A-Z0-9]{16}", "CZ": "[0-9]{20}",
        "DE": "[0-9]{18}", "DJ": "[0-9]{23}",
        "DK": "[0-9]{14}", "DO": "[A-Z0-9]{4}[0-9]{20}",
        "EE": "[0-9]{16}", "EG": "[0-9]{25}",
        "ES": "[0-9]{20}", "FI": "[0-9]{14}",
        "FK": "[A-Z]{2}[0-9]{12}", "FO": "[0-9]{14}",
        "FR": "[0-9]{10}[A-Z0-9]{11}[0-9]{2}", "GB": "[A-Z]{4}[0-9]{14}",
        "GE": "[A-Z]{2}[0-9]{16}", "GI": "[A-Z]{4}[A-Z0-9]{15}",
        "GL": "[0-9]{14}", "GR": "[0-9]{7}[A-Z0-9]{16}",
        "GT": "[A-Z0-9]{24}", "HN": "[A-Z]{4}[0-9]{20}",
        "HR": "[0-9]{17}", "HU": "[0-9]{24}",
        "IE": "[A-Z]{4}[0-9]{14}", "IL": "[0-9]{19}",
        "IQ": "[A-Z]{4}[0-9]{15}", "IS": "[0-9]{22}",
        "IT": "[A-Z][0-9]{10}[A-Z0-9]{12}", "JO": "[A-Z]{4}[0-9]{4}[A-Z0-9]{18}",
        "KW": "[A-Z]{4}[A-Z0-9]{22}", "KZ": "[0-9]{3}[A-Z0-9]{13}",
        "LB": "[0-9]{4}[A-Z0-9]{20}", "LC": "[A-Z]{4}[A-Z0-9]{24}",
        "LI": "[0-9]{5}[A-Z0-9]{12}", "LT": "[0-9]{16}",
        "LU": "[0-9]{3}[A-Z0-9]{13}", "LV": "[A-Z]{4}[A-Z0-9]{13}",
        "LY": "[0-9]{21}", "MC": "[0-9]{10}[A-Z0-9]{11}[0-9]{2}",
        "MD": "[A-Z0-9]{20}", "ME": "[0-9]{18}",
        "MK": "[0-9]{3}[A-Z0-9]{10}[0-9]{2}", "MN": "[0-9]{16}",
        "MR": "[0-9]{23}", "MT": "[A-Z]{4}[0-9]{5}[A-Z0-9]{18}",
        "MU": "[A-Z]{4}[0-9]{19}[A-Z]{3}", "NI": "[A-Z]{4}[0-9]{20}",
        "NL": "[A-Z]{4}[0-9]{10}", "NO": "[0-9]{11}",
        "OM": "[0-9]{3}[A-Z0-9]{16}", "PK": "[A-Z]{4}[A-Z0-9]{16}",
        "PL": "[0-9]{24}", "PS": "[A-Z]{4}[A-Z0-9]{21}",
        "PT": "[0-9]{21}", "QA": "[A-Z]{4}[A-Z0-9]{21}",
        "RO": "[A-Z]{4}[A-Z0-9]{16}", "RS": "[0-9]{18}",
        "RU": "[0-9]{14}[A-Z0-9]{15}", "SA": "[0-9]{2}[A-Z0-9]{18}",
        "SC": "[A-Z]{4}[0-9]{20}[A-Z]{3}", "SD": "[0-9]{14}",
        "SE": "[0-9]{20}", "SI": "[0-9]{15}",
        "SK": "[0-9]{20}", "SM": "[A-Z][0-9]{10}[A-Z0-9]{12}",
        "SO": "[0-9]{19}", "ST": "[0-9]{21}",
        "SV": "[A-Z]{4}[0-9]{20}", "TL": "[0-9]{19}",
        "TN": "[0-9]{20}", "TR": "[0-9]{6}[A-Z0-9]{16}",
        "UA": "[0-9]{6}[A-Z0-9]{19}", "VA": "[0-9]{18}",
        "VG": "[A-Z]{4}[0-9]{16}", "XK": "[0-9]{16}",
        "YE": "[A-Z]{4}[0-9]{4}[A-Z0-9]{18}"
    ]

    /// Verify registered national structure and international check digits before
    /// treating an IBAN as an account namespace. Not an ownership, existence,
    /// domestic checksum or payment eligibility check.
    static func canonicalIBAN(_ raw: String) -> String? {
        // Reject non-ASCII before case folding: Unicode expansions must not
        // turn malformed input into a valid, authoritative account identity.
        guard raw.utf8.allSatisfy({ $0 == 32 || (48...57).contains($0) ||
            (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        let iban = raw.replacingOccurrences(of: " ", with: "").uppercased()
        guard (15...34).contains(iban.utf8.count),
              let pattern = ibanBBANPatterns[String(iban.prefix(2))],
              let checkDigits = Int(iban.dropFirst(2).prefix(2)),
              (2...98).contains(checkDigits),
              iban.range(of: "^[A-Z]{2}[0-9]{2}" + pattern + "$", options: .regularExpression) != nil
        else { return nil }
        var remainder = 0
        for byte in (String(iban.dropFirst(4)) + String(iban.prefix(4))).utf8 {
            if (48...57).contains(byte) { remainder = (remainder * 10 + Int(byte - 48)) % 97 }
            else if (65...90).contains(byte) { remainder = (remainder * 100 + Int(byte - 55)) % 97 }
            else { return nil }
        }
        return remainder == 1 ? iban : nil
    }
}

/// Immutable source assertions, distinct from editable ledger fields.
/// Calendar-day strings preserve the bank's day even after a device timezone change.
struct StatementBookingEvidence: Codable, Hashable, Sendable {
    let bookedAmount: Money
    let isMoneyIn: Bool
    var bookingDay: String? = nil
    var transactionDay: String? = nil
    var valueDay: String? = nil
    var availableDay: String? = nil
    /// Explicit instructed amount, not a guessed conversion or necessarily a card purchase amount.
    var instructedAmount: Money? = nil
    /// Original transaction currency explicitly reported by a bank export.
    var originalAmount: Money? = nil

    static func validDay(_ day: String) -> Bool {
        guard day.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return false }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...9999).contains(parts[0]),
              (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard let date = calendar.date(from: components) else { return false }
        let actual = calendar.dateComponents([.year, .month, .day], from: date)
        return actual.year == parts[0] && actual.month == parts[1] && actual.day == parts[2]
    }

    var isValid: Bool {
        func validMoney(_ money: Money) -> Bool {
            money.minorUnits > 0 && Locale.commonISOCurrencyCodes.contains(money.currencyCode)
        }
        return validMoney(bookedAmount) && (bookingDay != nil || valueDay != nil) &&
            [bookingDay, transactionDay, valueDay, availableDay].compactMap { $0 }.allSatisfy(Self.validDay) &&
            (instructedAmount.map(validMoney) ?? true) && (originalAmount.map(validMoney) ?? true)
    }

    func matches(amount: Money, incoming: Bool) -> Bool {
        isValid && bookedAmount == amount && isMoneyIn == incoming
    }

    /// Missing optional facts in older exports are not contradictions. A changed
    /// explicitly supplied fact for the same identity requires review.
    func isCompatible(with other: Self) -> Bool {
        func agrees<T: Equatable>(_ lhs: T?, _ rhs: T?) -> Bool {
            guard let lhs, let rhs else { return true }
            return lhs == rhs
        }
        return bookedAmount == other.bookedAmount && isMoneyIn == other.isMoneyIn &&
            agrees(bookingDay, other.bookingDay) && agrees(transactionDay, other.transactionDay) &&
            agrees(valueDay, other.valueDay) && agrees(availableDay, other.availableDay) &&
            agrees(instructedAmount, other.instructedAmount) && agrees(originalAmount, other.originalAmount)
    }
}

/// Optional evidence carried with a payment through edits, backup and sync.
/// Document digests describe the original bytes, never a transaction identity.
struct StatementProvenance: Codable, Hashable, Sendable {
    let source: StatementFileFormat
    var identity: StatementIdentity? = nil
    var documentDigest: String? = nil
    var booking: StatementBookingEvidence? = nil

    static func fingerprint(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
