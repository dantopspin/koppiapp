import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilySystemSharingGateTests {
    private var owner: FamilyZoneBinding {
        FamilyZoneBinding(spaceID: UUID(), database: .ownerPrivate, ownerRecordName: "owner")
    }

    @Test func nativeControllerExcludesOtherReservations() throws {
        var gate = FamilyCloudSession.SystemSharingGate()
        let binding = owner
        let ticket = try gate.reserve(binding)
        #expect(gate.isReserved)
        #expect(gate.matches(ticket))
        #expect(throws: FamilyCloudTransportError.busy) { try gate.reserve(binding) }
        gate.release(ticket)
        #expect(!gate.isReserved)
    }

    @Test func oldCallbackCannotReleaseNewControllerForSameSpace() throws {
        var gate = FamilyCloudSession.SystemSharingGate()
        let binding = owner
        let old = try gate.reserve(binding)
        gate.release(old)
        let current = try gate.reserve(binding)
        #expect(old != current)
        gate.release(old)
        #expect(gate.matches(current))
        gate.invalidate()
        #expect(!gate.matches(current))
    }

    @Test func participantCannotReserveOwnerController() {
        var gate = FamilyCloudSession.SystemSharingGate()
        let participant = FamilyZoneBinding(spaceID: UUID(), database: .participantShared, ownerRecordName: "other")
        #expect(throws: FamilyCloudTransportError.accessDenied) { try gate.reserve(participant) }
        #expect(!gate.isReserved)
    }
}
