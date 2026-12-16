import UIKit

/// A receipt capture is a one-shot presentation, never a source of automatic
/// ledger entries. A new request has a new identity even for the same camera.
struct ReceiptCameraRequest: Identifiable, Equatable, Sendable {
    enum Mode: Equatable, Sendable { case photo, document }

    let id = UUID()
    let mode: Mode

    func matches(_ current: Self?) -> Bool { current?.id == id }
}

enum ReceiptCameraOutcome: Sendable {
    case image(Data)
    case cancelled
    case failed
    case multiplePages

    static func documentPageError(count: Int) -> Self? {
        if count == 1 { return nil }
        return count > 1 ? .multiplePages : .failed
    }
}

/// Shared one-shot delivery for the two native camera controllers. Keep the
/// presentation alive during encoding, and ignore callbacks after dismantling.
@MainActor
final class ReceiptCameraDelivery {
    private let onFinish: @MainActor (ReceiptCameraOutcome) -> Void
    private var finished = false
    private var encoding = false

    init(onFinish: @escaping @MainActor (ReceiptCameraOutcome) -> Void) {
        self.onFinish = onFinish
    }

    func encode(_ image: UIImage) {
        guard !finished, !encoding else { return }
        encoding = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: ReceiptCameraOutcome
            if let data = image.jpegData(compressionQuality: 0.9) {
                result = .image(data)
            } else {
                result = .failed
            }
            await self?.finish(result)
        }
    }

    func finish(_ outcome: ReceiptCameraOutcome) {
        guard !finished else { return }
        finished = true
        onFinish(outcome)
    }

    func invalidate() { finished = true }
}
