import Foundation

/// How a payment is being added. Type is the default; Say and Snap open sheets.
enum CaptureMode: String, CaseIterable, Identifiable, Hashable {
    case type, say, snap

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .type: "Type it"
        case .say: "Say it"
        case .snap: "Snap it"
        }
    }

    var systemImage: String {
        switch self {
        case .type: "keyboard"
        case .say: "mic"
        case .snap: "camera"
        }
    }
}
