import SwiftUI

/// Money lent and borrowed. It never changes the daily number.
struct DebtsView: View {
    @Environment(MoneyStore.self) private var store
    @State private var editor: DebtEditor?
    @State private var deleting: Debt?
    @State private var changed = 0

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    var body: some View {
        let open = store.debts.filter(\.isOpen)
            .sorted { ($0.dueDate ?? .distantFuture, $0.createdOn) < ($1.dueDate ?? .distantFuture, $1.createdOn) }
        let settled = store.debts.filter { !$0.isOpen }
            .sorted { ($0.settledOn ?? .distantPast) > ($1.settledOn ?? .distantPast) }
        List {
            Group {
                HStack(spacing: Space.s) {
                    card("You owe", store.openDebtsTotal(.iOwe))
                    card("Owed to you", store.openDebtsTotal(.owedToMe))
                }
                SectionTitle("Open")
                    .frame(height: 32)
                    .padding(.top, Space.xxl)
                if open.isEmpty {
                    EmptyLine("Nothing open.")
                } else {
                    ForEach(open, id: \.rowKey) { row($0, last: $0.id == open.last?.id) }
                }
                if !settled.isEmpty {
                    SectionTitle("Paid back")
                        .frame(height: 32)
                        .padding(.top, Space.xxl)
                    ForEach(settled, id: \.rowKey) { row($0, last: $0.id == settled.last?.id) }
                }
                Text("Swipe an open debt left to mark it paid back. Lending and borrowing never change your daily number.")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .padding(.vertical, Space.l)
            }
            .listRowSeparator(.hidden)
            .listRowBackground(KoppiColor.background)
            .listRowInsets(EdgeInsets(top: 0, leading: Space.xl, bottom: 0, trailing: Space.xl))
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .animation(.smooth(duration: 0.25), value: store.debts)
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Debts")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add debt", systemImage: "plus") { editor = DebtEditor(debt: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editor) { DebtEditorView(editing: $0.debt) }
        .haptic(.success, trigger: changed)
    }

    private func card(_ title: LocalizedStringKey, _ money: Money) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(title)
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(money)
                .font(.medeo(28, weight: .semibold, relativeTo: .title))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func detail(_ debt: Debt) -> String {
        var parts: [String] = []
        if debt.isOpen { parts.append(debt.direction == .iOwe ? AppLanguage.localized("You owe") : AppLanguage.localized("Owes you")) }
        if !debt.note.isEmpty { parts.append(debt.note) }
        if let date = debt.isOpen ? debt.dueDate : debt.settledOn {
            parts.append(date.formatted(.dateTime.day().month(.abbreviated)))
        }
        return parts.joined(separator: " · ")
    }

    private func row(_ debt: Debt, last: Bool) -> some View {
        Button { editor = DebtEditor(debt: debt) } label: {
            ListRow(symbol: "person", title: debt.person, detail: detail(debt), amount: debt.amount, divided: !last)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .confirmationDialog("Delete this debt?", isPresented: Binding(
            get: { deleting?.id == debt.id }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if store.deleteDebt(debt) { changed += 1 } }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if debt.isOpen {
                Button("Paid back") { if store.settle(debt) { changed += 1 } }.tint(KoppiColor.violet)
            } else {
                Button("Reopen") { if store.reopen(debt) { changed += 1 } }.tint(KoppiColor.violet)
            }
            Button("Delete") { deleting = debt }.tint(.red)
        }
    }
}

private extension Debt {
    /// A new identity on each side, so a row leaves one list and appears in the
    /// other instead of flying across the headings with its swipe still open.
    var rowKey: String { "\(isOpen ? "open" : "paid")-\(id.uuidString)" }
}

private struct DebtEditor: Identifiable {
    let id = UUID()
    let debt: Debt?
}

private struct DebtEditorView: View {
    let editing: Debt?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var direction = Debt.Direction.iOwe
    @State private var person = ""
    @State private var amount = ""
    @State private var note = ""
    @State private var dated = false
    @State private var due = Date.now
    @State private var opened = false
    @State private var problem = false
    @State private var saved = 0
    @FocusState private var naming: Bool

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var name: String { person.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var currency: String { editing?.amount.currencyCode ?? store.currencyCode }

    private var money: Money? {
        LiveAmountFormat.canonical(amount, locale: .current, fractionDigits: CurrencyInfo.fractionDigits(for: currency))
            .flatMap(LiveAmountFormat.decimal)
            .flatMap { Money.checked(major: $0, currencyCode: currency) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Direction", selection: $direction) {
                        Text("I owe").tag(Debt.Direction.iOwe)
                        Text("Owed to me").tag(Debt.Direction.owedToMe)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                Section {
                    LabeledContent("Name") {
                        TextField("Name", text: $person)
                            .multilineTextAlignment(.trailing)
                            .focused($naming)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Amount") {
                        TextField("0", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                    LabeledContent("What for") {
                        TextField("Optional", text: $note)
                            .multilineTextAlignment(.trailing)
                    }
                    Toggle("Due date", isOn: $dated)
                    if dated {
                        DatePicker("Due", selection: $due, displayedComponents: .date)
                    }
                }
                .listRowBackground(Self.row)
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "New debt" : "Edit debt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(name.isEmpty || (money?.minorUnits ?? 0) <= 0)
                }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                if let editing {
                    direction = editing.direction
                    person = editing.person
                    amount = LiveAmountFormat.display(
                        NSDecimalNumber(decimal: editing.amount.decimalValue).stringValue, locale: .current)
                    note = editing.note
                    dated = editing.dueDate != nil
                    due = editing.dueDate ?? store.now
                } else {
                    due = store.now
                    naming = true
                }
            }
            .alert("Couldn't save the debt", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the name and amount, then try again.")
            }
        }
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard let money, money.minorUnits > 0, !name.isEmpty else { return }
        let debt = Debt(id: editing?.id ?? UUID(), person: String(name.prefix(TextLimit.name)), amount: money,
                        direction: direction, dueDate: dated ? due : nil,
                        note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                        createdOn: editing?.createdOn ?? store.now, settledOn: editing?.settledOn)
        guard store.saveDebt(debt, original: editing) else { problem = true; return }
        saved += 1
        dismiss()
    }
}
