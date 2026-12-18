import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Import a bank statement: pick a file, check what was read, add it.
/// Read on the phone. Nothing is written until the button is tapped.
struct ImportView: View {
    /// Set where "See in History" makes sense (Today). Nil hides the button.
    var seeHistory: (() -> Void)?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    private enum Phase { case start, reading, review, done }

    @State private var phase = Phase.start
    @State private var cardID: Card.ID?
    @State private var choosingFile = false
    @State private var choosingPhoto = false
    @State private var photoItem: PhotosPickerItem?
    @State private var problem: LocalizedStringResource?
    @State private var days: [ImportDay] = []
    @State private var included: Set<UUID> = []
    @State private var transfers: Set<UUID> = []
    @State private var duplicates = 0
    @State private var otherCurrency = 0
    @State private var unreadable = 0
    @State private var fromDocument = false
    @State private var saveFailed = false
    @State private var added = 0
    @State private var leftOut = 0
    @State private var task: Task<Void, Never>?

    private var card: Card? {
        let chosen = cardID.flatMap { store.card(id: $0) } ?? store.defaultCard
        return chosen?.isActive == true ? chosen : nil
    }

    private var code: String { card?.currencyCode ?? store.currencyCode }
    private var allRows: [ImportedRow] { days.flatMap(\.rows) }
    private var chosenRows: [ImportedRow] { allRows.filter { included.contains($0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    switch phase {
                    case .start: start
                    case .reading: progress
                    case .review: review
                    case .done: done
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.bottom, Space.xxl)
            }
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle(phase == .review ? "Review" : "Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if phase != .done {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                            .tint(KoppiColor.accent)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if phase == .review { importButton } else if phase == .done { doneButtons }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(phase == .review || phase == .reading)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { picked in
            if case .success(let url) = picked { open(url) }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            openPhoto(item)
        }
        .onDisappear { task?.cancel() }
        .sensoryFeedback(.success, trigger: added)
    }

    // MARK: Start

    @ViewBuilder
    private var start: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "doc.text")
                .font(.system(size: 36))
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 96, height: 96)
                .modifier(GlassCircle())
                .accessibilityHidden(true)
                .padding(.bottom, Space.s)
            Text("Import a statement").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            caption(card == nil ? "Add a card first." : "From your bank: CSV, Excel, PDF, OFX or QIF.")
        }
        .padding(.top, Space.xxxl + Space.l)
        .padding(.bottom, Space.l)

        if let problem {
            Text(problem)
                .font(.medeo(15, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.secondary)
                .multilineTextAlignment(.center)
        }

        VStack(spacing: 0) {
            Menu {
                Picker("Into", selection: $cardID) {
                    ForEach(store.activeCards) { card in
                        Text(verbatim: "\(card.name) · \(card.currencyCode)").tag(Optional(card.id))
                    }
                }
            } label: {
                row("Into", "creditcard") {
                    menuValue(card.map { "\($0.name) · \($0.currencyCode)" } ?? "—")
                }
            }
            .buttonStyle(.plain)
            divider
            Button { choosingFile = true } label: {
                row("Choose a file", "folder") { chevron }
            }
            .buttonStyle(.plain)
            divider
            Button { choosingPhoto = true } label: {
                row("Photo of a statement", "camera") { chevron }
            }
            .buttonStyle(.plain)
        }
        .modifier(CaptureGroup())
        .disabled(card == nil)

        VStack(spacing: Space.xs) {
            Text("Coming from another app? Export a CSV from it and import it here.")
            Text("Read on your iPhone. Nothing is uploaded.")
        }
        .font(.medeo(13, relativeTo: .footnote))
        .foregroundStyle(KoppiColor.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, Space.l)
    }

    private var progress: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "doc.text")
                .font(.system(size: 36))
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 96, height: 96)
                .modifier(GlassCircle())
                .accessibilityHidden(true)
                .padding(.bottom, Space.l)
            ProgressView()
            Text("Reading your statement…").font(.medeo(22, weight: .semibold, relativeTo: .title2))
        }
        .padding(.top, Space.xxxl * 4)
    }

    // MARK: Review

    @ViewBuilder
    private var review: some View {
        summary
        if duplicates > 0 || otherCurrency > 0 || unreadable > 0 {
            VStack(spacing: 0) {
                if duplicates > 0 {
                    row("\(duplicates) already in Koppi", "arrow.right") { skipped }
                }
                if duplicates > 0, otherCurrency > 0 || unreadable > 0 { divider }
                if otherCurrency > 0 {
                    row("\(otherCurrency) in another currency", "arrow.right") { skipped }
                }
                if otherCurrency > 0, unreadable > 0 { divider }
                if unreadable > 0 {
                    row("\(unreadable) lines couldn't be read", "arrow.right") { skipped }
                }
            }
            .modifier(CaptureGroup())
        }
        if fromDocument {
            caption("Check the amounts: this was read from a document.")
        }
        if saveFailed {
            Text("Payments could not be saved. Your existing data is unchanged.")
                .font(.medeo(15, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.secondary)
                .multilineTextAlignment(.center)
        }
        LazyVStack(spacing: Space.l) {
            ForEach(days) { day in
                VStack(spacing: Space.s) {
                    HStack {
                        Text(day.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                        Spacer()
                        Text(verbatim: signed(day.rows.filter { included.contains($0.id) }))
                            .monospacedDigit()
                    }
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .padding(.horizontal, Space.l)
                    VStack(spacing: 0) {
                        ForEach(Array(day.rows.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Hairline(color: KoppiColor.rowLine).padding(.leading, 52) }
                            line(item)
                        }
                    }
                    .modifier(CaptureGroup())
                }
            }
        }
    }

    private var summary: some View {
        let rows = chosenRows
        let out = rows.filter { !$0.isMoneyIn }.reduce(0) { $0 + $1.minorUnits }
        let incoming = rows.filter(\.isMoneyIn).reduce(0) { $0 + $1.minorUnits }
        let dates = rows.map(\.date)
        let range = rangeText(dates.min(), dates.max())
        return VStack(alignment: .leading, spacing: Space.xs) {
            Text("Ready to import · \(card?.name ?? "")")
                .font(.medeo(15, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.secondary)
            Text("\(rows.count) payments")
                .font(.medeo(40, weight: .semibold, relativeTo: .largeTitle))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            if incoming > 0 {
                Text("\(range) · \(money(out)) out · \(money(incoming)) in")
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            } else {
                Text("\(range) · \(money(out)) out")
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.l)
        .background(KoppiColor.violet.opacity(0.14), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func line(_ item: ImportedRow) -> some View {
        let on = included.contains(item.id)
        return Button {
            if on { included.remove(item.id) } else { included.insert(item.id) }
        } label: {
            HStack(spacing: Space.m) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24))
                    .foregroundStyle(on ? KoppiColor.accent : KoppiColor.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: item.note.isEmpty ? "—" : item.note)
                        .font(.medeo(17))
                        .lineLimit(1)
                    if transfers.contains(item.id) {
                        Text("Looks like a transfer · left out")
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    } else {
                        Text(item.category.title)
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                }
                Spacer(minLength: Space.s)
                Text(verbatim: signed([item]))
                    .font(.medeo(17, weight: .semibold))
                    .monospacedDigit()
                    .fixedSize()
            }
            .opacity(on ? 1 : 0.4)
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var importButton: some View {
        let count = chosenRows.count
        return Button(action: commit) {
            Group {
                if count > 0 { Text("Import \(count) payments") } else { Text("Import") }
            }
            .font(.medeo(17, weight: .semibold))
            .foregroundStyle(count > 0 ? Color.white : KoppiColor.secondary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(count > 0 ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(count == 0)
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
        .background(KoppiColor.background)
    }

    // MARK: Done

    private var done: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "checkmark")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 96, height: 96)
                .background(KoppiColor.violet, in: Circle())
                .accessibilityHidden(true)
                .padding(.bottom, Space.s)
            Text("\(added) payments added")
                .font(.medeo(28, weight: .semibold, relativeTo: .title))
                .multilineTextAlignment(.center)
            VStack(spacing: Space.xs) {
                if duplicates > 0 { caption("\(duplicates) skipped as duplicates.") }
                if leftOut > 0 { caption("\(leftOut) left out.") }
                caption("Your daily number is up to date.")
            }
        }
        .padding(.top, Space.xxxl * 3)
    }

    private var doneButtons: some View {
        VStack(spacing: Space.s) {
            if let seeHistory {
                Button {
                    dismiss()
                    seeHistory()
                } label: {
                    Text("See in History")
                        .font(.medeo(17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.violet, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Button("Done") { dismiss() }
                .font(.medeo(17, weight: .semibold))
                .tint(KoppiColor.accent)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
        .background(KoppiColor.background)
    }

    // MARK: Pieces

    private func row(_ title: LocalizedStringKey, _ symbol: String,
                     @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol)
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 22)
            Text(title)
            Spacer(minLength: Space.s)
            trailing()
        }
        .font(.medeo(17))
        .padding(.horizontal, Space.l)
        .frame(minHeight: 52)
        .contentShape(.rect)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(KoppiColor.secondary)
    }

    private var skipped: some View {
        Text("Skipped").foregroundStyle(KoppiColor.secondary)
    }

    private func menuValue(_ value: String) -> some View {
        HStack(spacing: Space.s) {
            Text(verbatim: value).lineLimit(1).minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 13))
        }
        .foregroundStyle(KoppiColor.secondary)
    }

    private var divider: some View {
        Hairline(color: KoppiColor.rowLine).padding(.leading, 50)
    }

    private func caption(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.medeo(15, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .multilineTextAlignment(.center)
    }

    private func money(_ minorUnits: Int) -> String {
        Money(minorUnits: minorUnits, currencyCode: code).formatted(locale: locale)
    }

    private func signed(_ rows: [ImportedRow]) -> String {
        let net = rows.reduce(0) { $0 + ($1.isMoneyIn ? $1.minorUnits : -$1.minorUnits) }
        let text = money(net.magnitude > Int.max.magnitude ? Int.max : Int(net.magnitude))
        return net < 0 ? "−" + text : (net > 0 ? "+" + text : text)
    }

    private func rangeText(_ from: Date?, _ to: Date?) -> String {
        guard let from, let to else { return "" }
        let style = Date.FormatStyle(locale: locale).day().month(.abbreviated)
        return from == to || store.calendar.isDate(from, inSameDayAs: to)
            ? from.formatted(style) : "\(from.formatted(style)) – \(to.formatted(style))"
    }

    // MARK: Reading a file

    private func begin() {
        task?.cancel()
        problem = nil
        saveFailed = false
        phase = .reading
    }

    private func open(_ url: URL) {
        guard let card else { return }
        begin()
        let digits = CurrencyInfo.fractionDigits(for: card.currencyCode)
        let categories = store.customCategories
        let ext = url.pathExtension
        task = Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<StatementLoaded, any Error> in
                Result {
                    let data = try StatementLoader.data(at: url)
                    return try StatementLoader.parse(data, fileExtension: ext, fractionDigits: digits, categories: categories)
                }
            }.value
            guard !Task.isCancelled else { return }
            finish(outcome, card: card)
        }
    }

    private func openPhoto(_ item: PhotosPickerItem) {
        guard let card else { return }
        begin()
        let digits = CurrencyInfo.fractionDigits(for: card.currencyCode)
        let categories = store.customCategories
        task = Task {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                problem = StatementLoader.message(for: CocoaError(.fileReadUnknown))
                phase = .start
                return
            }
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<StatementLoaded, any Error> in
                Result { try StatementLoader.parse(data, fileExtension: "png", fractionDigits: digits, categories: categories) }
            }.value
            guard !Task.isCancelled else { return }
            finish(outcome, card: card)
        }
    }

    private func finish(_ outcome: Result<StatementLoaded, any Error>, card: Card) {
        switch outcome {
        case .failure(let error):
            problem = StatementLoader.message(for: error)
            phase = .start
        case .success(let loaded):
            let usable = loaded.rows.filter { store.importable($0, onto: card.currencyCode) }
            let classified = store.classifyImportRows(usable, currencyCode: card.currencyCode, cardID: card.id)
            let blocked = classified.conflictIDs.union(classified.lifecycleBlockedIDs)
            let fresh = classified.newRows.filter { !blocked.contains($0.id) }
            guard !fresh.isEmpty else {
                problem = usable.isEmpty
                    ? "The file has no payments in it."
                    : "Nothing new in this file. Everything is already in Koppi."
                phase = .start
                return
            }
            otherCurrency = loaded.rows.count - usable.count
            duplicates = usable.count - fresh.count
            unreadable = loaded.skippedLines
            fromDocument = loaded.format == .pdf || loaded.format == .image
            transfers = Set(fresh.filter { Self.looksLikeTransfer($0.note) }.map(\.id))
            included = Set(fresh.map(\.id)).subtracting(transfers)
            let calendar = store.calendar
            days = Dictionary(grouping: fresh) { calendar.startOfDay(for: $0.date) }
                .map { ImportDay(date: $0.key, rows: $0.value.sorted { $0.date > $1.date }) }
                .sorted { $0.date > $1.date }
            phase = .review
        }
    }

    /// Own-account transfers would count as spending, so they start unticked.
    private static func looksLikeTransfer(_ note: String) -> Bool {
        let text = note.lowercased()
        return ["transfer", "own account", "между своими", "собственн"].contains { text.contains($0) }
    }

    // MARK: Adding

    private func commit() {
        guard let card else { return }
        let rows = chosenRows
        guard !rows.isEmpty else { return }
        saveFailed = false
        // The card's balance stays as the user set it: history is added, not spent.
        let count = store.importPayments(rows, into: card.id, preserveBalance: true)
        if count > 0, store.saveError == nil {
            added = count
            leftOut = allRows.count - count
            phase = .done
        } else {
            saveFailed = true
        }
    }
}

struct ImportDay: Identifiable {
    let date: Date
    let rows: [ImportedRow]
    var id: Date { date }
}

struct StatementLoaded: Sendable {
    let format: StatementFileFormat
    let rows: [ImportedRow]
    let skippedLines: Int
}

/// File reading and parsing, off the main thread.
enum StatementLoader {
    nonisolated static func data(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > OFXImporter.maximumBytes {
            throw CocoaError(.fileReadTooLarge)
        }
        return try Data(contentsOf: url)
    }

    nonisolated static func parse(_ data: Data, fileExtension: String, fractionDigits: Int,
                                  categories: [CustomCategory]) throws -> StatementLoaded {
        let format = try StatementFileFormat.detect(extension: fileExtension, data: data)
        let text: String
        switch format {
        case .pdf: text = try ScannedStatementReader.extractStatementText(data)
        case .xlsx: text = try XLSXStatementImporter.extractCSV(data)
        case .image: text = try ScannedStatementReader.extractImageStatementText(data)
        case .camt, .mt940, .qif: text = try StructuredStatementImporter.decode(data)
        case .ofx, .csv:
            guard let decoded = format == .ofx ? OFXImporter.decode(data) : CSVImporter.decode(data) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            text = decoded
        }
        var result: CSVImporter.Result
        switch format {
        case .ofx: result = try OFXImporter.parse(text)
        case .pdf, .image: result = try PDFStatementImporter.parse(text)
        case .camt: result = try StructuredStatementImporter.parseCAMT(text)
        case .mt940: result = try StructuredStatementImporter.parseMT940(text)
        case .qif: result = try StructuredStatementImporter.parseQIF(text, fractionDigits: fractionDigits)
        case .xlsx: result = try XLSXStatementImporter.parse(text, fractionDigits: fractionDigits, customCategories: categories, mapping: nil)
        case .csv: result = try CSVImporter.parse(text, fractionDigits: fractionDigits, customCategories: categories, mapping: nil)
        }
        let digest = StatementProvenance.fingerprint(data)
        for index in result.rows.indices {
            var provenance = result.rows[index].statementProvenance ?? StatementProvenance(source: format)
            provenance.documentDigest = digest
            result.rows[index].statementProvenance = provenance
        }
        return StatementLoaded(format: format, rows: result.rows, skippedLines: result.skippedLines)
    }

    static func message(for error: any Error) -> LocalizedStringResource {
        if error is StructuredStatementImporter.ImportError {
            return "This bank statement could not be read safely. Export one account as CSV and try again."
        }
        if error is XLSXStatementImporter.ImportError {
            return "This spreadsheet could not be read safely. Export one account as CSV and try again."
        }
        if let pdf = error as? PDFStatementImporter.ImportError {
            switch pdf {
            case .unreadable: return "This PDF could not be opened. Try a CSV or OFX export."
            case .locked: return "This PDF is password-protected. Export an unlocked statement from your bank."
            case .scannedOrMissingText: return "This PDF has no readable text on at least one page. Try a digital statement or CSV export."
            case .tooLarge: return "This PDF exceeds the statement size or page limit. Export a shorter statement."
            case .unsupportedTable: return "We could not read this PDF table reliably. Try CSV or OFX instead."
            case .ambiguousAccount: return "We could not verify that this PDF contains one account and currency. Export one account at a time."
            }
        }
        if let ofx = error as? OFXImporter.ImportError {
            switch ofx {
            case .multipleAccounts: return "Export one account at a time, then try again."
            case .corrections, .duplicateIdentifiers:
                return "This statement contains corrections or repeated transaction identifiers. Review it with your bank before importing."
            case .invalidStatement: return "This OFX or QFX statement could not be read. Try a CSV export instead."
            }
        }
        switch error as? CSVImporter.ImportError {
        case .empty: return "The file has no payments in it."
        case .noDateColumn: return "We couldn't find a date column. Check the first line has column names."
        case .ambiguousAmounts: return "Keep one amount column or a single pair of debit and credit columns, then try again."
        case .noAmountColumn: return "We couldn't find an amount column (or paid in and paid out)."
        case .unreadableDates: return "The date format could not be determined safely. Export the statement with ISO dates, like 2026-12-17."
        case .unsafeWalletStatement: return "This wallet statement could not be read safely. Export a fresh CSV from the wallet and try again."
        case nil: return "The file couldn't be opened. Choose a supported statement under 8 MB."
        }
    }
}

/// Offered once, right after setup: the app starts with history, not empty.
struct ImportOfferSheet: View {
    let importNow: () -> Void
    let later: () -> Void

    var body: some View {
        VStack(spacing: Space.l) {
            VStack(spacing: Space.s) {
                Image(systemName: "doc.text")
                    .font(.system(size: 30))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 64, height: 64)
                    .background(KoppiColor.violet.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                Text("Start with your history")
                    .font(.medeo(22, weight: .semibold, relativeTo: .title2))
                    .multilineTextAlignment(.center)
                Text("Import a statement from your bank so your numbers begin full, not empty.")
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: Space.s) {
                Button(action: importNow) {
                    Text("Import a statement")
                        .font(.medeo(17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.violet, in: Capsule())
                }
                .buttonStyle(.plain)
                Button("Not now", action: later)
                    .font(.medeo(17, weight: .semibold))
                    .tint(KoppiColor.accent)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.xxxl)
        .padding(.bottom, Space.l)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
