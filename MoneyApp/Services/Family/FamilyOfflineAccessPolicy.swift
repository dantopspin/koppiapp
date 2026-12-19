import Foundation

/// No persistent membership credential. A foreground-authorized session may
/// continue locally during confirmed connectivity loss for at most 24 hours;
/// reconnect/account-change forces live verification before another upload.
struct FamilyOfflineAccessLease: Sendable {
    enum Role: Sendable, Equatable { case owner, editor, viewer }
    let role: Role
    let verifiedAt: ContinuousClock.Instant
    static let maximumAge: Duration = .seconds(24 * 60 * 60)

    func permitsRead(now: ContinuousClock.Instant, offline: Bool) -> Bool {
        let elapsed = verifiedAt.duration(to: now)
        return offline && elapsed >= .zero && elapsed < Self.maximumAge
    }

    func permitsWrite(now: ContinuousClock.Instant, offline: Bool) -> Bool {
        role != .viewer && permitsRead(now: now, offline: offline)
    }
}
