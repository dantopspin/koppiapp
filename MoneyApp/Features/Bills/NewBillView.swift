import SwiftUI

/// A bill to count before it happens.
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

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var money: Money? {
        guard let value = Decimal(string: amount.replacingOccurrences(of: ",", with: "."),
                                  locale: Locale(identifier: "en_US_POSIX")),
              let money = Money.checked(major: value, currencyCode: store.currencyCode),
              money.minorUnits > 0 else { return nil }
        return money
    }

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var valid: Bool {
        guard let money, !title.isEmpty else { return false }
        return !installments || money.minorUnits >= count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("Rent", text: $name)
                            .multilineTextAlignment(.trailing)
                            .focused($naming)
                    }
                    LabeledContent(installments ? "Total" : "Amount") {
                        TextField(Money(minorUnits: 0, currencyCode: store.currencyCode).shown(main: store.currencyCode, tidy: true),
                                  text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker("Category", selection: $category) {
                        ForEach(store.categories(isIncome: false), id: \.self) {
                            Text(verbatim: store.categoryName($0)).tag($0)
                        }
                    }
                    DatePicker("Next due", selection: $due, in: store.startOfToday..., displayedComponents: .date)
                    if installments {
                        LabeledContent("Repeats") { Text("Every month") }
                    } else {
                        Picker("Repeats", selection: $repeats) {
                            ForEach(Bill.Repeat.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                }
                .listRowBackground(Self.row)

                Section {
                    Toggle("Subscription", isOn: $subscription)
                        .disabled(installments)
                    Toggle("Monthly installments", isOn: $installments)
                    if installments {
                        Stepper("\(count) payments", value: $count, in: 2...120)
                    }
                } footer: {
                    if installments { Text("The total is split across the payments.") }
                }
                .listRowBackground(Self.row)
            }
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle("New bill")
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
                    naming = true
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
        let bill = Bill(name: title, amount: money, dueDate: store.calendar.startOfDay(for: due),
                        repeats: installments ? .monthly : repeats,
                        systemImage: store.categorySymbol(category), category: category,
                        isSubscription: subscription && !installments)
        let done = installments
            ? store.addInstallments(bill, count: count, seriesID: series,
                                    ledgerGeneration: generation ?? store.ledgerGeneration)
            : store.addBill(bill)
        guard done else { problem = true; return }
        saved += 1
        dismiss()
    }
}
