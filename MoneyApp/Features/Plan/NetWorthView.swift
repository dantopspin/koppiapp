import Charts
import SwiftUI

/// Everything you have, minus what you owe.
struct NetWorthView: View {
    let showDebts: () -> Void

    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var editingCard: Card?
    @State private var editor: ThingEditor?

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var currency: String { store.currencyCode }

    var body: some View {
        let worth = store.netWorth
        let cards = store.cards.filter { card in
            card.isActive || store.balanceValuation(of: card).balance.minorUnits != 0
        }
        let open = store.debts.filter(\.isOpen)
        ScrollView {
            VStack(spacing: 0) {
                total(worth)

                header("Cards", amount: Money(minorUnits: worth.cards, currencyCode: currency))
                ForEach(cards) { card in
                    Button { editingCard = card } label: {
                        row(symbol: card.symbol ?? "creditcard", title: card.name,
                            detail: !card.isActive ? AppLanguage.localized("Archived") : card.isSpendable ? AppLanguage.localized("In daily number") : AppLanguage.localized("Not in daily number"),
                            amount: store.balanceValuation(of: card).balance, prefix: "",
                            divided: card.id != cards.last?.id)
                    }
                    .buttonStyle(.plain)
                }

                header("Things you own", amount: Money(minorUnits: worth.things, currencyCode: currency))
                if store.things.isEmpty {
                    EmptyLine("Savings pots, deposits, a car. Update the value when it changes.")
                } else {
                    ForEach(store.things) { thing in
                        Button { editor = ThingEditor(thing: thing) } label: {
                            row(symbol: "shippingbox", title: thing.name,
                                detail: AppLanguage.localized("Updated \(thing.updatedOn.formatted(.dateTime.day().month(.abbreviated)))"),
                                amount: thing.value, prefix: "", divided: thing.id != store.things.last?.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button { editor = ThingEditor(thing: nil) } label: {
                    Text("Add something you own")
                        .font(.medeo(16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.tappable, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, Space.l)

                if !open.isEmpty {
                    header("Debts", amount: Money(minorUnits: worth.owedToYou.subtractingClamped(worth.youOwe),
                                                  currencyCode: currency))
                    debtRow(open, .iOwe, title: AppLanguage.localized("You owe"), value: worth.youOwe, prefix: "−")
                    debtRow(open, .owedToMe, title: AppLanguage.localized("Owed to you"), value: worth.owedToYou, prefix: "")
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
        }
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Net worth")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add something you own", systemImage: "plus") { editor = ThingEditor(thing: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editingCard) {
            EditCardView(card: $0, balance: store.availableBalance(of: $0), defaultCurrency: store.currencyCode)
        }
        .sheet(item: $editor) { ThingEditorView(editing: $0.thing) }
        // Today's point follows whatever was just changed here.
        .onAppear { _ = store.saveNetWorthObservation() }
        .onChange(of: worth) { _, _ in _ = store.saveNetWorthObservation() }
    }

    private func total(_ worth: NetWorth) -> some View {
        let trend = NetWorthTrend(observations: store.netWorthHistory, preferredCurrency: currency,
                                  selectedCurrency: nil)
        let points = trend.currencyCode == currency ? Array(trend.points.suffix(30)) : []
        return VStack(alignment: .leading, spacing: Space.s) {
            Text("Everything you have, minus what you owe")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(Money(minorUnits: worth.total, currencyCode: currency))
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(worth.isComplete ? "Saved automatically every day you open Koppi"
                 : "Some balances aren't counted, so this isn't the full total")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            if points.count > 1, let first = points.first {
                Chart(points) { point in
                    LineMark(x: .value("Day", point.date), y: .value("Total", point.minorUnits))
                        .foregroundStyle(KoppiColor.violet)
                    PointMark(x: .value("Day", point.date), y: .value("Total", point.minorUnits))
                        .foregroundStyle(KoppiColor.violet)
                        .symbolSize(24)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 72)
                .padding(.top, Space.s)
                .accessibilityLabel(Text("Net worth over time"))
                HStack {
                    Text(first.date, format: Date.FormatStyle(timeZone: NetWorthTrend.calendar.timeZone)
                        .day().month(.abbreviated))
                    Spacer()
                    if worth.isComplete {
                        Text("Today")
                    } else if let last = points.last {
                        Text(last.date, format: Date.FormatStyle(timeZone: NetWorthTrend.calendar.timeZone)
                            .day().month(.abbreviated))
                    }
                }
                .font(.medeo(11, relativeTo: .caption2))
                .foregroundStyle(KoppiColor.secondary)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func header(_ title: LocalizedStringKey, amount: Money) -> some View {
        HStack {
            SectionTitle(title)
            Amount(amount)
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .frame(height: 32)
        .padding(.top, Space.xxl)
    }

    private func row(symbol: String, title: String, detail: String, amount: Money, prefix: String,
                     divided: Bool) -> some View {
        ListRow(symbol: symbol, title: title, detail: detail, amount: amount, prefix: prefix, divided: divided)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func debtRow(_ open: [Debt], _ direction: Debt.Direction, title: String, value: Int,
                         prefix: String) -> some View {
        let count = open.filter { $0.direction == direction }.count
        if count > 0 {
            Button(action: showDebts) {
                row(symbol: "person", title: title, detail: AppLanguage.localized("\(count) open"),
                    amount: Money(minorUnits: value, currencyCode: currency), prefix: prefix, divided: true)
            }
            .buttonStyle(.plain)
        }
    }
}

private struct ThingEditor: Identifiable {
    let id = UUID()
    let thing: OwnedThing?
}

/// Something you own: its name and what it's worth now.
private struct ThingEditorView: View {
    let editing: OwnedThing?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var currency = ""
    @State private var opened = false
    @State private var problem = false
    @State private var confirmDelete = false
    @State private var saved = 0
    @FocusState private var naming: Bool

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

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
                        TextField("Car", text: $name)
                            .multilineTextAlignment(.trailing)
                            .focused($naming)
                    }
                    LabeledContent("What it's worth") {
                        TextField("0", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                    Picker("Currency", selection: $currency) {
                        ForEach(Locale.commonISOCurrencyCodes, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .pickerStyle(.navigationLink)
                }
                .listRowBackground(Self.row)

                if editing != nil {
                    Section {
                        Button("Delete", role: .destructive) { confirmDelete = true }
                            .frame(maxWidth: .infinity)
                            .confirmationDialog("Delete this?", isPresented: $confirmDelete, titleVisibility: .visible) {
                                Button("Delete \(editing?.name ?? "")", role: .destructive) {
                                    if let editing, store.deleteThing(editing) { dismiss() } else { problem = true }
                                }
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
            .navigationTitle("Something you own")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(title.isEmpty || (money?.minorUnits ?? 0) <= 0)
                }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                currency = editing?.value.currencyCode ?? store.currencyCode
                if let editing {
                    name = editing.name
                    amount = LiveAmountFormat.display(
                        NSDecimalNumber(decimal: editing.value.decimalValue).stringValue, locale: .current)
                } else {
                    naming = true
                }
            }
            .alert("Couldn't save", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the name and amount, then try again.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard let money, money.minorUnits > 0, !title.isEmpty else { return }
        let thing = OwnedThing(id: editing?.id ?? UUID(), name: String(title.prefix(TextLimit.name)),
                               value: money, updatedOn: store.now)
        guard store.saveThing(thing, original: editing) else { problem = true; return }
        saved += 1
        dismiss()
    }
}
