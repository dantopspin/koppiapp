import AppIntents
import Foundation
import Observation

/// Navigation only. No amount, merchant, account, recording or ledger write
/// crosses the system-control boundary.
enum CaptureLaunchTarget: String, AppEnum, Sendable {
    case type, say, snap

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Capture mode" }
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.type: "Type it", .say: "Say it", .snap: "Snap it"]
    }
}

/// In-process mailbox for cold/warm app launches. OpenIntent runs in the
/// foreground app; no persisted request can replay after a later launch.
@MainActor
@Observable
final class CaptureLaunchMailbox {
    static let shared = CaptureLaunchMailbox()
    struct Request: Equatable {
        let id = UUID()
        let target: CaptureLaunchTarget
    }
    private(set) var pending: Request?

    func submit(_ target: CaptureLaunchTarget) { pending = Request(target: target) }
    func take() -> CaptureLaunchTarget? {
        let target = pending?.target
        pending = nil
        return target
    }
}

struct OpenCaptureIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Koppi capture"
    static let openAppWhenRun = true

    @Parameter(title: "Capture mode")
    var target: CaptureLaunchTarget

    init() {}
    init(target: CaptureLaunchTarget) { self.target = target }

    @MainActor
    func perform() async throws -> some IntentResult {
        CaptureLaunchMailbox.shared.submit(target)
        return .result()
    }
}
