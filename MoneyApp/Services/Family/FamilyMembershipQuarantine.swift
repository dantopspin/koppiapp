import Foundation

/// A confirmed loss of membership is never an instruction to erase money or
/// replay old edits after re-invitation. The journal blocks all ordinary
/// reads/edits/sends across relaunches. Retained files are recovery evidence,
/// not an app-accessible shared ledger.
struct FamilyMembershipQuarantine: Sendable {
    private struct Marker: Codable {
        let version: Int
        let binding: FamilyZoneBinding
        let accountBinding: String
        let containerID: String
    }

    let scope: FamilySpaceScope
    let containerID: String
    let root: URL

    private var url: URL {
        root.appending(path: scope.storageBinding, directoryHint: .isDirectory)
            .appending(path: "membership-quarantine-v1", directoryHint: .isDirectory)
            .appending(path: scope.spaceID.uuidString.lowercased() + ".json")
    }

    func isQuarantined(_ binding: FamilyZoneBinding) throws -> Bool {
        guard binding.database == .participantShared, binding.spaceID == scope.spaceID else {
            throw FamilySyncQueueError.wrongZone
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return false }
        catch CocoaError.fileNoSuchFile { return false }
        let marker = try JSONDecoder().decode(Marker.self, from: data)
        guard marker.version == 1, marker.binding == binding, marker.accountBinding == scope.storageBinding,
              marker.containerID == containerID else { throw FamilyCloudTransportError.accessDenied }
        return true
    }

    func mark(_ binding: FamilyZoneBinding) throws {
        if try isQuarantined(binding) { return }
        let marker = Marker(version: 1, binding: binding, accountBinding: scope.storageBinding, containerID: containerID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(marker).write(to: url, options: [.atomic, .completeFileProtection])
    }
}
