import SwiftUI

/// Every bill still to pay, as a list or on a calendar.
struct BillsView: View {
    @Environment(MoneyStore.self) private var store

    private enum Mode: String, CaseIterable { case list = "List", calendar = "Calendar" }

    @State private var mode = Mode.list
    @State private var day: Date?
    @State private var adding = false
    @State private var stopping: Bill?
    @State private var editing: Bill?
    @State private var paid = 0

    var body: some View {
        let due = store.billsDueBeforePayday
        let unpaid = store.bills.filter { !$0.isPaid }.sorted { $0.dueDate < $1.dueDate }
        // Only bills with nothing this period, once each. Next month's repeats are not news.
        var listed = Set(store.billsThisPeriod.map(\.recurringID))
        let later = unpaid.filter { $0.dueDate >= store.plan.end && listed.insert($0.recurringID).inserted }

        List {
            Group {
                summary(due)
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.vertical, Space.s)

                if mode == .list {
                    if due.isEmpty && later.isEmpty { EmptyLine("No bills yet.") }
                    rows(due)
                    if !later.isEmpty {
                        SectionTitle("After payday").padding(.top, Space.l)
                        rows(later)
                    }
                    if !due.isEmpty {
                        note("Tap a bill to edit it. Swipe left to mark it paid.")
                    }
                } else {
                    BillCalendar(calendar: store.calendar, marked: unpaid.map(\.dueDate), selected: $day)
                        .tint(KoppiColor.violet)
                    let chosen = unpaid.filter { store.calendar.isDate($0.dueDate, inSameDayAs: day ?? store.startOfToday) }
                    if chosen.isEmpty { note("No bills on this day") } else { rows(chosen) }
                }
            }
            .listRowSeparator(.hidden)
            .listRowBackground(KoppiColor.background)
            .listRowInsets(EdgeInsets(top: 0, leading: Space.xl, bottom: 0, trailing: Space.xl))
        }
        .listStyle(.plain)
        .animation(.smooth(duration: 0.25), value: store.bills)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Bills")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add bill", systemImage: "plus") { adding = true }
                    .tint(KoppiColor.accent)
            }
        }
        .safeAreaInset(edge: .bottom) { UndoBanner() }
        .sheet(isPresented: $adding) { NewBillView() }
        .sheet(item: $editing) { NewBillView(editing: $0) }
        .haptic(.success, trigger: paid)
    }

    private func summary(_ due: [Bill]) -> some View {
        let total = due.reduce(0) { $0 + $1.reservedUnits(in: store.currencyCode, rates: store.rates, unresolvedHold: 0) }
        let count = due.count == 1 ? "1 bill" : "\(due.count) bills"
        let until = store.hasActivatedBudget
            ? " · " + store.plan.end.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            : ""
        return VStack(alignment: .leading, spacing: Space.s) {
            Text("Due before payday")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(Money(minorUnits: total, currencyCode: store.currencyCode))
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(verbatim: count + until)
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(light: 0xF8F8F9, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.bottom, Space.s)
    }

    private func rows(_ bills: [Bill]) -> some View {
        ForEach(bills) { bill in
            let payable = store.canMarkPaid(bill)
            let stoppable = bill.seriesClosed != true && bill.dueDate >= store.startOfToday
            Button {
                // Installments are a fixed schedule, and a stopped bill is history.
                if !bill.isInstallment && bill.seriesClosed != true { editing = bill }
            } label: {
                ListRow(symbol: bill.systemImage,
                        title: bill.name,
                        detail: detail(bill),
                        amount: bill.amount,
                        divided: bill.id != bills.last?.id)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
                .confirmationDialog("Stop this bill?", isPresented: Binding(
                    get: { stopping?.id == bill.id }, set: { if !$0 { stopping = nil } }
                ), titleVisibility: .visible) {
                    Button("Stop \(bill.name)", role: .destructive) { _ = store.stopBillSeries(bill) }
                } message: {
                    Text("Future payments are removed. Paid and overdue ones stay.")
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: payable) {
                    if payable {
                        Button("Mark paid") { if store.markPaid(bill) { paid += 1 } }
                            .tint(KoppiColor.violet)
                    }
                    if stoppable {
                        Button("Stop") { stopping = bill }.tint(.red)
                    }
                }
        }
    }

    private func detail(_ bill: Bill) -> String {
        let date = bill.dueDate.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        if let count = bill.installmentCount {
            return "\(date) · \((bill.occurrenceIndex ?? 0) + 1) of \(count)"
        }
        let repeats = switch bill.repeats {
        case .weekly: "weekly"
        case .everyTwoWeeks: "every 2 weeks"
        case .monthly: "monthly"
        case .everyThreeMonths: "every 3 months"
        case .yearly: "yearly"
        }
        return "\(date) · \(repeats)"
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.l)
    }
}

/// Apple's calendar, with a dot under each day something is due.
private struct BillCalendar: UIViewRepresentable {
    let calendar: Calendar
    let marked: [Date]
    @Binding var selected: Date?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICalendarView {
        let view = UICalendarView()
        view.calendar = calendar
        view.tintColor = UIColor(KoppiColor.violet)
        view.delegate = context.coordinator
        let selection = UICalendarSelectionSingleDate(delegate: context.coordinator)
        selection.selectedDate = selected.map { components($0) }
        view.selectionBehavior = selection
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UICalendarView, context: Context) {
        let changed = context.coordinator.parent.marked + marked
        context.coordinator.parent = self
        view.reloadDecorations(forDateComponents: changed.map { components($0) }, animated: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UICalendarView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let fitted = uiView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        return CGSize(width: width, height: fitted.height)
    }

    private func components(_ date: Date) -> DateComponents {
        calendar.dateComponents([.calendar, .era, .year, .month, .day], from: date)
    }

    @MainActor
    final class Coordinator: NSObject, UICalendarViewDelegate, UICalendarSelectionSingleDateDelegate {
        var parent: BillCalendar
        init(_ parent: BillCalendar) { self.parent = parent }

        func calendarView(_ calendarView: UICalendarView,
                          decorationFor dateComponents: DateComponents) -> UICalendarView.Decoration? {
            guard let date = parent.calendar.date(from: dateComponents),
                  parent.marked.contains(where: { parent.calendar.isDate($0, inSameDayAs: date) }) else { return nil }
            return .default(color: UIColor(KoppiColor.violet), size: .medium)
        }

        func dateSelection(_ selection: UICalendarSelectionSingleDate, didSelectDate dateComponents: DateComponents?) {
            parent.selected = dateComponents.flatMap { parent.calendar.date(from: $0) }
        }
    }
}
