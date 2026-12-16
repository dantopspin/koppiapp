import Foundation

/// Extension is authoritative for known formats. Generic text exports are
/// sniffed only by recognizable signatures, never by a bank or locale name.
enum StatementFileFormat: String, Codable, Hashable, Sendable {
    case csv, ofx, pdf, xlsx, camt, mt940, qif, image

    static func declared(for fileExtension: String) -> Self? {
        switch fileExtension.lowercased() {
        case "csv", "tsv": .csv
        case "ofx", "qfx": .ofx
        case "pdf": .pdf
        case "xlsx": .xlsx
        case "xml", "camt", "053": .camt
        case "mt940", "sta": .mt940
        case "qif": .qif
        case "jpg", "jpeg", "png": .image
        default: nil
        }
    }

    static func detect(extension fileExtension: String, data: Data) throws -> Self {
        if let declared = declared(for: fileExtension) { return declared }
        guard ["txt", "dat", ""].contains(fileExtension.lowercased()),
              let text = CSVImporter.decode(data), !text.contains("\0") else {
            throw StructuredStatementImporter.ImportError.invalidStatement
        }
        let prefix = String(text.prefix(8192)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if prefix.hasPrefix("!Type:") || prefix.hasPrefix("!Account") { return .qif }
        if prefix.hasPrefix(":20:") { return .mt940 }
        if prefix.hasPrefix("OFXHEADER:") || prefix.hasPrefix("<OFX>") ||
            (prefix.hasPrefix("<?xml") && prefix.contains("<OFX>")) { return .ofx }
        if prefix.hasPrefix("<?xml") || prefix.hasPrefix("<Document") || prefix.hasPrefix("<") {
            return .camt
        }
        return .csv
    }

    /// A local document can assert booking and identifiers, but it is never
    /// an authenticated bank connection. Keep evidence and trust separate.
    var evidence: StatementEvidence {
        switch self {
        case .ofx, .camt, .mt940: .structuredExport
        case .csv, .xlsx, .qif: .tabularOrLegacyExport
        case .pdf, .image: .reconstructedDocument
        }
    }

    var requiresFullReview: Bool { self != .csv && self != .ofx }
    var supportsColumnMapping: Bool { self == .csv || self == .xlsx }
}

/// The selected account can change while a detached parse is running.
/// Currency-less formats must never be committed using another account's scale.
struct StatementParseContext: Equatable, Sendable {
    let sourceCurrency: String
    let targetCurrency: String
    let calendar: Calendar
}

/// Classifies the acquisition method only, not correctness or user consent.
enum StatementEvidence: String, Codable, Hashable, Sendable {
    case structuredExport, tabularOrLegacyExport, reconstructedDocument
}
