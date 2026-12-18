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

    private static func state(_ record: FamilyRecord?) -> FamilyRecordState<FamilyRecordBody> {
        guard let body = record?.body else { return .absent }
        return body.isTombstone ? .tombstone : .live(body)
    }
}
