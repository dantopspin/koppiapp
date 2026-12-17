import SwiftUI
import UIKit
import VisionKit

/// Manual system camera, including the fallback for devices without document scanning.
struct ReceiptPhotoCamera: UIViewControllerRepresentable {
    let onFinish: @MainActor (ReceiptCameraOutcome) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            let delivery = context.coordinator.delivery
            Task { @MainActor in delivery.finish(.failed) }
            return picker
        }
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) { }
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }
    static func dismantleUIViewController(_ controller: UIImagePickerController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.delivery.invalidate()
    }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let delivery: ReceiptCameraDelivery

        init(onFinish: @escaping @MainActor (ReceiptCameraOutcome) -> Void) {
            delivery = ReceiptCameraDelivery(onFinish: onFinish)
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let image = info[.originalImage] as? UIImage else {
                delivery.finish(.failed)
                return
            }
            delivery.encode(image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            delivery.finish(.cancelled)
        }
    }
}

/// Native document framing, edge correction and retake. Receipt OCR still
/// consumes exactly one image; never silently discard other scanned pages.
struct ReceiptDocumentCamera: UIViewControllerRepresentable {
    let onFinish: @MainActor (ReceiptCameraOutcome) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) { }
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }
    static func dismantleUIViewController(_ controller: VNDocumentCameraViewController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.delivery.invalidate()
    }

    @MainActor
    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let delivery: ReceiptCameraDelivery

        init(onFinish: @escaping @MainActor (ReceiptCameraOutcome) -> Void) {
            delivery = ReceiptCameraDelivery(onFinish: onFinish)
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pageCount = scan.pageCount
            let page = pageCount == 1 ? scan.imageOfPage(at: 0) : nil
            MainActor.assumeIsolated {
                if let error = ReceiptCameraOutcome.documentPageError(count: pageCount) {
                    delivery.finish(error)
                    return
                }
                guard let page else {
                    delivery.finish(.failed)
                    return
                }
                delivery.encode(page)
            }
        }

        nonisolated func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            MainActor.assumeIsolated {
                delivery.finish(.cancelled)
            }
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            MainActor.assumeIsolated {
                delivery.finish(.failed)
            }
        }
    }
}
