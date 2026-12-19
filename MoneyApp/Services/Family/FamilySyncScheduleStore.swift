@preconcurrency import CloudKit
import Foundation

/// Persist only scheduling metadata, never a second financial outbox.
struct FamilySyncSchedule: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case idle, retry, needsAttention, authorizationRequired, revoked }
    var status: Status = .idle
    var failures = 0
    var nextAttempt: Date?
    var lastSuccess: Date?

    func due(at now: Date, explicitRetry: Bool, authorizationTrigger: Bool) -> Bool {
        switch status {
        case .idle: return true
        case .retry: return nextAttempt.map { now >= $0 } ?? false
        case .needsAttention: return explicitRetry
        case .authorizationRequired: return authorizationTrigger || explicitRetry
        case .revoked: return false
        }
    }

    mutating func succeeded(now: Date) {
        status = .idle
        failures = 0
        nextAttempt = nil
        lastSuccess = now
    }

    mutating func failed(_ error: Error, now: Date, jitter: Double) {
        failures = min(failures, 1_000) + 1
        nextAttempt = nil
        var code: CKError.Code?
        var retryAfter: TimeInterval?
        if let cloud = error as? CKError {
            code = cloud.code
            retryAfter = cloud.retryAfterSeconds
        } else if let transport = error as? FamilyCloudTransportError {
            switch transport {
            case .membershipRevoked: status = .revoked; return
            case .accessDenied, .accountUnavailable, .closed:
                status = .authorizationRequired; return
            case .busy:
                status = .retry; nextAttempt = now.addingTimeInterval(2); return
            case .incompleteSend, .incompleteRemote:
                status = .retry
                nextAttempt = now.addingTimeInterval(min(300, pow(2, Double(min(failures, 8)))))
                return
            case .cloudFailure(let raw, let after):
                code = CKError.Code(rawValue: raw)
                retryAfter = after
            default: status = .needsAttention; return
            }
        } else {
            status = .needsAttention
            return
        }
        guard let code else { status = .needsAttention; return }
        if code == .accountTemporarilyUnavailable {
            status = .authorizationRequired
            return
        }
        switch FamilyCloudRetryPolicy.action(code: code, failures: failures, retryAfter: retryAfter, jitter: jitter) {
        case .retry(let delay):
            status = .retry; nextAttempt = now.addingTimeInterval(delay)
        case .reconcile:
            status = .retry
            nextAttempt = now.addingTimeInterval(min(300, pow(2, Double(min(failures, 8)))))
        case .reauthorize:
            status = .authorizationRequired
        case .needsAttention:
            status = .needsAttention
        }
    }
}

struct FamilySyncScheduleStore: Sendable {
    private struct Envelope: Codable {
        let version: Int
        let accountBinding: String
        let containerID: String
        let binding: FamilyZoneBinding
        let schedule: FamilySyncSchedule
    }
    let scope: FamilySpaceScope
    let containerID: String
    let binding: FamilyZoneBinding
    let root: URL

    var fileURL: URL {
        root.appending(path: scope.storageBinding, directoryHint: .isDirectory)
            .appending(path: "sync-schedule-v1", directoryHint: .isDirectory)
            .appending(path: FamilySpaceScope.namespaceHash(containerID), directoryHint: .isDirectory)
            .appending(path: binding.spaceID.uuidString.lowercased() + ".json")
    }

    func load() throws -> FamilySyncSchedule {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return FamilySyncSchedule() }
        catch CocoaError.fileNoSuchFile { return FamilySyncSchedule() }
        let stored = try JSONDecoder().decode(Envelope.self, from: data)
        guard stored.version == 1, stored.binding == binding, stored.accountBinding == scope.storageBinding,
              stored.containerID == containerID, binding.spaceID == scope.spaceID,
              stored.schedule.failures >= 0, stored.schedule.failures <= 1001,
              (stored.schedule.status == .retry) == (stored.schedule.nextAttempt != nil),
              stored.schedule.nextAttempt?.timeIntervalSinceReferenceDate.isFinite ?? true
        else { throw FamilyCloudTransportError.accessDenied }
        return stored.schedule
    }

    func save(_ schedule: FamilySyncSchedule) throws {
        guard binding.spaceID == scope.spaceID else { throw FamilySyncQueueError.wrongZone }
        let envelope = Envelope(version: 1, accountBinding: scope.storageBinding, containerID: containerID,
                                binding: binding, schedule: schedule)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(envelope).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
