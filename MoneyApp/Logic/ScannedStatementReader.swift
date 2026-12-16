import Foundation
import CoreGraphics
import PDFKit
import Vision
import ImageIO
import UniformTypeIdentifiers

/// Local-only fallback for image-only statements. A digital statement rejected
/// by the original parser is never retried as OCR.
enum ScannedStatementReader {
    static let maximumPages = 12
    static let maximumPixelDimension = 2400
    static let minimumConfidence: Float = 0.90
    private static let maximumObservations = 4_000
    private static let maximumTokens = 30_000
    private static let invalid = PDFStatementImporter.ImportError.unsupportedTable

    struct Word {
        let text: String
        let normalizedBounds: CGRect
        let confidence: Float
    }

    static func extractStatementText(_ data: Data) throws -> String {
        do {
            return try PDFStatementLayout.extractStatementText(data)
        } catch PDFStatementImporter.ImportError.scannedOrMissingText {
            // Only missing text may enter the OCR path.
        }
        guard data.count <= OFXImporter.maximumBytes else { throw PDFStatementImporter.ImportError.tooLarge }
        guard let document = PDFDocument(data: data), document.pageCount > 0 else {
            throw PDFStatementImporter.ImportError.unreadable
        }
        guard !document.isLocked else { throw PDFStatementImporter.ImportError.locked }
        guard document.pageCount <= maximumPages else { throw PDFStatementImporter.ImportError.tooLarge }

        // Never discard authoritative digital text, or trust an incomplete
        // OCR result on a mixed scanned/digital document.
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), page.rotation == 0,
                  (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw invalid
            }
        }

        var pages: [[PDFStatementLayout.Token]] = []
        var tokenCount = 0
        var textBytes = 0
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let tokens = try autoreleasepool { () -> [PDFStatementLayout.Token] in
                guard let page = document.page(at: index), let reference = page.pageRef else { throw invalid }
                let image = try rasterize(reference)
                let words = try recognize(image)
                return try validatedTokens(words, pageAspect: CGFloat(image.height) / CGFloat(image.width))
            }
            guard tokens.count <= maximumTokens - tokenCount else {
                throw PDFStatementImporter.ImportError.tooLarge
            }
            tokenCount += tokens.count
            for token in tokens {
                textBytes += token.text.utf8.count + 1
                guard textBytes <= PDFStatementImporter.maximumTextBytes else {
                    throw PDFStatementImporter.ImportError.tooLarge
                }
            }
            pages.append(tokens)
        }
        return try validatedStatement(pages)
    }

    /// Read one complete JPEG/PNG statement from Files. No photo-library
    /// permission or receipt scan entitlement is needed for statement import.
    static func extractImageStatementText(_ data: Data) throws -> String {
        try Task.checkCancellation()
        let image = try decodeStatementImage(data)
        let words = try recognize(image)
        let tokens = try validatedTokens(words, pageAspect: CGFloat(image.height) / CGFloat(image.width))
        return try validatedStatement([tokens])
    }

    static func decodeStatementImage(_ data: Data) throws -> CGImage {
        guard data.count <= OFXImporter.maximumBytes else { throw PDFStatementImporter.ImportError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1, let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type == .jpeg || type == .png,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 12_000, height <= 12_000,
              width <= 40_000_000 / height else { throw invalid }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary),
              image.width > 0, image.height > 0,
              max(image.width, image.height) <= maximumPixelDimension,
              (0.35...3.0).contains(CGFloat(image.height) / CGFloat(image.width)) else { throw invalid }
        // Flatten transparency so invisible RGB data cannot become OCR text.
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw invalid }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        guard let flattened = context.makeImage() else { throw invalid }
        return flattened
    }

    /// OCR is held to a higher standard than digital text. Require at least
    /// two transactions and a consistent running balance across all pages.
    static func validatedStatement(_ pages: [[PDFStatementLayout.Token]]) throws -> String {
        let canonical = try PDFStatementLayout.reconstruct(pages, requireVerifiedBalances: true)
        _ = try PDFStatementImporter.parse(canonical)
        return canonical
    }

    /// A low-confidence word invalidates the entire page; dropping a word
    /// could turn an expense into income or hide a transaction.
    static func validatedTokens(_ words: [Word], pageAspect: CGFloat) throws -> [PDFStatementLayout.Token] {
        guard !words.isEmpty, words.count <= maximumTokens,
              pageAspect.isFinite, (0.35...3.0).contains(pageAspect) else { throw invalid }
        let width: CGFloat = 612
        let height = width * pageAspect
        return try words.map { word in
            let box = word.normalizedBounds
            guard word.confidence.isFinite, (minimumConfidence...1).contains(word.confidence),
                  !word.text.isEmpty, !word.text.contains(where: { $0.isWhitespace || $0 == "\0" }),
                  box.minX.isFinite, box.minY.isFinite, box.maxX.isFinite, box.maxY.isFinite,
                  box.width > 0, box.height > 0, box.minX >= 0, box.minY >= 0,
                  box.maxX <= 1, box.maxY <= 1 else { throw invalid }
            return PDFStatementLayout.Token(text: word.text, bounds: CGRect(
                x: box.minX * width, y: box.minY * height,
                width: box.width * width, height: box.height * height
            ))
        }
    }

    static func rasterize(_ page: CGPDFPage) throws -> CGImage {
        let box = page.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0,
              box.minX.isFinite, box.minY.isFinite,
              (0.35...3.0).contains(box.height / box.width) else { throw invalid }
        let longest = max(box.width, box.height)
        // Normalize before multiplying to avoid overflow on malformed page boxes.
        let width = Int((box.width / longest * CGFloat(maximumPixelDimension)).rounded(.down))
        let height = Int((box.height / longest * CGFloat(maximumPixelDimension)).rounded(.down))
        guard width > 0, height > 0, width <= maximumPixelDimension, height <= maximumPixelDimension,
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw invalid }
        let target = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(target)
        context.clip(to: target)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { throw invalid }
        return image
    }

    private static func recognize(_ image: CGImage) throws -> [Word] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Do not let a dictionary autocorrect currency codes, digits or IDs.
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])
            guard let observations = request.results, !observations.isEmpty,
                  observations.count <= maximumObservations else { throw invalid }
            var words: [Word] = []
            var textBytes = 0
            for observation in observations {
                try Task.checkCancellation()
                guard let candidate = observation.topCandidates(1).first,
                      candidate.confidence.isFinite, candidate.confidence >= minimumConfidence else { throw invalid }
                let text = candidate.string
                textBytes += text.utf8.count
                guard textBytes <= PDFStatementImporter.maximumTextBytes else {
                    throw PDFStatementImporter.ImportError.tooLarge
                }
                let pieces = text.split(whereSeparator: { $0.isWhitespace })
                guard !pieces.isEmpty, pieces.count <= maximumTokens - words.count else { throw invalid }
                for piece in pieces {
                    // Accurate Vision recognition supplies word-precision
                    // bounding boxes; preserve geometry instead of guessing.
                    guard let rectangle = try candidate.boundingBox(for: piece.startIndex..<piece.endIndex) else {
                        throw invalid
                    }
                    words.append(Word(text: String(piece), normalizedBounds: rectangle.boundingBox,
                                      confidence: candidate.confidence))
                }
            }
            return words
        } catch let error as PDFStatementImporter.ImportError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Do not log recognition errors or raw statement text.
            throw invalid
        }
    }
}
