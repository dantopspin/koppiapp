import SwiftUI

/// A bill to count before it happens: a new one, or an edit to one.
struct NewBillView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var amount = ""
    @State private var category = SpendCategory.home
    @State private var due = Date.now
    @State private var repeats = Bill.Repeat.monthly
    @State private var subscription = false
    @State private var installments = false
    @State private var count = 3
    @State private var saved = 0
    @State private var problem = false
    @State private var series = UUID()
    @State private var generation: UUID?
    @FocusState private var naming: Bool

    /// Set when editing. Changes apply from the next unpaid date on.
    private let editing: Bill?
    /// Opened from Subscriptions: the same bill, asked for in that screen's words.
    private let asSubscription: Bool
    private let prefilled: Bool
    private let foundCurrency: String?
    @State private var addAnyway = false
    /// What the fields held on opening, so saving an untouched bill changes nothing.
    @State private var opened: [String] = []

    init(editing bill: Bill? = nil, subscription isSubscription: Bool = false,
         suggestion: RecurringSuggestions.Candidate? = nil) {
        editing = bill
        asSubscription = isSubscription
        prefilled = suggestion != nil
        foundCurrency = suggestion?.amount.currencyCode
        if isSubscription {
            _subscription = State(initialValue: true)
            _category = State(initialValue: .bills)
        }
        if let suggestion {
            _name = State(initialValue: suggestion.name)
            _amount = State(initialValue: LiveAmountFormat.display(
                NSDecimalNumber(decimal: suggestion.amount.decimalValue).stringValue, locale: .current))
            _category = State(initialValue: suggestion.category)
            _due = State(initialValue: suggestion.nextDue)
            _repeats = State(initialValue: suggestion.repeats)
        }
        guard let bill else { return }
        _name = State(initialValue: bill.name)
        _amount = State(initialValue: LiveAmountFormat.display(
            NSDecimalNumber(decimal: bill.amount.decimalValue).stringValue, locale: .current))
        _category = State(initialValue: bill.category ?? .bills)
        _repeats = State(initialValue: bill.repeats)
        _subscription = State(initialValue: bill.isSubscription == true)
    }

    private var currency: String { editing?.amount.currencyCode ?? foundCurrency ?? store.currencyCode }

    private var fields: [String] {
        [name, amount, "\(category)", due.formatted(date: .numeric, time: .omitted), repeats.rawValue, "\(subscription)"]
    }

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var money: Money? {
        guard let value = LiveAmountFormat.canonical(amount, locale: .current,
                                                     fractionDigits: CurrencyInfo.fractionDigits(for: currency))
                .flatMap(LiveAmountFormat.decimal),
              let money = Money.checked(major: value, currencyCode: currency),
              money.minorUnits > 0 else { return nil }
        return money
    }

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var duplicate: Bool {
        guard asSubscription, editing == nil, !title.isEmpty else { return false }
        let typed = MerchantRule.normalized(title)
        return store.subscriptionsModel.summary.active.contains { MerchantRule.normalized($0.name) == typed }
    }

    private var valid: Bool {
        guard let money, !title.isEmpty, !duplicate || addAnyway else { return false }
        return !installments || money.minorUnits >= count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField(asSubscription ? "Netflix" : "Rent", text: $name)
                            .multilineTextAlignment(.trailing)
                            .focused($naming)
                    }
                    LabeledContent(asSubscription ? LocalizedStringKey("Price") : installments ? "Total" : "Amount") {
                        TextField(Money(minorUnits: 0, currencyCode: currency).shown(main: store.currencyCode, tidy: true),
                                  text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                    if !asSubscription {
                        Picker("Category", selection: $category) {
                            ForEach(store.categories(isIncome: false), id: \.self) {
                                Text(verbatim: store.categoryName($0)).tag($0)
                            }
                        }
                    }
                    DatePicker(asSubscription ? LocalizedStringKey("Next renewal") : "Next due", selection: $due,
                               in: store.startOfToday..., displayedComponents: .date)
                    if installments {
                        LabeledContent("Repeats") { Text("Every month") }
                    } else {
                        Picker("Repeats", selection: $repeats) {
                            ForEach(Bill.Repeat.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                }
                .listRowBackground(Self.row)

                if duplicate {
                    Section {
                        Text("**Possible duplicate.** \(title) is already in your subscriptions.")
                            .font(.medeo(15, relativeTo: .subheadline))
                    }
                    .listRowBackground(Color(light: 0xFFF4D6, dark: 0x3A2F10))

                    Section {
                        Toggle("Add anyway", isOn: $addAnyway)
                    }
                    .listRowBackground(Self.row)
                }

                if !asSubscription {
                    Section {
                        Toggle("Subscription", isOn: $subscription)
                            .disabled(installments)
                        if editing == nil { Toggle("Monthly installments", isOn: $installments) }
                        if installments {
                            Stepper("\(count) payments", value: $count, in: 2...120)
                        }
                    } footer: {
                        Group {
                            if installments { Text("The total is split across the payments.") }
                            if editing != nil { Text("Changes apply from the next unpaid date. Paid ones stay as they were.") }
                        }
                        .formNote()
                    }
                    .listRowBackground(Self.row)
                }
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(asSubscription ? (editing == nil ? "New subscription" : "Edit subscription")
                             : editing == nil ? "New bill" : "Edit bill")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(!valid)
                }
            }
            .onChange(of: installments) { _, on in if on { subscription = false } }
            .onAppear {
                if generation == nil {
                    generation = store.ledgerGeneration
                    if let editing {
                        due = store.nextEditableDue(for: editing)
                        opened = fields
                    } else if !prefilled {
                        naming = true
                    }
                }
            }
            .alert("Couldn't save the bill", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the amount and date, then try again.")
            }
        }
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard let money, valid else { return }
        if editing != nil, fields == opened { dismiss(); return }
        // Keep a bill's own icon unless its category changed.
        let symbol = editing.map { ($0.category ?? .bills) == category ? $0.systemImage : store.categorySymbol(category) }
            ?? store.categorySymbol(category)
        let bill = Bill(name: title, amount: money, dueDate: store.calendar.startOfDay(for: due),
                        repeats: installments ? .monthly : repeats,
                        systemImage: symbol, category: category,
                        isSubscription: subscription && !installments)
        let done: Bool
        if let editing {
            done = store.replaceBillSeries(editing, with: bill)
        } else if installments {
            done = store.addInstallments(bill, count: count, seriesID: series,
                                         ledgerGeneration: generation ?? store.ledgerGeneration)
        } else {
            done = store.addBill(bill)
        }
        guard done else { problem = true; return }
        saved += 1
        dismiss()
    }
}
