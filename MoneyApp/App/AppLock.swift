import Foundation
import LocalAuthentication
import Observation

/// A local UI gate, not encryption or an account.
@MainActor
@Observable
final class AppLock {
    static let shared = AppLock()
    static let storageKey = "appLockEnabled"

    enum Phase: Equatable {
        case disabled, unlocked, locked, enabling, disabling, unlocking
    }

    enum Failure: Equatable {
        case userCancel, biometryLockout, passcodeNotSet, systemCancel, other

        static func map(_ error: (any Error)?) -> Self {
            guard let error = error as? LAError else { return .other }
            switch error.code {
            case .userCancel, .userFallback: return .userCancel
            case .biometryLockout: return .biometryLockout
            case .passcodeNotSet: return .passcodeNotSet
            case .systemCancel, .appCancel: return .systemCancel
            default: return .other
            }
        }

        var message: LocalizedStringResource {
            switch self {
            case .userCancel: "Authentication cancelled. Tap Unlock to try again."
            case .biometryLockout: "Biometrics are locked. Try again with your device passcode."
            case .passcodeNotSet: "No device passcode is set. Set one in Settings and retry, or permanently erase Koppi's local data."
            case .systemCancel: "Authentication was interrupted. Tap Unlock to try again."
            case .other: "Authentication was not completed. Try again."
            }
        }
    }

    private(set) var phase: Phase
    private(set) var onboardingFinished: Bool
    private(set) var failure: Failure?
    var isEnabled: Bool {
        guard onboardingFinished else { return false }
        switch phase {
        case .disabled, .enabling: return false
        default: return true
        }
    }
    var isLocked: Bool { onboardingFinished && (phase == .locked || phase == .unlocking) }
    var isBusy: Bool { phase == .enabling || phase == .disabling || phase == .unlocking }
    private(set) var autoAttempted = false
    private(set) var isForeground = true
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var context: LAContext?
    @ObservationIgnored private let authenticateOverride: (@MainActor () async -> Bool)?

    init(defaults: UserDefaults = .standard, authenticate: (@MainActor () async -> Bool)? = nil) {
        self.defaults = defaults
        authenticateOverride = authenticate
        let finished = defaults.bool(forKey: "hasFinishedOnboarding")
        onboardingFinished = finished
        phase = finished && defaults.bool(forKey: Self.storageKey) ? .locked : .disabled
    }

    func updateOnboarding(_ finished: Bool) {
        guard finished != onboardingFinished else { return }
        onboardingFinished = finished
        invalidate()
        phase = finished && defaults.bool(forKey: Self.storageKey) ? .locked : .disabled
    }

    /// Invoke only after the durable erase succeeded. Never unlock on an erase error.
    func resetAfterErase() {
        defaults.removeObject(forKey: Self.storageKey)
        invalidate()
        phase = .disabled
    }

    private func invalidate() {
        generation &+= 1
        context?.invalidate()
        context = nil
        autoAttempted = false
        failure = nil
    }

    func foreground() {
        isForeground = true
    }

    func background() {
        guard isForeground else { return }
        isForeground = false
        invalidate()
        phase = onboardingFinished && defaults.bool(forKey: Self.storageKey) ? .locked : .disabled
    }

    func automaticUnlock() async {
        guard isForeground, isLocked, phase == .locked, !autoAttempted else { return }
        _ = await unlock()
    }

    @discardableResult
    func unlock() async -> Bool {
        guard isForeground, isLocked, phase == .locked else { return false }
        autoAttempted = true
        return await perform(pending: .unlocking, success: .unlocked, failurePhase: .locked)
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        guard onboardingFinished, isForeground else { return false }
        if enabled, phase == .disabled {
            return await perform(pending: .enabling, success: .unlocked, failurePhase: .disabled)
        }
        if !enabled, phase == .unlocked {
            return await perform(pending: .disabling, success: .disabled, failurePhase: .unlocked)
        }
        return false
    }

    private func perform(pending: Phase, success: Phase, failurePhase: Phase) async -> Bool {
        generation &+= 1
        let ticket = generation
        phase = pending
        failure = nil
        let accepted: Bool
        var reason: Failure?
        if let authenticateOverride {
            accepted = await authenticateOverride()
            if !accepted { reason = .other }
        } else {
            let request = LAContext()
            context = request
            var error: NSError?
            if request.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
                do {
                    accepted = try await request.evaluatePolicy(.deviceOwnerAuthentication,
                        localizedReason: String(localized: "Authenticate to protect your finances."))
                    if !accepted { reason = .other }
                } catch {
                    accepted = false
                    reason = Failure.map(error)
                }
            } else {
                accepted = false
                reason = Failure.map(error)
            }
        }
        guard ticket == generation, isForeground, onboardingFinished else { return false }
        context = nil
        phase = accepted ? success : failurePhase
        failure = reason
        if accepted, pending == .enabling || pending == .disabling {
            defaults.set(pending == .enabling, forKey: Self.storageKey)
        }
        return accepted
    }
}
