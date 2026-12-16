import Foundation

/// Explicit state machine for CSV import separating file reading, parsing,
/// preview, recoverable commit failure (preserving parsed rows for retry),
/// read/parse failure, and durable completion.
enum ImportPhase {
    case idle
    case reading
    case parsing
    case preview(CSVImporter.Result)
    case commitFailed(CSVImporter.Result, LocalizedStringResource)
    case failed(LocalizedStringResource)
    case imported(Int)

    /// Only genuine initial document preparation may display a placeholder.
    var preparationTitle: LocalizedStringResource? {
        switch self {
        case .reading: "Reading file…"
        case .parsing: "Preparing preview…"
        default: nil
        }
    }

    var previewResult: CSVImporter.Result? {
        switch self {
        case .preview(let result), .commitFailed(let result, _): result
        default: nil
        }
    }

    var commitError: LocalizedStringResource? {
        if case .commitFailed(_, let message) = self { return message }
        return nil
    }

    var importedCount: Int? {
        if case .imported(let count) = self { return count }
        return nil
    }

    var isImported: Bool {
        if case .imported = self { return true }
        return false
    }

    var canCommit: Bool {
        switch self {
        case .preview, .commitFailed: true
        default: false
        }
    }

    static func afterCommit(count: Int, expected: Int, hasSaveError: Bool) -> ImportPhase {
        if count == 0, expected > 0 || hasSaveError {
            return .failed("Payments not saved")
        }
        return .imported(count)
    }

    static func afterCommit(
        result: CSVImporter.Result,
        count: Int,
        expected: Int,
        hasSaveError: Bool
    ) -> ImportPhase {
        if count == 0, expected > 0 || hasSaveError {
            return .commitFailed(result, "Payments could not be saved. Your existing data is unchanged.")
        }
        return .imported(count)
    }
}
