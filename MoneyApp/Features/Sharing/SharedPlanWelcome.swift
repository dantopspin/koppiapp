import Foundation

/// Shown once, right after accepting a shared-plan invitation.
struct SharedPlanWelcome: Identifiable, Equatable {
    /// The person who invited them, when iCloud shares their name.
    let ownerName: String?
    var id: String { ownerName ?? "shared-plan" }
}
