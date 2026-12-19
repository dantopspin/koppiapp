import Foundation
import CoreGraphics
import CoreText

/// Native, off-main document renderer. It never renders a live SwiftUI view,
/// fetches an asset, evaluates HTML, or accesses a ledger. A private worker
/// owns all Core Graphics / Core Text objects and the protected staging file.
actor PersonalReportPDFWriter {
    private let pageWidth: CGFloat = 595
    private let pageHeight: CGFloat = 842
    private let margin: CGFloat = 40
    private let maxPages = 1_000

    private enum Style: Equatable {
        case title, metadata, section, columns, data, note
        var size: CGFloat {
            switch self {
            case .title: 21
            case .section: 13
            case .metadata, .note: 10
            case .columns: 9
            case .data: 10.5
            }
        }
        var bold: Bool { self == .title || self == .section || self == .columns }
        var color: CGColor {
            switch self {
            case .metadata, .note: CGColor(gray: 0.28, alpha: 1)
            case .section: CGColor(red: 0.30, green: 0.24, blue: 0.65, alpha: 1)
            default: CGColor(gray: 0.09, alpha: 1)
            }
        }
        var padding: CGFloat {
            switch self {
            case .title: 3
            case .section: 8
            case .metadata, .note: 4
            case .columns, .data: 6
            }
        }
    }
    private struct Column {
        let width: CGFloat
        let right: Bool
        init(_ width: CGFloat, right: Bool = false) { self.width = width; self.right = right }
    }
    private struct Cell {
        let origin: CGFloat
        let width: CGFloat
        let height: CGFloat
        let length: Int
        let setter: CTFramesetter
    }
    private struct Row {
        let cells: [Cell]
        let height: CGFloat
        let style: Style
    }
    private struct Section {
        let title: String
        let columns: [Column]
        let headers: [String]
        let values: [[String]]
    }
    private struct Page {
        var rows: [Row] = []
    }

    func buildAndWrite(_ source: PersonalReportSource) throws -> URL {
        try Task.checkCancellation()
        return try write(PersonalReportData(payments: source.payments, cards: source.cards, customCategories: source.customCategories,
            range: source.range, now: source.now, calendar: source.calendar, locale: source.locale,
            includeNotes: source.includeNotes, budget: source.budget))
    }

    /// Called only from the export adapter. Directory and file are protected
    /// before drawing; no partial file is ever handed to CoreTransferable.
    func write(_ report: PersonalReportData) throws -> URL {
        try Task.checkCancellation()
        let root = Self.directory
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent("Koppi-Report.pdf")
        let manager = FileManager.default
        var complete = false
        var ownsFolder = false
        defer { if ownsFolder && !complete { try? manager.removeItem(at: folder) } }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            ownsFolder = true
            guard manager.createFile(atPath: url.path(), contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else {
                throw PersonalReportError.couldNotWrite
            }
            let expectedPages = try render(report, to: url)
            try Task.checkCancellation()
            guard let verified = CGPDFDocument(url as CFURL), verified.numberOfPages == expectedPages else {
                throw PersonalReportError.couldNotWrite
            }
            try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path())
            let attributes = try manager.attributesOfItem(atPath: url.path())
            guard ((attributes[.size] as? NSNumber)?.intValue ?? 0) > 0 else { throw PersonalReportError.couldNotWrite }
            complete = true
            return url
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PersonalReportError {
            throw error
        } catch {
            throw PersonalReportError.couldNotWrite
        }
    }

    private static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("KoppiPDFReports-v1", isDirectory: true)
    }

    /// Never delete arbitrary paths or other exports. The root calls this on
    /// explicit cancellation, lock, or after the system completes sharing.
    func discard(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard url.lastPathComponent == "Koppi-Report.pdf",
              folder.deletingLastPathComponent().standardizedFileURL == Self.directory.standardizedFileURL,
              UUID(uuidString: folder.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Run at a cold launch before any sharing session exists. Age-based
    /// cleanup handles OS termination mid-share without touching active jobs.
    static func cleanupAbandonedReports(now: Date = .now) {
        let manager = FileManager.default
        guard let folders = try? manager.contentsOfDirectory(at: directory,
                  includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        for folder in folders {
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  let info = try? folder.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey]),
                  info.isDirectory == true, let created = info.creationDate,
                  now.timeIntervalSince(created) > 24 * 60 * 60 else { continue }
            try? manager.removeItem(at: folder)
        }
    }

    private func label(_ key: String.LocalizationValue, locale: Locale) -> String {
        String(localized: key, table: "PersonalPDFReport", locale: locale)
    }

    private func numeric(_ money: Money, locale: Locale, code: Bool = true) -> String {
        let format = Decimal.FormatStyle(locale: locale).precision(.fractionLength(money.fractionDigits))
        let text = money.decimalValue.formatted(format)
        return code ? text + " " + money.currencyCode : text
    }

    private func documentSections(_ report: PersonalReportData) throws -> [Section] {
        let locale = report.locale
        func t(_ key: String.LocalizationValue) -> String { label(key, locale: locale) }
        func amount(_ units: Int, _ code: String, withCode: Bool = true) -> String {
            numeric(Money(minorUnits: units, currencyCode: code), locale: locale, code: withCode)
        }
        let width = pageWidth - 2 * margin
        let full = [Column(width)]
        var output: [Section] = []
        let summaries = report.currencies.map { value in
            [value.currencyCode, amount(value.income, value.currencyCode, withCode: false),
             amount(value.expenses, value.currencyCode, withCode: false),
             amount(value.net, value.currencyCode, withCode: false)]
        }
        if summaries.isEmpty {
            output.append(Section(title: t("Cash flow"), columns: full, headers: [],
                values: [[t("No income or expenses in this period.")]]))
        } else {
            output.append(Section(title: t("Cash flow by currency"),
                columns: [Column(64), Column(145, right: true), Column(145, right: true), Column(width - 354, right: true)],
                headers: [t("Currency"), t("Income"), t("Expenses"), t("Net cash flow")], values: summaries))
        }
        if let budget = report.budget {
            let code = budget.currencyCode
            var metrics = [[t("Budget limit"), amount(budget.limit, code)],
                           [t("Recorded spending"), amount(budget.spent, code)],
                           [t("Reserved for bills and set-aside"), amount(budget.reserved, code)],
                           [t("Available"), amount(budget.segments.available, code)]]
            if budget.segments.overBy > 0 { metrics.append([t("Over budget"), amount(budget.segments.overBy, code)]) }
            output.append(Section(title: t("Current cycle budget"), columns: [Column(width - 170), Column(170, right: true)],
                headers: [t("Budget"), t("Amount")], values: metrics))
        }
        if !report.categories.isEmpty {
            output.append(Section(title: t("Expenses by category"),
                columns: [Column(64), Column(width - 224), Column(160, right: true)],
                headers: [t("Currency"), t("Category"), t("Amount")],
                values: report.categories.map { [$0.currencyCode, $0.name, amount($0.units, $0.currencyCode, withCode: false)] }))
        }

        let date = DateFormatter()
        date.locale = locale
        date.calendar = report.calendar
        date.timeZone = report.calendar.timeZone
        date.dateStyle = .short
        date.timeStyle = .short
        let unknown = t("Not recorded")
        let transactions: [[String]] = try report.transactions.map { row in
            try Task.checkCancellation()
            let type: String
            switch row.kind {
            case .moneyIn: type = t("Income")
            case .moneyOut: type = t("Expense")
            case .move: type = t("Transfer")
            }
            var detail = [type + (row.kind == .move ? "" : " · " + row.categoryName),
                          t("Account") + ": " + (row.account ?? unknown)]
            if row.allocations.count > 1 {
                detail += row.allocations.map { $0.name + ": " + numeric($0.amount, locale: locale) }
            }
            if row.kind == .move {
                detail.append(t("Destination account") + ": " + (row.destinationAccount ?? unknown))
            }
            if let note = row.note { detail.append(t("Note") + ": " + note) }
            let value = numeric(row.amount, locale: locale)
            var signed = row.kind == .moneyIn ? "+" + value : "−" + value
            if row.kind == .move {
                signed += "\n" + (row.destinationAmount.map { "+" + numeric($0, locale: locale) } ?? t("Received amount not recorded"))
            }
            return [date.string(from: row.date), detail.joined(separator: "\n"), signed]
        }
        if transactions.isEmpty {
            output.append(Section(title: t("Transactions"), columns: full, headers: [],
                values: [[t("No transactions in this period.")]]))
        } else {
            output.append(Section(title: t("Transactions"), columns: [Column(102), Column(width - 272), Column(170, right: true)],
                headers: [t("Date"), t("Details"), t("Amount")], values: transactions))
        }
        return output
    }

    private func render(_ report: PersonalReportData, to url: URL) throws -> Int {
        let width = pageWidth - 2 * margin
        let full = [Column(width)]
        let locale = report.locale
        let date = DateFormatter()
        date.locale = locale
        date.calendar = report.calendar
        date.timeZone = report.calendar.timeZone
        date.dateStyle = .medium
        date.timeStyle = .none
        let period = date.string(from: report.range.start) + " – " + date.string(from: report.range.through)
        let generated = DateFormatter()
        generated.locale = locale
        generated.calendar = report.calendar
        generated.timeZone = report.calendar.timeZone
        generated.dateStyle = .medium
        generated.timeStyle = .short
        let header = [
            try prepare([label("Koppi financial report", locale: locale)], columns: full, style: .title),
            try prepare([label("Personal", locale: locale) + " · " + period + " · " + report.calendar.timeZone.identifier],
                        columns: full, style: .metadata),
            try prepare([label("Generated", locale: locale) + ": " + generated.string(from: report.generatedAt)], columns: full, style: .metadata)
        ]
        // Reserve the largest built-in footer space; draw exact page counts
        // after planning all pages. The report never labels itself a bank statement.
        let bodyTop = margin + header.reduce(0) { $0 + $1.height } + 10
        let bodyBottom = pageHeight - 54
        guard bodyBottom > bodyTop else { throw PersonalReportError.layoutTooLarge }
        let disclaimer = try prepare([label("Totals include recorded income and expenses only. Internal transfers, opening balances and balance adjustments are excluded from cash flow. Currencies are not combined.", locale: locale)],
                                      columns: full, style: .note)
        guard bodyTop + disclaimer.height <= bodyBottom else { throw PersonalReportError.layoutTooLarge }
        var pages: [Page] = [Page(rows: [disclaimer])]
        var y = bodyTop + disclaimer.height

        // Preflight every row using its actual localized text and fonts. A
        // section heading and table labels repeat at each continuation page.
        for section in try documentSections(report) {
            try Task.checkCancellation()
            let heading = try prepare([section.title], columns: full, style: .section)
            let columnHeader = section.headers.isEmpty ? nil : try prepare(section.headers, columns: section.columns, style: .columns)
            let setup = [heading] + (columnHeader.map { [$0] } ?? [])
            let setupHeight = setup.reduce(CGFloat(0)) { $0 + $1.height }
            var first = true
            for values in section.values {
                try Task.checkCancellation()
                let row = try prepare(values, columns: section.columns, style: .data)
                guard setupHeight + row.height <= bodyBottom - bodyTop else { throw PersonalReportError.layoutTooLarge }
                if y + (first ? setupHeight : 0) + row.height > bodyBottom {
                    guard pages.count < maxPages else { throw PersonalReportError.layoutTooLarge }
                    pages.append(Page())
                    y = bodyTop
                    first = true
                }
                if first {
                    pages[pages.count - 1].rows += setup
                    y += setupHeight
                    first = false
                }
                pages[pages.count - 1].rows.append(row)
                y += row.height
            }
        }

        var box = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        let metadata = [kCGPDFContextTitle as String: "Koppi financial report", kCGPDFContextCreator as String: "Koppi"]
        guard let context = CGContext(url as CFURL, mediaBox: &box, metadata as CFDictionary) else { throw PersonalReportError.couldNotWrite }
        defer { context.closePDF() }
        for (index, page) in pages.enumerated() {
            try Task.checkCancellation()
            context.beginPDFPage(nil)
            defer { context.endPDFPage() }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(box)
            var top = margin
            for row in header { try draw(row, top: top, context: context); top += row.height }
            rule(at: bodyTop - 4, context: context)
            top = bodyTop
            for row in page.rows {
                try Task.checkCancellation()
                try draw(row, top: top, context: context)
                top += row.height
            }
            rule(at: bodyBottom + 5, context: context)
            let pageLabel = label("Page", locale: locale) + " \(index + 1) / \(pages.count)"
            let footer = try prepare([pageLabel], columns: [Column(width, right: true)], style: .metadata)
            guard bodyBottom + 9 + footer.height <= pageHeight - 14 else { throw PersonalReportError.layoutTooLarge }
            try draw(footer, top: bodyBottom + 9, context: context)
        }
        return pages.count
    }

    private func prepare(_ values: [String], columns: [Column], style: Style) throws -> Row {
        guard values.count == columns.count,
              abs(columns.reduce(CGFloat(0), { $0 + $1.width }) - (pageWidth - margin * 2)) < 0.01 else {
            throw PersonalReportError.layoutTooLarge
        }
        var cells: [Cell] = []
        var x = margin
        var maxHeight: CGFloat = 0
        for (text, column) in zip(values, columns) {
            // Avoid allocating huge attributed strings from malformed legacy
            // records. Never silently clip, ellipsize or drop a note.
            guard text.utf16.count <= 16_000, column.width > 10 else { throw PersonalReportError.layoutTooLarge }
            defer { x += column.width }
            guard !text.isEmpty else { continue }
            let font = CTFontCreateWithName((style.bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, style.size, nil)
            var alignment: CTTextAlignment = column.right ? .right : .left
            var wrapping: CTLineBreakMode = .byWordWrapping
            let paragraph = withUnsafePointer(to: &alignment) { alignPointer in
                withUnsafePointer(to: &wrapping) { wrapPointer in
                    let settings = [
                        CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPointer),
                        CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: wrapPointer)
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): style.color,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
            ]
            let styled = NSAttributedString(string: text, attributes: attributes)
            let setter = CTFramesetterCreateWithAttributedString(styled as CFAttributedString)
            let cellWidth = column.width - 10
            var fit = CFRange(location: 0, length: 0)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: styled.length),
                    nil, CGSize(width: cellWidth, height: pageHeight), &fit)
            guard fit.length == styled.length, measured.height.isFinite, measured.height >= 0 else {
                throw PersonalReportError.layoutTooLarge
            }
            let cellHeight = ceil(max(measured.height, style.size + 3)) + 4
            // Check the actual frame now, not by guessing line count.
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: cellWidth, height: cellHeight), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: styled.length), path, nil)
            guard CTFrameGetVisibleStringRange(frame).length == styled.length else { throw PersonalReportError.layoutTooLarge }
            cells.append(Cell(origin: x + 5, width: cellWidth, height: cellHeight, length: styled.length, setter: setter))
            maxHeight = max(maxHeight, cellHeight)
        }
        return Row(cells: cells, height: max(maxHeight, style.size + 3) + style.padding * 2, style: style)
    }

    private func draw(_ row: Row, top: CGFloat, context: CGContext) throws {
        if row.style == .columns {
            context.setFillColor(CGColor(gray: 0.94, alpha: 1))
            context.fill(CGRect(x: margin, y: pageHeight - top - row.height, width: pageWidth - margin * 2, height: row.height))
        }
        for cell in row.cells {
            let rect = CGRect(x: cell.origin, y: pageHeight - top - row.style.padding - cell.height,
                              width: cell.width, height: cell.height)
            let frame = CTFramesetterCreateFrame(cell.setter, CFRange(location: 0, length: cell.length),
                                                CGPath(rect: rect, transform: nil), nil)
            guard CTFrameGetVisibleStringRange(frame).length == cell.length else { throw PersonalReportError.layoutTooLarge }
            context.saveGState()
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            context.restoreGState()
        }
        if row.style == .data { rule(at: top + row.height, context: context) }
    }

    private func rule(at top: CGFloat, context: CGContext) {
        context.setStrokeColor(CGColor(gray: 0.84, alpha: 1))
        context.setLineWidth(0.4)
        context.move(to: CGPoint(x: margin, y: pageHeight - top))
        context.addLine(to: CGPoint(x: pageWidth - margin, y: pageHeight - top))
        context.strokePath()
    }
}
