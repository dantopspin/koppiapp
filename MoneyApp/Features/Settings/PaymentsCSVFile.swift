import Foundation
import CoreTransferable
import UniformTypeIdentifiers

/// Built only when the person actually shares, so opening Settings stays instant.
struct PaymentsCSVFile: Transferable {
    let payments: [Payment]
    let cards: [Card]
    var customCategories: [CustomCategory] = []

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .commaSeparatedText) { file in
            // A folder per export keeps the file's own name readable.
            let folder = URL.temporaryDirectory.appending(path: "Payments-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            let url = folder.appending(path: "Koppi payments \(day).csv")
            let data = Data(CSVExporter.csv(payments: file.payments, cards: file.cards, customCategories: file.customCategories).utf8)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return SentTransferredFile(url)
        }
    }

    static func cleanupTemporaryExports() {
        let dir = URL.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.lastPathComponent.hasPrefix("Payments-") {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
