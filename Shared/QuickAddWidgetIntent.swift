import AppIntents
import CryptoKit
import Foundation
import WidgetKit

/// Queued quick-add request written by the interactive widget and validated/committed
/// through `MoneyStore` (never bypassing transaction validation).
///
/// Uses one atomic file per request inside `queueDirectory` coordinated via `NSFileCoordinator`,
/// so simultaneous taps or crashes never clobber or duplicate queued entries.
struct PendingWidgetQuickAdd: Codable, Equatable, Sendable, Identifiable {
    /// Stable idempotency ID — becomes the logged `Payment.id` so a crash between
    /// saving `money.json` and removing the queue file can never duplicate an expense.
    let id: UUID
    let presetID: UUID
    let title: String
    let amountMinorUnits: Int
    let currencyCode: String
    let categoryRaw: String
    let requestedAt: Date
    var ledgerID: UUID? = nil

    static let maximumQueueEntries = 256
    static let maximumRequestBytes = 16 * 1024

    static var queueDirectory: URL {
        SharedContainer.url.appending(path: "QuickAddQueue", directoryHint: .isDirectory)
    }

    /// Legacy single-file path cleaned up during migration and full erasure.
    static var legacyQueueURL: URL {
        SharedContainer.url.appending(path: "pending-widget-quickadd.json")
    }

    // A larger main-app review window permits recovery of old over-capacity queues
    // without turning foreground activation into an unbounded directory scan.
    static let maximumReviewEntries = maximumQueueEntries * 2

    struct DamagedRequest: Equatable, Sendable, Identifiable {
        let id: String
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let modifiedAt: Date
        let prefixDigest: Data
    }

    struct QueueScan: Sendable {
        var requests: [PendingWidgetQuickAdd] = []
        var damaged: [DamagedRequest] = []
        var incomplete = false
        var unavailable = false
    }

    private static var liveQueueDirectory: URL? {
        SharedContainer.appGroupURL?.appending(path: "QuickAddQueue", directoryHint: .isDirectory)
    }

    static func loadQueue(in directory: URL? = nil) -> [PendingWidgetQuickAdd] {
        scanQueue(in: directory).requests
    }

    /// Bound both enumeration and bytes per entry. Unreadable storage is not
    /// corruption and is never offered for deletion.
    static func scanQueue(in directory: URL? = nil) -> QueueScan {
        guard let directory = directory ?? liveQueueDirectory else { return QueueScan(unavailable: true) }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                return QueueScan(unavailable: true)
            }
        } catch CocoaError.fileNoSuchFile {
            return QueueScan()
        } catch CocoaError.fileReadNoSuchFile {
            return QueueScan()
        } catch {
            return QueueScan(unavailable: true)
        }
        var result = QueueScan()
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: [], error: &coordError) { url in
            var enumerationFailed = false
            guard let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
                errorHandler: { _, _ in enumerationFailed = true; return false }
            ) else { result.unavailable = true; return }
            var examined = 0
            for case let file as URL in enumerator {
                examined += 1
                guard examined <= maximumReviewEntries else { result.incomplete = true; break }
                guard file.pathExtension == "json" else { continue }
                if let item = readBounded(file) {
                    result.requests.append(item)
                } else if let damaged = damagedRequest(at: file) {
                    result.damaged.append(damaged)
                } else {
                    result.unavailable = true
                }
            }
            if enumerationFailed { result.unavailable = true }
        }
        guard coordError == nil else { return QueueScan(unavailable: true) }
        result.requests.sort {
            $0.requestedAt < $1.requestedAt || ($0.requestedAt == $1.requestedAt && $0.id.uuidString < $1.id.uuidString)
        }
        result.damaged.sort { $0.id < $1.id }
        return result
    }

    /// Compare the regular file's identity, size, modification date and bounded
    /// prefix under the same directory coordination as enqueue. All app writers
    /// publish atomically; a replacement cannot inherit an earlier review.
    /// For oversized files this is deliberately a prefix digest, not a full hash.
    private static func damagedRequest(at file: URL) -> DamagedRequest? {
        let name = file.lastPathComponent
        guard file.pathExtension == "json", !name.hasPrefix("."),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            let bytes = try handle.read(upToCount: maximumRequestBytes + 1) ?? Data()
            guard UInt64(bytes.count) == min(size.uint64Value, UInt64(maximumRequestBytes + 1)) else { return nil }
            if bytes.count <= maximumRequestBytes,
               let item = try? JSONDecoder().decode(Self.self, from: bytes),
               file.deletingPathExtension().lastPathComponent == item.id.uuidString { return nil }
            return DamagedRequest(id: name, device: device.uint64Value, inode: inode.uint64Value,
                size: size.uint64Value, modifiedAt: modified, prefixDigest: Data(SHA256.hash(data: bytes)))
        } catch { return nil }
    }

    /// Explicit review only. Never recursively delete directories, follow symlinks,
    /// or remove a file that has become valid or changed since the review.
    static func discardDamaged(_ expected: DamagedRequest, in directory: URL? = nil) throws {
        guard let directory = directory ?? liveQueueDirectory,
              !expected.id.isEmpty, !expected.id.hasPrefix("."),
              !expected.id.contains("/"), expected.id.hasSuffix(".json") else {
            throw CocoaError(.fileWriteUnknown)
        }
        var coordError: NSError?
        var removal: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: directory, options: .forMerging, error: &coordError) { url in
            let target = url.appending(path: expected.id)
            guard damagedRequest(at: target) == expected else { return }
            removal = Result { try FileManager.default.removeItem(at: target) }
        }
        if let coordError { throw coordError }
        try removal.get()
    }

    static func discardReviewed(_ expected: PendingWidgetQuickAdd, in directory: URL? = nil) throws {
        guard let directory = directory ?? liveQueueDirectory else { throw CocoaError(.fileWriteUnknown) }
        var coordError: NSError?
        var removal: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: directory, options: .forMerging, error: &coordError) { url in
            let target = url.appending(path: "\(expected.id.uuidString).json")
            guard readBounded(target) == expected else { return }
            removal = Result { try FileManager.default.removeItem(at: target) }
        }
        if let coordError { throw coordError }
        try removal.get()
    }

    /// New captures and extension reads have a hard work budget. Legacy files remain
    /// available to the main app for review; exceeding a bound never deletes them.
    private static func boundedFiles(in directory: URL) -> (files: [URL], examined: Int)? {
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
            errorHandler: { _, _ in failed = true; return false }
        ) else { return nil }
        var files: [URL] = []
        var examined = 0
        for case let file as URL in enumerator {
            examined += 1
            guard examined <= maximumQueueEntries else { return nil }
            if file.pathExtension == "json" { files.append(file) }
        }
        return failed ? nil : (files, examined)
    }

    private static func readBounded(_ file: URL) -> PendingWidgetQuickAdd? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumRequestBytes + 1),
              data.count <= maximumRequestBytes,
              let item = try? JSONDecoder().decode(Self.self, from: data),
              file.deletingPathExtension().lastPathComponent == item.id.uuidString else { return nil }
        return item
    }

    /// The widget needs a count, not a materialized array of private transaction payloads.
    /// Nil means unknown (e.g. an oversized legacy queue or unavailable storage).
    static func boundedCount(in directory: URL? = nil) -> Int? {
        guard let directory = directory ?? SharedContainer.appGroupURL?.appending(path: "QuickAddQueue", directoryHint: .isDirectory) else { return nil }
        var result: Int?
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: [], error: &coordError) { url in
            guard let listing = boundedFiles(in: url) else { return }
            var count = 0
            for file in listing.files {
                guard readBounded(file) != nil else { return }
                count += 1
            }
            result = count
        }
        return coordError == nil ? result : nil
    }

    enum EnqueueOutcome: Equatable, Sendable {
        case written, duplicate, failed
    }

    /// Preserve the boolean API for callers that only need to know if a new file was written.
    @discardableResult
    static func enqueue(_ item: PendingWidgetQuickAdd, in directory: URL? = nil) -> Bool {
        enqueueOutcome(item, in: directory) == .written
    }

    /// Cross-process writes require the real App Group; an explicit directory is for local tests.
    static func enqueueOutcome(_ item: PendingWidgetQuickAdd, in directory: URL? = nil) -> EnqueueOutcome {
        guard let directory = directory ?? SharedContainer.appGroupURL?.appending(path: "QuickAddQueue", directoryHint: .isDirectory) else { return .failed }
        var outcome: EnqueueOutcome = .failed
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        coordinator.coordinate(writingItemAt: directory, options: .forMerging, error: &coordError) { url in
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(item)
                guard data.count <= maximumRequestBytes, let listing = boundedFiles(in: url) else { return }
                let target = url.appending(path: "\(item.id.uuidString).json")
                // A stable-ID conflict takes precedence over weak same-preset matching.
                if listing.files.contains(where: { $0.lastPathComponent == target.lastPathComponent }) {
                    outcome = readBounded(target) == item ? .duplicate : .failed
                    return
                }
                for file in listing.files {
                    // An unreadable entry cannot be ruled out as a duplicate.
                    guard let existing = readBounded(file) else { return }
                    if existing.id == item.id {
                        outcome = existing == item ? .duplicate : .failed
                        return
                    }
                    if existing.ledgerID == item.ledgerID && existing.presetID == item.presetID &&
                        existing.title == item.title && existing.amountMinorUnits == item.amountMinorUnits &&
                        existing.currencyCode == item.currencyCode && existing.categoryRaw == item.categoryRaw &&
                        abs(item.requestedAt.timeIntervalSince(existing.requestedAt)) < 5 {
                        outcome = .duplicate
                        return
                    }
                }
                guard listing.examined < maximumQueueEntries else { return }
                // Never replace a corrupt or otherwise conflicting file at this stable ID.
                guard !FileManager.default.fileExists(atPath: target.path) else { return }
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                outcome = .written
            } catch {
                outcome = .failed
            }
        }
        return coordError == nil ? outcome : .failed
    }

    /// Removes only a single processed entry after durable ledger commit.
    static func remove(id: UUID, in directory: URL = queueDirectory) throws {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var removeError: Error?
        coordinator.coordinate(writingItemAt: directory, options: .forDeleting, error: &coordError) { url in
            let target = url.appending(path: "\(id.uuidString).json")
            do {
                try FileManager.default.removeItem(at: target)
            } catch CocoaError.fileNoSuchFile {
                return
            } catch {
                removeError = error
            }
        }
        if let coordError { throw coordError }
        if let removeError { throw removeError }
    }

    /// Removes all queued entries and the legacy file; throws on failure for crash-safe erasure.
    static func deleteAll(in directory: URL = queueDirectory) throws {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var removeError: Error?
        coordinator.coordinate(writingItemAt: directory, options: .forDeleting, error: &coordError) { url in
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // Already absent.
            } catch {
                removeError = error
            }
        }
        if let coordError { throw coordError }
        if let removeError { throw removeError }
        do {
            try FileManager.default.removeItem(at: legacyQueueURL)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}

/// Interactive WidgetKit intent for one-tap preset logging.
/// Fails CLOSED when widget snapshot is missing or biometric lock is enabled.
struct QuickAddWidgetIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick add preset"
    static let description = IntentDescription("Logs a saved quick-add expense preset in Koppi.")
    static let isDiscoverable = false

    @Parameter(title: "Preset ID")
    var presetID: String

    @Parameter(title: "Title")
    var title: String

    @Parameter(title: "Amount Minor Units")
    var amountMinorUnits: Int

    @Parameter(title: "Currency Code")
    var currencyCode: String

    @Parameter(title: "Category")
    var categoryRaw: String

    init() {
        self.presetID = UUID().uuidString
        self.title = ""
        self.amountMinorUnits = 0
        self.currencyCode = "GBP"
        self.categoryRaw = "other"
    }

    init(preset: WidgetSnapshot.QuickAddPreset) {
        self.presetID = preset.id.uuidString
        self.title = preset.title
        self.amountMinorUnits = preset.amountMinorUnits
        self.currencyCode = preset.currencyCode
        self.categoryRaw = preset.categoryRaw
    }

    func perform() async throws -> some IntentResult {
        guard amountMinorUnits > 0, let uuid = UUID(uuidString: presetID) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        // Fail CLOSED when snapshot is missing or biometric lock is not explicitly disabled.
        guard let snapshot = WidgetSnapshot.load(),
              snapshot.allowsFinancialPresentation,
              snapshot.hasPlan == true,
              let ledgerID = snapshot.ledgerID,
              snapshot.quickAddPresets?.contains(where: {
                  $0.id == uuid && $0.title == title && $0.amountMinorUnits == amountMinorUnits &&
                  $0.currencyCode == currencyCode && $0.categoryRaw == categoryRaw
              }) == true else {
            throw CocoaError(.featureUnsupported)
        }
        let item = PendingWidgetQuickAdd(
            id: UUID(),
            presetID: uuid,
            title: title,
            amountMinorUnits: amountMinorUnits,
            currencyCode: currencyCode,
            categoryRaw: categoryRaw,
            requestedAt: .now,
            ledgerID: ledgerID
        )
        switch PendingWidgetQuickAdd.enqueueOutcome(item) {
        case .written:
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.quickAddWidgetKind)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
        case .duplicate:
            break // An equivalent pending request already exists.
        case .failed:
            throw CocoaError(.fileWriteUnknown)
        }
        return .result()
    }
}
