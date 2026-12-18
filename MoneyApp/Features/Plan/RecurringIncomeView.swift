import SwiftUI

/// Money expected on a schedule. It counts only once marked received.
struct RecurringIncomeView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var editor: IncomeEditor?
    @State private var confirming = false
    @State private var problem = false
    @State private var received = 0

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    var body: some View {
        let incomes = store.activeRecurringIncomes
        ScrollView {
            VStack(spacing: 0) {
                if let next = incomes.first {
                    expected(next)
                    SectionTitle("Income")
                        .frame(height: 32)
                        .padding(.top, Space.xxl)
                    ForEach(incomes) { income in
                        Button { editor = IncomeEditor(income: income) } label: {
                            ListRow(symbol: "arrow.down.to.line", title: income.name,
                                    detail: "\(store.card(id: income.cardID)?.name ?? "") · \(cadence(income.repeats))",
                                    amount: income.amount, divided: income.id != incomes.last?.id)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    receive(next)
                    Text("Expected income does not raise your daily allowance until you tap Mark received. Tap a row to edit it.")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Space.l)
                } else {
                    EmptyLine("No recurring income yet.")
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
        }
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Recurring income")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add income", systemImage: "plus") { editor = IncomeEditor(income: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editor) { IncomeEditorView(editing: $0.income) }
        .alert("Couldn't mark it received", isPresented: $problem) {
            Button("OK", role: .cancel) {}
        }
        .haptic(.success, trigger: received)
    }

    private func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    private func expected(_ income: RecurringIncome) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Next expected")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(income.amount)
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(verbatim: "\(income.name) · \(day(income.nextExpectedDate))")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Money that hasn't arrived can't be logged, so the button waits for the day.
    private func receive(_ income: RecurringIncome) -> some View {
        let due = store.calendar.startOfDay(for: income.nextExpectedDate) <= store.startOfToday
        let account = store.card(id: income.cardID)?.name ?? ""
        let amount = hidden ? "••••" : income.amount.shown(main: store.currencyCode)
        return Button { confirming = true } label: {
            Text(verbatim: due ? AppLanguage.localized("Mark received") : AppLanguage.localized("Mark received on \(day(income.nextExpectedDate))"))
                .font(.medeo(16, weight: .semibold))
                .foregroundStyle(due ? Color.white : KoppiColor.secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(due ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!due)
        .padding(.top, Space.l)
        .confirmationDialog("Did it arrive?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Add \(amount) to \(account)") {
                if store.confirmRecurringIncome(id: income.id, expectedDate: income.nextExpectedDate) {
                    received += 1
                } else {
                    problem = true
                }
            }
        }
    }
}

private func cadence(_ repeats: Bill.Repeat) -> String {
    switch repeats {
    case .weekly: AppLanguage.localized("every week")
    case .everyTwoWeeks: AppLanguage.localized("every 2 weeks")
    case .monthly: AppLanguage.localized("every month")
    case .everyThreeMonths: AppLanguage.localized("every 3 months")
    case .yearly: AppLanguage.localized("every year")
    }
}

private struct IncomeEditor: Identifiable {
    let id = UUID()
    let income: RecurringIncome?
}

private struct IncomeEditorView: View {
    let editing: RecurringIncome?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var cardID: Card.ID?
    @State private var repeats = Bill.Repeat.monthly
    @State private var due = Date.now
    @State private var opened = false
    @State private var problem = false
    @State private var confirmCancel = false
    @State private var saved = 0
    @FocusState private var naming: Bool

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var currency: String { cardID.flatMap { store.card(id: $0)?.currencyCode } ?? store.currencyCode }

    private var money: Money? {
        LiveAmountFormat.canonical(amount, locale: .current, fractionDigits: CurrencyInfo.fractionDigits(for: currency))
            .flatMap(LiveAmountFormat.decimal)
            .flatMap { Money.checked(major: $0, currencyCode: currency) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("Salary", text: $name)
                            .multilineTextAlignment(.trailing)
                            .focused($naming)
                    }
                    LabeledContent("Amount") {
                        TextField("0", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                    Picker("Account", selection: $cardID) {
                        ForEach(store.activeCards) { Text($0.name).tag(Card.ID?.some($0.id)) }
                    }
                    Picker("Repeats", selection: $repeats) {
                        ForEach(Bill.Repeat.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    DatePicker("Next expected", selection: $due,
                               in: min(editing?.nextExpectedDate ?? store.startOfToday, store.startOfToday)...,
                               displayedComponents: .date)
                }
                .listRowBackground(Self.row)

                if let editing {
                    Section {
                        Button("Cancel recurring income", role: .destructive) { confirmCancel = true }
                            .frame(maxWidth: .infinity)
                            .confirmationDialog("Stop expecting this?", isPresented: $confirmCancel,
                                                titleVisibility: .visible) {
                                Button("Stop \(editing.name)", role: .destructive) {
                                    if store.cancelRecurringIncome(id: editing.id) { dismiss() } else { problem = true }
                                }
                            } message: {
                                Text("Money already received stays in your history.")
                            }
                    }
                    .listRowBackground(Self.row)
                }
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "New income" : "Edit income")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(title.isEmpty || cardID == nil || (money?.minorUnits ?? 0) <= 0)
                }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                if let editing {
                    name = editing.name
                    amount = LiveAmountFormat.display(
                        NSDecimalNumber(decimal: editing.amount.decimalValue).stringValue, locale: .current)
                    cardID = editing.cardID
                    repeats = editing.repeats
                    due = editing.nextExpectedDate
                } else {
                    cardID = store.activeCards.first { $0.id == store.defaultCardID }?.id ?? store.activeCards.first?.id
                    due = store.startOfToday
                    naming = true
                }
            }
            .alert("Couldn't save", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the amount and date, then try again.")
            }
        }
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard let money, let cardID, !title.isEmpty else { return }
        var income = editing ?? RecurringIncome(name: title, amount: money, cardID: cardID, nextExpectedDate: due)
        income.name = title
        income.amount = money
        income.cardID = cardID
        income.repeats = repeats
        income.nextExpectedDate = store.calendar.startOfDay(for: due)
        guard store.saveRecurringIncome(income) else { problem = true; return }
        saved += 1
        dismiss()
    }
}
