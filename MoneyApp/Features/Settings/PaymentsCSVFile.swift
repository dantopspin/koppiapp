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
            let url = URL.temporaryDirectory.appending(path: "Payments-\(UUID().uuidString).csv")
            let data = Data(CSVExporter.csv(payments: file.payments, cards: file.cards, customCategories: file.customCategories).utf8)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return SentTransferredFile(url)
        }
    }

    static func cleanupTemporaryExports() {
        let dir = URL.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.lastPathComponent.hasPrefix("Payments-") && url.pathExtension == "csv" {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
