import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Self-contained, checksummed local backup archive bundling `MoneySnapshot`
/// and all referenced receipt attachments.
struct LocalBackupArchive: Codable, Sendable {
    static let currentFormatVersion = 1
    static let maxArchiveBytes = 100 * 1024 * 1024 // 100 MB cap

    struct AttachmentEntry: Codable, Sendable, Equatable {
        let filename: String
        let sha256: String
        let data: Data
    }

    let formatVersion: Int
    let schemaVersion: Int
    let createdAt: Date
    let appVersion: String
    let snapshotJSON: Data
    let attachments: [AttachmentEntry]
    let sha256: String
}

/// Validated metadata shown to the user before replacing their local ledger.
struct LocalBackupPreview: Sendable {
    let archiveDigest: String
    let createdAt: Date
    let appVersion: String
    let currencyCode: String
    let cardCount: Int
    let paymentCount: Int
    let billCount: Int
    let goalCount: Int
    let attachmentCount: Int
    let snapshot: MoneySnapshot
    let attachments: [LocalBackupArchive.AttachmentEntry]
}

enum LocalBackupError: LocalizedError, Equatable {
    case unreadableFile
    case fileTooLarge
    case unsupportedBackupFormat(Int)
    case unsupportedLedgerSchema(Int)
    case corruptedIntegrity
    case invalidAttachment(String)
    case invalidSnapshot
    case writeBlocked
    case activeSharedPlan

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            AppLanguage.localized("This file is not a valid Koppi backup.")
        case .fileTooLarge:
            AppLanguage.localized("This backup file is too large to import safely.")
        case .unsupportedBackupFormat(let version):
            AppLanguage.localized("This backup was created by a newer version of Koppi (format \(version)). Update Koppi to restore it.")
        case .unsupportedLedgerSchema(let version):
            AppLanguage.localized("This backup was created by a newer version of Koppi (schema \(version)). Update Koppi to restore it.")
        case .corruptedIntegrity:
            AppLanguage.localized("This backup failed integrity verification and cannot be restored.")
        case .invalidAttachment:
            AppLanguage.localized("An attachment inside this backup is damaged or invalid.")
        case .invalidSnapshot:
            AppLanguage.localized("This backup does not contain a valid Koppi ledger.")
        case .writeBlocked:
            AppLanguage.localized("Local storage is currently unavailable.")
        case .activeSharedPlan:
            AppLanguage.localized("Leave your shared plan before restoring a local backup.")
        }
    }
}

enum LocalBackupService {
    /// Creates a deterministic, SHA-256-verified backup archive including all referenced attachments.
    static func createArchive(
        from snapshot: MoneySnapshot,
        attachmentFolder: URL = AttachmentStore.directory,
        now: Date = .now,
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
        byteLimit: Int = LocalBackupArchive.maxArchiveBytes
    ) throws -> Data {
        let limit = min(byteLimit, LocalBackupArchive.maxArchiveBytes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshotJSON = try encoder.encode(snapshot)

        let referencedNames = Set(snapshot.payments.compactMap(\.attachmentFilename)).sorted()
        var attachments: [LocalBackupArchive.AttachmentEntry] = []
        // Account for JSON Base64 encoding overhead (+33%) before allocating the full archive payload.
        var estimatedEncodedBytes = base64EncodedLength(snapshotJSON.count) + 512
        guard estimatedEncodedBytes <= limit else { throw LocalBackupError.fileTooLarge }
        for name in referencedNames {
            try Task.checkCancellation()
            guard isSafeFilename(name),
                  let data = AttachmentStore.loadData(filename: name, in: attachmentFolder),
                  data.count <= AttachmentStore.maxStoredBytes else { throw LocalBackupError.invalidAttachment(name) }
            estimatedEncodedBytes += base64EncodedLength(data.count) + 160 + name.utf8.count
            guard estimatedEncodedBytes <= limit else { throw LocalBackupError.fileTooLarge }
            attachments.append(
                LocalBackupArchive.AttachmentEntry(
                    filename: name,
                    sha256: digestHex(data),
                    data: data
                )
            )
        }

        // Enforce the exact same semantic contract as `inspect(_:)` so every
        // exported archive is guaranteed to be inspectable and restorable.
        try validateSnapshotSemantics(snapshot, bundledAttachments: Set(attachments.map(\.filename)))
        try Task.checkCancellation()

        let digest = computeArchiveDigest(
            formatVersion: LocalBackupArchive.currentFormatVersion,
            schemaVersion: snapshot.version,
            snapshotJSON: snapshotJSON,
            attachments: attachments
        )
        let archive = LocalBackupArchive(
            formatVersion: LocalBackupArchive.currentFormatVersion,
            schemaVersion: snapshot.version,
            createdAt: now,
            appVersion: appVersion,
            snapshotJSON: snapshotJSON,
            attachments: attachments,
            sha256: digest
        )
        let encoded = try encoder.encode(archive)
        guard encoded.count <= limit else { throw LocalBackupError.fileTooLarge }
        return encoded
    }

    /// Preflights filesystem size metadata and then performs a bounded chunk read so
    /// neither forged metadata nor a growing file can cause unbounded memory allocation.
    static func readArchive(at url: URL, maximumBytes: Int = LocalBackupArchive.maxArchiveBytes) throws -> Data {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           fileSize > maximumBytes {
            throw LocalBackupError.fileTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(1_048_576, maximumBytes - data.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= maximumBytes - data.count else { throw LocalBackupError.fileTooLarge }
            data.append(chunk)
        }
        return data
    }

    /// Validates format version, SHA-256 checksum, attachment integrity, and ledger schema
    /// without mutating any local state.
    static func inspect(_ data: Data) throws -> LocalBackupPreview {
        guard data.count <= LocalBackupArchive.maxArchiveBytes else {
            throw LocalBackupError.fileTooLarge
        }

        // Probe formatVersion first so future formats produce a clear version error
        // even if new required fields were added.
        struct FormatProbe: Decodable {
            let formatVersion: Int?
            let schemaVersion: Int?
        }
        guard let probe = try? JSONDecoder().decode(FormatProbe.self, from: data),
              let formatVersion = probe.formatVersion else {
            throw LocalBackupError.unreadableFile
        }
        if formatVersion > LocalBackupArchive.currentFormatVersion || formatVersion < 1 {
            throw LocalBackupError.unsupportedBackupFormat(formatVersion)
        }
        if let schemaVersion = probe.schemaVersion, schemaVersion > MoneySnapshot.currentVersion {
            throw LocalBackupError.unsupportedLedgerSchema(schemaVersion)
        }

        guard let archive = try? JSONDecoder().decode(LocalBackupArchive.self, from: data) else {
            throw LocalBackupError.unreadableFile
        }
        if archive.schemaVersion > MoneySnapshot.currentVersion {
            throw LocalBackupError.unsupportedLedgerSchema(archive.schemaVersion)
        }

        // Verify top-level archive integrity.
        let expectedDigest = computeArchiveDigest(
            formatVersion: archive.formatVersion,
            schemaVersion: archive.schemaVersion,
            snapshotJSON: archive.snapshotJSON,
            attachments: archive.attachments
        )
        guard expectedDigest == archive.sha256 else {
            throw LocalBackupError.corruptedIntegrity
        }

        // Verify every bundled attachment's filename safety, size cap, and individual checksum.
        var seenFiles = Set<String>()
        for entry in archive.attachments {
            try Task.checkCancellation()
            guard isSafeFilename(entry.filename),
                  seenFiles.insert(entry.filename).inserted,
                  entry.data.count <= AttachmentStore.maxStoredBytes,
                  digestHex(entry.data) == entry.sha256 else {
                throw LocalBackupError.invalidAttachment(entry.filename)
            }
        }

        // Decode and validate the financial snapshot.
        let snapshot: MoneySnapshot
        do {
            snapshot = try JSONDecoder().decode(MoneySnapshot.self, from: archive.snapshotJSON)
        } catch let error as MoneySnapshot.TooNew {
            throw LocalBackupError.unsupportedLedgerSchema(error.version)
        } catch {
            throw LocalBackupError.invalidSnapshot
        }

        try validateSnapshotSemantics(snapshot, bundledAttachments: seenFiles)

        return LocalBackupPreview(
            archiveDigest: archive.sha256,
            createdAt: archive.createdAt,
            appVersion: archive.appVersion,
            currencyCode: snapshot.plan.currencyCode,
            cardCount: snapshot.cards.count,
            paymentCount: snapshot.payments.count,
            billCount: snapshot.bills.count,
            goalCount: snapshot.savingsGoals.count,
            attachmentCount: archive.attachments.count,
            snapshot: snapshot,
            attachments: archive.attachments
        )
    }

    /// Removes stale temporary backup exports older than `maxAge` seconds so
    /// an active ShareLink / share extension reading a freshly written export is never disrupted.
    static func cleanupTemporaryBackups(
        olderThan maxAge: TimeInterval = 3600,
        now: Date = .now,
        in directory: URL = FileManager.default.temporaryDirectory
    ) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        for url in files where url.lastPathComponent.hasPrefix("Koppi-Backup-") && url.pathExtension == "json" {
            if maxAge > 0 {
                let values = try? url.resourceValues(forKeys: Set(keys))
                let modified = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                if now.timeIntervalSince(modified) < maxAge { continue }
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func base64EncodedLength(_ rawBytes: Int) -> Int {
        guard rawBytes > 0 else { return 0 }
        return ((rawBytes + 2) / 3) * 4
    }

    /// Semantic ledger validation for external backup ingestion.
    /// Rejects duplicate IDs, non-ISO currencies, non-positive amounts, malformed transfers,
    /// invalid plan bounds, and missing bundled attachments, while preserving legitimate
    /// historical payments whose originating card or category was later removed.
    static func validateSnapshotSemantics(
        _ snapshot: MoneySnapshot,
        bundledAttachments: Set<String>
    ) throws {
        let validCurrencies = Set(Locale.commonISOCurrencyCodes)
        func isValidCurrency(_ code: String) -> Bool {
            !code.isEmpty && validCurrencies.contains(code)
        }
        func hasUniqueIDs<T: Identifiable>(_ items: [T]) -> Bool {
            var seen = Set<T.ID>()
            for item in items {
                if !seen.insert(item.id).inserted { return false }
            }
            return true
        }

        guard isValidCurrency(snapshot.plan.currencyCode),
              snapshot.plan.start <= snapshot.plan.end,
              snapshot.plan.limit.minorUnits >= 0,
              (snapshot.plan.setAside ?? 0) >= 0 else {
            throw LocalBackupError.invalidSnapshot
        }

        guard snapshot.hasConsistentStatementDeletions,
              hasUniqueIDs(snapshot.cards),
              hasUniqueIDs(snapshot.payments),
              hasUniqueIDs(snapshot.bills),
              hasUniqueIDs(snapshot.savingsGoals),
              hasUniqueIDs(snapshot.recurringIncomes),
              hasUniqueIDs(snapshot.favoritePayments),
              hasUniqueIDs(snapshot.tripBudgets),
              hasUniqueIDs(snapshot.debts),
              hasUniqueIDs(snapshot.things) else {
            throw LocalBackupError.invalidSnapshot
        }

        guard snapshot.cards.allSatisfy({ isValidCurrency($0.currencyCode) }) else {
            throw LocalBackupError.invalidSnapshot
        }

        for payment in snapshot.payments {
            guard isValidCurrency(payment.amount.currencyCode),
                  payment.amount.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
            // Moves saved before both legs were recorded have neither destination field.
            let isLegacyMove = payment.destinationCardID == nil && payment.destinationAmount == nil
            if payment.kind == .move, !isLegacyMove {
                guard let destID = payment.destinationCardID, destID != payment.cardID else {
                    throw LocalBackupError.invalidSnapshot
                }
                // The ledger reads a destination without an amount as a one-sided move.
                // Refusing it would cost the person every backup over one old record.
                if let destAmount = payment.destinationAmount {
                    guard isValidCurrency(destAmount.currencyCode), destAmount.minorUnits > 0 else {
                        throw LocalBackupError.invalidSnapshot
                    }
                }
            }
            if let filename = payment.attachmentFilename {
                guard isSafeFilename(filename), bundledAttachments.contains(filename) else {
                    throw LocalBackupError.invalidAttachment(filename)
                }
            }
        }

        for bill in snapshot.bills {
            guard isValidCurrency(bill.amount.currencyCode), bill.amount.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for goal in snapshot.savingsGoals {
            guard isValidCurrency(goal.target.currencyCode), goal.target.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for income in snapshot.recurringIncomes {
            guard isValidCurrency(income.amount.currencyCode), income.amount.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for fav in snapshot.favoritePayments {
            guard isValidCurrency(fav.amount.currencyCode), fav.amount.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for debt in snapshot.debts {
            guard isValidCurrency(debt.amount.currencyCode), debt.amount.minorUnits > 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for thing in snapshot.things {
            guard isValidCurrency(thing.value.currencyCode), thing.value.minorUnits >= 0 else {
                throw LocalBackupError.invalidSnapshot
            }
        }
        for trip in snapshot.tripBudgets {
            if let limit = trip.limit {
                guard isValidCurrency(limit.currencyCode), limit.minorUnits > 0 else {
                    throw LocalBackupError.invalidSnapshot
                }
            }
        }
    }

    private static func isSafeFilename(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\") && !name.contains("..")
    }

    private static func digestHex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func computeArchiveDigest(
        formatVersion: Int,
        schemaVersion: Int,
        snapshotJSON: Data,
        attachments: [LocalBackupArchive.AttachmentEntry]
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("koppi-backup-v\(formatVersion)-schema-\(schemaVersion):".utf8))
        hasher.update(data: snapshotJSON)
        for entry in attachments.sorted(by: { $0.filename < $1.filename }) {
            hasher.update(data: Data("|\(entry.filename):\(entry.sha256)".utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Shareable backup file written with complete file protection in the temporary directory.
struct LocalBackupFile: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            let url = try writeTemporaryExport(data: file.data)
            return SentTransferredFile(url)
        }
    }

    static func writeTemporaryExport(
        data: Data,
        now: Date = .now,
        in directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let unique = String(UUID().uuidString.prefix(8))
        let url = directory.appending(path: "Koppi-Backup-\(stamp)-\(unique).json")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}
