import Foundation

/// Conservative one-sheet XLSX adapter. Does not execute formulas, resolve
/// external links or write files. Output uses the existing CSV review pipeline.
enum XLSXStatementImporter {
    enum ImportError: Error { case unsupportedWorkbook }
    private static let invalid = ImportError.unsupportedWorkbook
    private static let maximumRows = 10_001
    private static let maximumColumns = 64

    static func extractCSV(_ data: Data) throws -> String {
        do {
            try Task.checkCancellation()
            let zip = try StatementZIP(data)
            guard zip.names.contains("[Content_Types].xml"),
                  !zip.names.contains(where: { $0.hasPrefix("xl/externalLinks/") || $0.lowercased().contains("vbaproject") }) else { throw invalid }
            let workbook = try xml(zip.read("xl/workbook.xml"))
            guard workbook.name == "workbook", let sheets = workbook.one("sheets"),
                  sheets.children.count == 1, let sheet = sheets.one("sheet"),
                  (sheet.attributes["state"] ?? "visible") == "visible",
                  let id = sheet.attributes["r:id"] else { throw invalid }
            let settings = workbook.one("workbookPr")
            let epoch = settings?.attributes["date1904"] ?? "0"
            guard ["0", "1", "false", "true"].contains(epoch) else { throw invalid }
            let date1904 = epoch == "1" || epoch == "true"
            let relationships = try xml(zip.read("xl/_rels/workbook.xml.rels"))
            guard relationships.name == "Relationships",
                  relationships.children.allSatisfy({ $0.name == "Relationship" && $0.attributes["TargetMode"] != "External" }) else { throw invalid }
            func target(_ type: String, id: String? = nil) throws -> String? {
                let matches = relationships.children.filter {
                    $0.attributes["Type"]?.hasSuffix("/" + type) == true && (id == nil || $0.attributes["Id"] == id)
                }
                guard matches.count <= 1 else { throw invalid }
                guard let relation = matches.first else { return nil }
                guard let path = relation.attributes["Target"] else { throw invalid }
                let full = path.hasPrefix("/xl/") ? String(path.dropFirst()) : "xl/" + path
                guard zip.names.contains(full), full.hasPrefix("xl/"),
                      !full.contains(".."), !full.contains("\\") else { throw invalid }
                return full
            }
            guard let path = try target("worksheet", id: id), path.hasPrefix("xl/worksheets/") else { throw invalid }
            let sheetXML = try xml(zip.read(path))
            guard sheetXML.name == "worksheet", sheetXML.children(named: "mergeCells").isEmpty,
                  sheetXML.children(named: "autoFilter").isEmpty,
                  !sheetXML.children(named: "cols").flatMap(\.children).contains(where: { truth($0.attributes["hidden"]) }),
                  let sheetData = sheetXML.one("sheetData") else { throw invalid }
            var shared: [String] = []
            if let path = try target("sharedStrings") {
                let root = try xml(zip.read(path))
                guard root.name == "sst", root.children.count <= 100_000 else { throw invalid }
                shared = try root.children.map { node in
                    guard node.name == "si" else { throw invalid }
                    return try stringValue(node)
                }
            }
            var formats: [Int] = [0]
            var custom: [Int: String] = [:]
            if let path = try target("styles") {
                let root = try xml(zip.read(path))
                guard root.name == "styleSheet", let xfs = root.one("cellXfs"), !xfs.children.isEmpty else { throw invalid }
                formats = try xfs.children.map {
                    guard $0.name == "xf", let raw = $0.attributes["numFmtId"], let id = Int(raw), id >= 0 else { throw invalid }
                    return id
                }
                for node in root.one("numFmts")?.children ?? [] {
                    guard let raw = node.attributes["numFmtId"], let id = Int(raw), let code = node.attributes["formatCode"],
                          custom[id] == nil else { throw invalid }
                    custom[id] = code.lowercased()
                }
            }
            var records: [[String]] = []
            var previous = 0
            var maxColumn = 0
            var outputBytes = 0
            for row in sheetData.children {
                try Task.checkCancellation()
                guard row.name == "row", !truth(row.attributes["hidden"]),
                      let raw = row.attributes["r"], let number = Int(raw),
                      number > previous, number <= 1_048_576, records.count < maximumRows else { throw invalid }
                previous = number
                var record = [String](repeating: "", count: maximumColumns)
                var used = Set<Int>()
                for cell in row.children {
                    guard cell.name == "c", cell.one("f") == nil, cell.children(named: "f").isEmpty,
                          let ref = cell.attributes["r"], let column = columnIndex(ref, row: number),
                          used.insert(column).inserted else { throw invalid }
                    let value = try cellValue(cell, shared: shared, formats: formats, custom: custom, date1904: date1904)
                    guard !value.contains("\0") else { throw invalid }
                    record[column] = value
                    outputBytes += value.utf8.count + 3
                    guard outputBytes <= OFXImporter.maximumBytes else { throw invalid }
                    if !value.isEmpty { maxColumn = max(maxColumn, column + 1) }
                }
                if record.contains(where: { !$0.isEmpty }) { records.append(record) }
            }
            guard records.count >= 2, maxColumn >= 2 else { throw invalid }
            let header = Array(records[0].prefix(maxColumn))
            guard header.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !$0.contains(where: { $0 == "," || $0 == ";" || $0 == "\t" || $0 == "\"" || $0.isNewline }) }),
                  Set(header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }).count == header.count else { throw invalid }
            let csv = records.map { record in
                record.prefix(maxColumn).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
            }.joined(separator: "\n")
            guard csv.utf8.count <= OFXImporter.maximumBytes else { throw invalid }
            return csv
        } catch is CancellationError { throw CancellationError() }
        catch { throw invalid }
    }

    /// XLSX monetary values are exact decimals, not heuristic CSV numbers.
    /// Reuse the existing mapping/category logic, then verify every amount.
    static func parse(_ csv: String, fractionDigits: Int, customCategories: [CustomCategory] = [],
                      mapping: CSVImporter.Mapping? = nil) throws -> CSVImporter.Result {
        let result = try CSVImporter.parse(csv, fractionDigits: fractionDigits, customCategories: customCategories, mapping: mapping)
        let records = CSVImporter.splitRecords(in: csv, delimiter: ",").map { CSVImporter.fields(of: $0, delimiter: ",") }
        guard let first = records.first, result.skippedLines == 0,
              result.rows.count == records.count - 1 else { throw invalid }
        let header = first.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        let columns = mapping.map { CSVImporter.Columns(header: header, mapping: $0) } ?? CSVImporter.Columns(header: header)
        guard let dateColumn = columns.date else { throw invalid }
        for (record, imported) in zip(records.dropFirst(), result.rows) {
            guard record.count == header.count else { throw invalid }
            let rawDate = record[dateColumn].trimmingCharacters(in: .whitespaces)
            if mapping?.dateFormat == nil, !matches(rawDate, #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#) { throw invalid }
            let dateFormat = mapping?.dateFormat ?? "yyyy-MM-dd"
            guard CSVImporter.makeFormatter(dateFormat).string(from: imported.date) == rawDate else { throw invalid }
            let digits = imported.currencyCode.map { CurrencyInfo.fractionDigits(for: $0) } ?? fractionDigits
            if let index = columns.amount {
                guard let units = exact(record[index], digits: digits), abs(units) == imported.minorUnits,
                      units >= 0 || !imported.isMoneyIn,
                      !record[index].trimmingCharacters(in: .whitespaces).hasPrefix("+") || imported.isMoneyIn else { throw invalid }
            } else {
                func side(_ index: Int?) -> Int? {
                    guard let index else { return 0 }
                    let raw = record[index].trimmingCharacters(in: .whitespaces)
                    return raw.isEmpty || raw == "-" ? 0 : exact(raw, digits: digits)
                }
                guard let debit = side(columns.debit), let credit = side(columns.credit),
                      debit >= 0, credit >= 0, (debit > 0) != (credit > 0),
                      imported.minorUnits == max(debit, credit), imported.isMoneyIn == (credit > 0) else { throw invalid }
            }
        }
        return result
    }

    private static func exact(_ raw: String, digits: Int) -> Int? {
        let raw = raw.trimmingCharacters(in: .whitespaces)
        guard (0...9).contains(digits), matches(raw, #"^[+-]?[0-9]+(?:\.[0-9]+)?$"#) else { return nil }
        let unsigned = raw.hasPrefix("+") || raw.hasPrefix("-") ? String(raw.dropFirst()) : raw
        let parts = unsigned.split(separator: ".")
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.dropFirst(digits).allSatisfy({ $0 == "0" }),
              let value = Int(String(parts[0]) + String(fraction.prefix(digits)) +
                              String(repeating: "0", count: max(0, digits - fraction.count))) else { return nil }
        return raw.hasPrefix("-") ? -value : value
    }

    private static func columnIndex(_ reference: String, row: Int) -> Int? {
        let letters = reference.prefix { $0.isASCII && $0.isUppercase }
        guard !letters.isEmpty, letters.count <= 3, String(reference.dropFirst(letters.count)) == String(row) else { return nil }
        var column = 0
        for byte in letters.utf8 {
            guard (65...90).contains(byte) else { return nil }
            column = column * 26 + Int(byte - 64)
        }
        return (1...maximumColumns).contains(column) ? column - 1 : nil
    }

    private static func cellValue(_ node: Node, shared: [String], formats: [Int], custom: [Int: String], date1904: Bool) throws -> String {
        let type = node.attributes["t"] ?? "n"
        guard node.children.allSatisfy({ ["v", "is"].contains($0.name) }),
              node.children(named: "v").count <= 1, node.children(named: "is").count <= 1 else { throw invalid }
        if type == "inlineStr" {
            guard let text = node.one("is"), node.one("v") == nil else { throw invalid }
            return try stringValue(text)
        }
        guard node.one("is") == nil, ["s", "d", "n"].contains(type) else { throw invalid }
        guard let value = node.one("v")?.text, !value.isEmpty else { return "" }
        if type == "s" {
            guard let i = Int(value), shared.indices.contains(i) else { throw invalid }
            return shared[i]
        }
        if type == "d" {
            guard matches(value, #"^[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T00:00:00(?:\.0+)?Z?)?$"#) else { throw invalid }
            return String(value.prefix(10))
        }
        guard type == "n", matches(value, #"^[+-]?[0-9]+(?:\.[0-9]+)?$"#),
              let style = Int(node.attributes["s"] ?? "0"), formats.indices.contains(style) else { throw invalid }
        let format = formats[style]
        let dateFormats: Set<String> = ["yyyy-mm-dd", "dd/mm/yyyy", "mm/dd/yyyy", "dd.mm.yyyy", "d/m/yy", "m/d/yy", "yyyy/mm/dd", "dd-mmm-yy", "dd-mmm-yyyy"]
        if (14...17).contains(format) || format == 22 || custom[format].map({ dateFormats.contains($0) }) == true {
            let parts = value.split(separator: ".")
            guard let day = Int(parts[0]), (0...2_958_465).contains(day),
                  parts.count == 1 || parts[1].allSatisfy({ $0 == "0" }),
                  date1904 || day > 0 && day != 60 else { throw invalid }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let base = calendar.date(from: DateComponents(year: date1904 ? 1904 : 1899, month: date1904 ? 1 : 12, day: date1904 ? 1 : 31)),
                  let date = calendar.date(byAdding: .day, value: !date1904 && day > 60 ? day - 1 : day, to: base) else { throw invalid }
            let formatter = CSVImporter.makeFormatter("yyyy-MM-dd")
            formatter.timeZone = calendar.timeZone
            let text = formatter.string(from: date)
            guard text.count == 10 else { throw invalid }
            return text
        }
        // Refuse percent, time, unknown custom formats and other values whose
        // displayed meaning is not represented by the raw numeric cell.
        guard [0, 1, 2, 3, 4, 37, 38, 39, 40, 41, 42, 43, 44, 49].contains(format) ||
              custom[format].map({ ["0", "0.00", "#,##0", "#,##0.00"].contains($0) }) == true else { throw invalid }
        return value
    }

    private static func stringValue(_ node: Node) throws -> String {
        if let text = node.one("t"), node.children.count == 1 { return text.text }
        guard !node.children.isEmpty, node.children.allSatisfy({ $0.name == "r" && $0.one("t") != nil }) else { throw invalid }
        return node.children.compactMap { $0.one("t")?.text }.joined()
    }

    private static func truth(_ raw: String?) -> Bool { raw == "1" || raw == "true" }
    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    private final class Node {
        let name: String
        let attributes: [String: String]
        var text = ""
        var children: [Node] = []
        init(_ name: String, _ attributes: [String: String]) { self.name = name; self.attributes = attributes }
        func children(named name: String) -> [Node] { children.filter { $0.name == name } }
        func one(_ name: String) -> Node? {
            let nodes = children(named: name)
            return nodes.count == 1 ? nodes[0] : nil
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: Node?
        var stack: [Node] = []
        var count = 0
        var failed = false
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            count += 1
            guard count <= 250_000, stack.count < 32 else { failed = true; parser.abortParsing(); return }
            let node = Node(elementName, attributeDict)
            if let parent = stack.last { parent.children.append(node) }
            else if root == nil { root = node }
            else { failed = true; parser.abortParsing(); return }
            stack.append(node)
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }
    }

    private static func xml(_ data: Data) throws -> Node {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0"),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"), !text.localizedCaseInsensitiveContains("<!ENTITY") else { throw invalid }
        let parser = XMLParser(data: data)
        let reader = Reader()
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.failed, let root = reader.root else { throw invalid }
        return root
    }
}
