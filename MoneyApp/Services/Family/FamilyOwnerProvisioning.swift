import Foundation

/// A crash-recoverable creation intent, persisted before any local ledger or
/// network mutation. It contains no Personal snapshot and never recreates a
/// stopped share. Use one FamilyCloudSession per account/root.
struct FamilyOwnerProvisioning: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case preparing, ready, stopping, stopped }
    let version: Int
    let spaceID: UUID
    let accountBinding: String
    let containerID: String
    let currencyCode: String
    let createdAt: Date
    let calendar: Calendar
    private(set) var phase: Phase

    init(spaceID: UUID, accountBinding: String, containerID: String, currencyCode: String,
         createdAt: Date, calendar: Calendar) {
        self.version = 1
        self.spaceID = spaceID
        self.accountBinding = accountBinding
        self.containerID = containerID
        self.currencyCode = currencyCode
        self.createdAt = createdAt
        self.calendar = calendar
        self.phase = .preparing
    }

    mutating func advance(to next: Phase) throws {
        if phase == next { return }
        switch (phase, next) {
        case (.preparing, .ready), (.ready, .stopping), (.stopping, .stopped):
            phase = next
        default: throw FamilyShareLifecycleError.invalidProvisioning
        }
    }
}

enum FamilyShareLifecycleError: Error, Equatable, Sendable {
    case invalidProvisioning
    case existingSpace
    case notReady
    case stopped
    case unexpectedShare
    case invalidInvitation
    case participantNotFound
    case cannotRemoveOwner
    case incompleteMutation
    case unsupportedZone
}

/// Independent from the ledger directory: creating the intent must not make
/// FamilyLedgerStorage think its previously empty directory is an old ledger.
struct FamilyOwnerProvisioningStore: Sendable {
    let scope: FamilySpaceScope
    let containerID: String
    let root: URL

    private var directory: URL {
        root.appending(path: scope.storageBinding, directoryHint: .isDirectory)
            .appending(path: "owner-provisioning-v1", directoryHint: .isDirectory)
    }

    var fileURL: URL { directory.appending(path: scope.spaceID.uuidString.lowercased() + ".json") }

    func load() throws -> FamilyOwnerProvisioning? {
        let bytes: Data
        do { bytes = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
        let intent = try JSONDecoder().decode(FamilyOwnerProvisioning.self, from: bytes)
        try validate(intent)
        return intent
    }

    func create(currencyCode: String, now: Date, calendar: Calendar) throws -> FamilyOwnerProvisioning {
        guard try load() == nil,
              !FileManager.default.fileExists(atPath: scope.ledgerDirectory(in: root).path()) else {
            throw FamilyShareLifecycleError.existingSpace
        }
        let intent = FamilyOwnerProvisioning(spaceID: scope.spaceID, accountBinding: scope.storageBinding,
            containerID: containerID, currencyCode: currencyCode, createdAt: now, calendar: calendar)
        try write(intent)
        return intent
    }

    /// Called only after a full verified owner restore. The creation metadata
    /// is not a source of plan/calendar truth for restored ledgers.
    func adoptRestored(currencyCode: String, now: Date, archive: Bool) throws -> FamilyOwnerProvisioning {
        guard try load() == nil else { throw FamilyShareLifecycleError.existingSpace }
        var intent = FamilyOwnerProvisioning(spaceID: scope.spaceID, accountBinding: scope.storageBinding,
            containerID: containerID, currencyCode: currencyCode, createdAt: now,
            calendar: Calendar(identifier: .gregorian))
        try intent.advance(to: .ready)
        if archive {
            try intent.advance(to: .stopping)
            try intent.advance(to: .stopped)
        }
        try write(intent)
        return intent
    }

    func advance(_ intent: FamilyOwnerProvisioning, to next: FamilyOwnerProvisioning.Phase) throws -> FamilyOwnerProvisioning {
        guard try load() == intent else { throw FamilyShareLifecycleError.invalidProvisioning }
        var updated = intent
        try updated.advance(to: next)
        try write(updated)
        return updated
    }

    /// Enumerate only validated intent IDs; never silently skip corrupt state.
    func list() throws -> [FamilyOwnerProvisioning] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path()) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch CocoaError.fileNoSuchFile { return [] }
        return try names.filter { $0.hasSuffix(".json") }.sorted().map { name in
            guard let id = UUID(uuidString: String(name.dropLast(5))),
                  id.uuidString.lowercased() + ".json" == name else { throw FamilyShareLifecycleError.invalidProvisioning }
            let bytes = try Data(contentsOf: directory.appending(path: name))
            let entry = try JSONDecoder().decode(FamilyOwnerProvisioning.self, from: bytes)
            guard entry.spaceID == id else { throw FamilyShareLifecycleError.invalidProvisioning }
            try validateAccount(entry)
            return entry
        }
    }

    private func validateAccount(_ intent: FamilyOwnerProvisioning) throws {
        guard intent.version == 1, intent.accountBinding == scope.storageBinding,
              intent.containerID == containerID, intent.currencyCode.utf8.count == 3,
              intent.currencyCode.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw FamilyShareLifecycleError.invalidProvisioning
        }
    }

    private func validate(_ intent: FamilyOwnerProvisioning) throws {
        try validateAccount(intent)
        guard intent.spaceID == scope.spaceID else { throw FamilyShareLifecycleError.invalidProvisioning }
    }

    private func write(_ intent: FamilyOwnerProvisioning) throws {
        try validate(intent)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(intent).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
