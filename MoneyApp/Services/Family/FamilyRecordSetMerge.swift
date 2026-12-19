import Foundation

/// Resolve complete known versions. Raw fetch batches must be assembled and
/// persisted separately before passing them here. No wall-clock tie-breaking.
enum FamilyRecordSetMerge {
    struct Conflict: Codable, Equatable, Sendable {
        let key: FamilyRecordKey
        let base: FamilyRecordState<FamilyRecordBody>
        let local: FamilyRecordState<FamilyRecordBody>
        let remote: FamilyRecordState<FamilyRecordBody>
    }

    enum Outcome: Sendable {
        case merged(records: FamilyRecordSet, snapshot: MoneySnapshot)
        case conflicts([Conflict])
    }

    static func resolve(
        base: FamilyRecordSet?,
        local: FamilyRecordSet,
        remote: FamilyRecordSet,
        preservingLocal ledger: FamilyLedgerStorage.Opened? = nil
    ) throws -> Outcome {
        let spaceID = local.spaceID
        guard remote.spaceID == spaceID,
              base.map({ $0.spaceID == spaceID }) ?? true,
              ledger.map({ $0.spaceID == spaceID }) ?? true else {
            throw FamilyRecordError.wrongSpaceOrKey
        }
        let baseRecords = base?.records ?? [:]
        let keys = Set(baseRecords.keys).union(local.records.keys).union(remote.records.keys)
        var merged: [FamilyRecord] = []
        var conflicts: [Conflict] = []
        for key in keys.sorted(by: { $0.recordName < $1.recordName }) {
            let before = state(baseRecords[key])
            let mine = state(local.records[key])
            let theirs = state(remote.records[key])
            switch FamilyRecordMerge.resolve(base: before, local: mine, remote: theirs) {
            case .resolved(.absent): break
            case .resolved(.tombstone):
                merged.append(FamilyRecord(spaceID: spaceID, body: .tombstone(key)))
            case .resolved(.live(let value)):
                merged.append(FamilyRecord(spaceID: spaceID, body: value))
            case .conflict:
                conflicts.append(Conflict(key: key, base: before, local: mine, remote: theirs))
            }
        }
        // Never expose or apply a partially merged ledger if even one
        // conflict remains, or if cross-record financial validation fails.
        guard conflicts.isEmpty else { return .conflicts(conflicts) }
        let records = try FamilyRecordSet(spaceID: spaceID, records: merged)
        let snapshot = try FamilyRecordCodec.snapshot(from: records, preservingLocal: ledger)
        return .merged(records: records, snapshot: snapshot)
    }

    /// Produce a reviewed resolution from the same exact base/local/server
    /// versions. Automatic nonconflicting edits are preserved. Every
    /// divergent choice is explicit; absence never means deletion, and no
    /// known tombstoned identity may be resurrected.
    static func resolveReview(base: FamilyRecordSet, local: FamilyRecordSet,
                              remote: FamilyRecordSet, choices: [FamilyRecordKey: FamilyResolutionChoice],
                              preservingLocal ledger: FamilyLedgerStorage.Opened) throws -> (FamilyRecordSet, MoneySnapshot, [Conflict]) {
        let spaceID = local.spaceID
        guard base.spaceID == spaceID, remote.spaceID == spaceID, ledger.spaceID == spaceID,
              !choices.isEmpty else { throw FamilySyncQueueError.invalidResolution }
        let keys = Set(base.records.keys).union(local.records.keys).union(remote.records.keys)
        guard Set(choices.keys).isSubset(of: keys) else { throw FamilySyncQueueError.invalidResolution }
        var result: [FamilyRecord] = []
        var evidence: [Conflict] = []
        for key in keys.sorted(by: { $0.recordName < $1.recordName }) {
            let before = state(base.records[key])
            let mine = state(local.records[key])
            let theirs = state(remote.records[key])
            let selected: FamilyRecordState<FamilyRecordBody>
            if let choice = choices[key] {
                guard mine != theirs else { throw FamilySyncQueueError.invalidResolution }
                switch choice {
                case .keepLocal: selected = mine
                case .keepRemote: selected = theirs
                case .tombstone:
                    guard key.canTombstone, mine != .absent || theirs != .absent else {
                        throw FamilySyncQueueError.invalidResolution
                    }
                    selected = .tombstone
                }
                // A reviewed discard requires the explicit tombstone choice
                // if the selected side lacks a record.
                guard selected != .absent else { throw FamilySyncQueueError.invalidResolution }
                evidence.append(Conflict(key: key, base: before, local: mine, remote: theirs))
            } else {
                switch FamilyRecordMerge.resolve(base: before, local: mine, remote: theirs) {
                case .resolved(let value): selected = value
                case .conflict: throw FamilySyncQueueError.invalidResolution
                }
            }
            if before == .tombstone || mine == .tombstone || theirs == .tombstone {
                guard selected == .tombstone else { throw FamilyRecordError.inconsistentDeletion }
            }
            switch selected {
            case .absent: break
            case .tombstone:
                guard key.canTombstone else { throw FamilyRecordError.invalidTombstone }
                result.append(FamilyRecord(spaceID: spaceID, body: .tombstone(key)))
            case .live(let body):
                guard body.key == key else { throw FamilyRecordError.wrongSpaceOrKey }
                result.append(FamilyRecord(spaceID: spaceID, body: body))
            }
        }
        let records = try FamilyRecordSet(spaceID: spaceID, records: result)
        let snapshot = try FamilyRecordCodec.snapshot(from: records, preservingLocal: ledger)
        return (records, snapshot, evidence)
    }

    private static func state(_ record: FamilyRecord?) -> FamilyRecordState<FamilyRecordBody> {
        guard let body = record?.body else { return .absent }
        return body.isTombstone ? .tombstone : .live(body)
    }
}
