import SwiftUI

/// Native section for the destination's existing Import & Export screen.
/// Root supplies and invalidates the session. No global navigation or
/// automatic export; the transfer provider checks access again at execution.
@MainActor
struct PersonalPDFReportSection: View {
    let session: PersonalPDFExportSession
    let today: Date
    @Environment(\.locale) private var locale
    @State private var start: Date
    @State private var end: Date
    @State private var includeNotes = false

    init(session: PersonalPDFExportSession, suggestedRange: HistoryDateRange, today: Date) {
        self.session = session
        self.today = today
        _start = State(initialValue: min(suggestedRange.start, suggestedRange.end, today))
        _end = State(initialValue: min(max(suggestedRange.start, suggestedRange.end), today))
    }

    var body: some View {
        Section {
            DatePicker(selection: $start, in: ...end, displayedComponents: .date) {
                Text("From", tableName: "PersonalPDFReport")
            }
            DatePicker(selection: $end, in: start...max(start, today), displayedComponents: .date) {
                Text("Through", tableName: "PersonalPDFReport")
            }
            Toggle(isOn: $includeNotes) {
                Text("Include transaction notes", tableName: "PersonalPDFReport")
            }
            ShareLink(item: PersonalPDFFile(session: session, options: .init(
                range: HistoryDateRange(start: start, end: end), includeNotes: includeNotes, locale: locale)),
                preview: SharePreview(Text("Koppi financial report", tableName: "PersonalPDFReport"))) {
                Label {
                    Text("Export PDF report", tableName: "PersonalPDFReport")
                } icon: { Image(systemName: "square.and.arrow.up") }
            }
            .disabled(!session.canExport)
            if session.busy { ProgressView { Text("Preparing PDF…", tableName: "PersonalPDFReport") } }
            if let feedback = session.feedback {
                switch feedback {
                case .unavailable, .stale:
                    Text("Report access changed. Unlock Personal and try again.", tableName: "PersonalPDFReport")
                case .invalidRange:
                    Text("Choose a reporting period ending today or earlier.", tableName: "PersonalPDFReport")
                case .tooManyTransactions, .layoutTooLarge:
                    Text("Try a shorter period or exclude transaction notes.", tableName: "PersonalPDFReport")
                case .invalidRecords, .totalsOverflow:
                    Text("Report totals could not be verified. No file was shared.", tableName: "PersonalPDFReport")
                case .couldNotWrite:
                    Text("Could not create the PDF. Try again.", tableName: "PersonalPDFReport")
                }
            }
        } header: { Text("PDF financial report", tableName: "PersonalPDFReport") }
        footer: {
            Text("The PDF is a report, not a backup. It contains financial information you choose to share.", tableName: "PersonalPDFReport")
        }
    }
}
