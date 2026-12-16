import Foundation
import ImageIO
import UIKit

/// Local-first private storage for transaction receipt/image attachments.
/// Keeps image payloads out of `money.json`, downsamples safely via ImageIO thumbnailing
/// (never decoding full raw bitmaps into UIKit memory), stages writes atomically with
/// temp cleanup, enforces size limits, and cleans up on delete.
enum AttachmentStore {
    static let maxRawBytes = 10 * 1024 * 1024 // 10 MB input cap
    static let maxStoredBytes = 2 * 1024 * 1024 // 2 MB compressed JPEG cap
    static let maxDimension: Int = 1600

    /// Thread-safe, reference-counted registry of attachment filenames currently being
    /// staged or edited prior to ledger commit. Prevents concurrent orphan pruning
    /// from deleting in-flight receipts without relying on arbitrary delays.
    private final class InFlightRegistry: @unchecked Sendable {
        static let shared = InFlightRegistry()
        private let lock = NSLock()
        private var counts: [String: Int] = [:]

        func protect(_ filename: String) {
            lock.lock()
            counts[filename, default: 0] += 1
            lock.unlock()
        }

        func release(_ filename: String) {
            lock.lock()
            if let current = counts[filename] {
                if current <= 1 { counts.removeValue(forKey: filename) }
                else { counts[filename] = current - 1 }
            }
            lock.unlock()
        }

        func clear(_ filename: String) {
            lock.lock()
            counts.removeValue(forKey: filename)
            lock.unlock()
        }

        func isProtected(_ filename: String) -> Bool {
            lock.lock()
            let protected = (counts[filename] ?? 0) > 0
            lock.unlock()
            return protected
        }

        func snapshot() -> Set<String> {
            lock.lock()
            let keys = Set(counts.keys)
            lock.unlock()
            return keys
        }

        /// Performs a file removal only if the filename is still unprotected under the lock.
        func removeIfUnprotected(_ url: URL) -> Bool {
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { return false }
            lock.lock()
            defer { lock.unlock() }
            guard (counts[name] ?? 0) == 0 else { return false }
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch {
                return false
            }
        }
    }

    /// Cancellation is synchronized with each physical deletion, not just the
    /// main-actor check before a detached cleanup task starts.
    final class PruneLease: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.withLock { cancelled = true }
        }

        func removeIfCurrent(_ removal: () -> Bool) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                return removal()
            }
        }
    }

    nonisolated static func protectInFlight(_ filename: String) {
        InFlightRegistry.shared.protect(filename)
    }

    nonisolated static func releaseInFlight(_ filename: String) {
        InFlightRegistry.shared.release(filename)
    }

    nonisolated static func isProtectedInFlight(_ filename: String) -> Bool {
        InFlightRegistry.shared.isProtected(filename)
    }

    nonisolated static func protectedInFlightFilenames() -> Set<String> {
        InFlightRegistry.shared.snapshot()
    }

    static var directory: URL {
        URL.documentsDirectory.appending(path: "Attachments", directoryHint: .isDirectory)
    }

    enum AttachmentError: LocalizedError {
        case tooLarge
        case invalidImage

        var errorDescription: String? {
            switch self {
            case .tooLarge: AppLanguage.localized("Attachment is too large (maximum 10 MB).")
            case .invalidImage: AppLanguage.localized("Could not read image attachment.")
            }
        }
    }

    static func saveImageData(
        _ data: Data,
        id: UUID = UUID(),
        in folder: URL = directory,
        protectInFlight: Bool = false
    ) throws -> String {
        guard data.count <= maxRawBytes else { throw AttachmentError.tooLarge }
        let compressed = try downsampleToJPEG(from: data)
        guard compressed.count <= maxStoredBytes else { throw AttachmentError.tooLarge }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let filename = "\(id.uuidString).jpg"
        if protectInFlight {
            Self.protectInFlight(filename)
        }
        let tempURL = folder.appending(path: ".\(id.uuidString)-\(UUID().uuidString).tmp")
        let targetURL = folder.appending(path: filename)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try compressed.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: targetURL)
            }
            return filename
        } catch {
            if protectInFlight {
                Self.releaseInFlight(filename)
            }
            throw error
        }
    }

    static func saveRawSyncedData(_ data: Data, filename: String, in folder: URL = directory, replacingExisting: Bool = true) throws {
        guard data.count <= maxStoredBytes, !filename.contains("/"), !filename.contains("..") else {
            throw AttachmentError.tooLarge
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tempURL = folder.appending(path: ".sync-\(UUID().uuidString).tmp")
        let targetURL = folder.appending(path: filename)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try data.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if replacingExisting, FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
            _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: targetURL)
        }
    }

    /// Downsamples, compresses, and writes image data off `@MainActor`.
    /// Registers the destination filename as in-flight before writing so concurrent
    /// orphan pruning cannot delete it prior to payment commit.
    nonisolated static func saveImageDataAsync(
        _ data: Data,
        id: UUID = UUID(),
        in folder: URL = directory,
        protectInFlight: Bool = true
    ) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try saveImageData(data, id: id, in: folder, protectInFlight: protectInFlight)
        }.value
    }

    /// Loads and prepares a display-ready `UIImage` off `@MainActor`.
    nonisolated static func loadImageAsync(filename: String, in folder: URL = directory) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let data = loadData(filename: filename, in: folder),
                  let image = UIImage(data: data) else { return nil }
            return image.preparingForDisplay() ?? image
        }.value
    }

    static func loadData(filename: String, in folder: URL = directory) -> Data? {
        guard !filename.contains("/"), !filename.contains("..") else { return nil }
        return try? Data(contentsOf: folder.appending(path: filename))
    }

    static func delete(filename: String, in folder: URL = directory) {
        guard !filename.contains("/"), !filename.contains("..") else { return }
        InFlightRegistry.shared.clear(filename)
        try? FileManager.default.removeItem(at: folder.appending(path: filename))
    }

    static func deleteAll(in folder: URL = directory) throws {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    nonisolated static func listFilenames(in folder: URL = directory) -> [String] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return files.map(\.lastPathComponent).filter { !$0.hasPrefix(".") }
    }

    @discardableResult
    nonisolated static func removeUnprotectedFiles(_ filenames: [String], in folder: URL = directory) -> Int {
        removeUnprotectedFiles(filenames, in: folder, lease: nil)
    }

    @discardableResult
    nonisolated static func removeUnprotectedFiles(_ filenames: [String], in folder: URL, lease: PruneLease?) -> Int {
        var removed = 0
        for name in filenames {
            guard !name.contains("/"), !name.contains(".."), !name.hasPrefix(".") else { continue }
            let url = folder.appending(path: name)
            let didRemove: Bool
            if let lease {
                didRemove = lease.removeIfCurrent { InFlightRegistry.shared.removeIfUnprotected(url) }
            } else {
                didRemove = InFlightRegistry.shared.removeIfUnprotected(url)
            }
            if didRemove { removed += 1 }
        }
        return removed
    }

    /// Removes orphaned attachment files that are no longer referenced by any payment
    /// or protected as in-flight. Skips hidden `.tmp` staging files.
    static func pruneOrphans(keeping referenced: Set<String>, in folder: URL = directory) {
        let onDisk = listFilenames(in: folder)
        let candidates = onDisk.filter { !referenced.contains($0) }
        removeUnprotectedFiles(candidates, in: folder)
    }

    /// Downsamples directly from compressed bytes using ImageIO thumbnailing without
    /// allocating a full-resolution UIImage bitmap in memory.
    private static func downsampleToJPEG(from data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw AttachmentError.invalidImage
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw AttachmentError.invalidImage
        }
        let image = UIImage(cgImage: thumbnail)
        for quality in [CGFloat(0.75), 0.55, 0.35] {
            if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= maxStoredBytes {
                return jpeg
            }
        }
        throw AttachmentError.tooLarge
    }
}
