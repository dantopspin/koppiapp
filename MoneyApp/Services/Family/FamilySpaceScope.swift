import CryptoKit
import Foundation

/// A local namespace for a Family ledger. Account identity must come from the
/// current CloudKit account, not from a display name or a stored preference.
/// This is a filesystem isolation key, NOT evidence of CloudKit membership.
struct FamilySpaceScope: Hashable, Sendable {
    let spaceID: UUID
    private let accountNamespace: String
    var storageBinding: String { accountNamespace }

    enum ScopeError: Error, Equatable {
        case missingAccountIdentity
    }

    init(spaceID: UUID, accountIdentifier: String) throws {
        guard !accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScopeError.missingAccountIdentity
        }
        self.spaceID = spaceID
        // Namespace components are never raw user or server-controlled paths.
        self.accountNamespace = Self.namespaceHash(accountIdentifier)
    }

    static func namespaceHash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Separate from MoneySnapshot.directory and the personal App Group.
    static var defaultRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: "Koppi", directoryHint: .isDirectory)
            .appending(path: "FamilySpaces-v1", directoryHint: .isDirectory)
    }

    func ledgerDirectory(in root: URL) -> URL {
        root.appending(path: accountNamespace, directoryHint: .isDirectory)
            .appending(path: spaceID.uuidString.lowercased(), directoryHint: .isDirectory)
    }
}
