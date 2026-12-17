import Foundation
import Vision
import ImageIO

/// On-device text recognition (Vision) for a receipt photo. Nothing leaves the phone.
enum ReceiptReader {
    @MainActor
    static func authorizeScan(lookup: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() }) async throws {
        try await PurchaseManager.requireActivePro(lookup: lookup)
    }

    private nonisolated static func downsample(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2400,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return output as Data
    }

    static func read(imageData: Data, fractionDigits: Int) async throws -> (reading: ReceiptReading, attachment: Data) {
        // No paywall yet, so test builds read without Pro.
        #if !DEBUG
        try await authorizeScan()
        #endif
        try Task.checkCancellation()
        let (lines, normalized) = try await recognizedLines(imageData: imageData)
        // The attachment store downscales to 1600 px. Keep the smaller source
        // while the review sheet is open, reusing the 2400 px OCR copy if possible.
        let reading = ReceiptParser.parse(lines: lines, fractionDigits: fractionDigits)
        return (reading, normalized.count < imageData.count ? normalized : imageData)
    }

    /// Reuse the same on-device OCR and entitlement boundary. Subscription
    /// screenshots are transient; only a reviewed bill draft is returned.
    static func readSubscription(imageData: Data, today: Date, calendar: Calendar) async throws -> SubscriptionScreenshotDraft? {
        try await authorizeScan()
        let (lines, _) = try await recognizedLines(imageData: imageData)
        try await authorizeScan()
        try Task.checkCancellation()
        return SubscriptionScreenshotDraft.parse(lines: lines, today: today, calendar: calendar)
    }

    private static func recognizedLines(imageData: Data) async throws -> ([String], Data) {
        try Task.checkCancellation()
        let normalized = try await Task.detached(priority: .userInitiated) {
            try downsample(imageData)
        }.value
        try Task.checkCancellation()
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let observations = try await request.perform(on: normalized)
        try Task.checkCancellation()
        return (observations.compactMap { $0.topCandidates(1).first?.string }, normalized)
    }

}
