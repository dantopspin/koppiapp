@preconcurrency import CloudKit
import Foundation

/// Engine state is auxiliary. The ledger's atomic checkpoint is the only
/// authority for pending mutations. Never reuse a private cursor for a shared
/// database (or another account/container).
struct FamilyCloudEngineStateStore: Sendable {
    enum StateError: Error { case invalidNamespace, invalidState }
    private struct Envelope: Codable {
        let version: Int
        let accountBinding: String
        let containerID: String
        let database: FamilyZoneBinding.Database
        let serialization: CKSyncEngine.State.Serialization
    }

    let accountBinding: String
    let containerID: String
    let database: FamilyZoneBinding.Database
    let fileURL: URL

    init(accountBinding: String, containerID: String,
         database: FamilyZoneBinding.Database, root: URL) throws {
        guard accountBinding.utf8.count == 64,
              accountBinding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !containerID.isEmpty else { throw StateError.invalidNamespace }
        self.accountBinding = accountBinding
        self.containerID = containerID
        self.database = database
        self.fileURL = root.appending(path: accountBinding, directoryHint: .isDirectory)
            .appending(path: "engine-state-v1", directoryHint: .isDirectory)
            .appending(path: FamilySpaceScope.namespaceHash(containerID), directoryHint: .isDirectory)
            .appending(path: database.rawValue + ".json")
    }

    func load() throws -> CKSyncEngine.State.Serialization? {
        let bytes: Data
        do { bytes = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard envelope.version == 1, envelope.accountBinding == accountBinding,
              envelope.containerID == containerID, envelope.database == database else {
            throw StateError.invalidState
        }
        return envelope.serialization
    }

    /// Loads auxiliary engine state, quarantining and falling back to `nil` if
    /// the persisted cursor file is corrupt or unreadable so `CKSyncEngine` can
    /// rehydrate cleanly from remote without permanently blocking uploads.
    func loadRecoveringCorruption() -> CKSyncEngine.State.Serialization? {
        do {
            return try load()
        } catch {
            quarantineCorruptFile()
            return nil
        }
    }

    private func quarantineCorruptFile() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let quarantinedURL = fileURL.deletingLastPathComponent()
            .appending(path: fileURL.lastPathComponent + ".corrupt-" + UUID().uuidString)
        if (try? FileManager.default.moveItem(at: fileURL, to: quarantinedURL)) == nil {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func save(_ serialization: CKSyncEngine.State.Serialization) throws {
        let envelope = Envelope(version: 1, accountBinding: accountBinding, containerID: containerID,
                                database: database, serialization: serialization)
        let bytes = try JSONEncoder().encode(envelope)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
        try bytes.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
