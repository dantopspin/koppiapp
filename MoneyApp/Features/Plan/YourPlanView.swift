import SwiftUI

/// Payday, what is set aside, and the sum behind Plan's number.
struct YourPlanView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var typed = ""
    @FocusState private var typing: Bool

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    var body: some View {
        Form {
            if store.hasActivatedBudget {
                payday
                setAside
                workings
                links
            } else {
                EmptyLine("Set up a budget to see your payday.")
                    .listRowBackground(Self.row)
            }
        }
        .font(.medeo(17))
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .tint(KoppiColor.accent)
        .modifier(SoftScrollEdges())
        .navigationTitle("Your plan")
        .navigationBarTitleDisplayMode(.large)
        .safeAreaInset(edge: .bottom) { UndoBanner() }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            // The number pad has no return key of its own.
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { typing = false }
            }
        }
        .onChange(of: typing) { _, on in
            if on { typed = plain(store.plan.setAside ?? 0) } else { commit() }
        }
        .onDisappear { if typing { commit() } }
    }

    private var payday: some View {
        let tomorrow = store.calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
        let rhythm = store.plan.rhythm ?? .monthly
        return Section {
            DatePicker("Next payday",
                       selection: Binding(get: { store.plan.end },
                                          set: { store.updatePlan(payday: $0, rhythm: rhythm) }),
                       in: tomorrow..., displayedComponents: .date)
            Picker("Repeats", selection: Binding(get: { rhythm },
                                                 set: { store.updatePlan(payday: store.plan.end, rhythm: $0) })) {
                ForEach(PayRhythm.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Payday").formNote()
        }
        .listRowBackground(Self.row)
    }

    private var setAside: some View {
        let value = store.plan.setAside ?? 0
        let step = Money(major: 50, currencyCode: store.currencyCode).minorUnits
        return Section {
            HStack(spacing: Space.m) {
                Text("Put aside")
                Group {
                    if hidden {
                        amount(value).frame(maxWidth: .infinity, alignment: .trailing)
                    } else {
                        TextField("0", text: Binding(
                            get: { typing ? typed : Money(minorUnits: value, currencyCode: store.currencyCode).shown(main: store.currencyCode) },
                            set: { typed = $0 }))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($typing)
                            .accessibilityLabel(Text("Put aside"))
                            .groupedAmount($typed, currencyCode: store.currencyCode)
                    }
                }
                .fontWeight(.semibold)
                Stepper("Put aside",
                        onIncrement: { store.setAside(value + step) },
                        onDecrement: { store.setAside(value - step) })
                .labelsHidden()
                .disabled(typing)
            }
        } header: {
            Text("Set aside").formNote()
        } footer: {
            VStack(alignment: .leading) {
                Text("Kept until payday. It comes out of your daily number.")
                // A typed figure above this is brought down to it, so say what it is.
                if !hidden {
                    Text("The most you can put aside is \(Money(minorUnits: store.maxSetAside, currencyCode: store.currencyCode).shown(main: store.currencyCode)).")
                }
            }
            .formNote()
        }
        .listRowBackground(Self.row)
    }

    /// The figure as it is typed: no symbol, nothing for zero.
    private func plain(_ minorUnits: Int) -> String {
        guard minorUnits != 0 else { return "" }
        let value = Money(minorUnits: minorUnits, currencyCode: store.currencyCode).decimalValue
        return LiveAmountFormat.display(NSDecimalNumber(decimal: value).stringValue, locale: .current)
    }

    private func commit() {
        if typed.isEmpty { store.setAside(0); return }
        let digits = CurrencyInfo.fractionDigits(for: store.currencyCode)
        guard let value = LiveAmountFormat.canonical(typed, locale: .current, fractionDigits: digits)
                .flatMap(LiveAmountFormat.decimal),
              let money = Money.checked(major: value, currencyCode: store.currencyCode) else { return }
        store.setAside(money.minorUnits)
    }

    private var workings: some View {
        let out = store.periodOutgoings(plan: store.plan, payments: store.payments, bills: store.bills, rates: store.rates)
        let aside = store.plan.setAside ?? 0
        let budget = store.plan.limit.minorUnits
        // Not clamped: when it has gone over, the sum should say by how much.
        let left = budget - out.bills - out.spent - aside
        let days = store.daysUntilPayday
        return Section {
            line("Money for this period", budget)
            line("Bills this period", -out.bills)
            line("Spent so far", -out.spent)
            line("Put aside", -aside)
            line("Until payday", left).fontWeight(.semibold)
            LabeledContent("Today's number") {
                amount(store.allowance.dailyAmount).contentTransition(.numericText())
            }
        } header: {
            Text("How your number is worked out").formNote()
        } footer: {
            // It is set from the start of the day, so it is not simply the line above
            // divided by the days: today's spending comes out of today's share.
            Text("Split over \(days) days from this morning, so what you spend today comes out of today's number.")
                .formNote()
        }
        .listRowBackground(Self.row)
        .animation(.smooth(duration: 0.25), value: aside)
    }

    private var links: some View {
        Section {
            NavigationLink {
                SpendCardsView()
            } label: {
                LabeledContent("Cards in To spend") {
                    Text(verbatim: "\(store.activeCards.count(where: \.isSpendable)) of \(store.activeCards.count)")
                }
            }
            NavigationLink {
                NotBuiltYet(title: "Category limits")
            } label: {
                LabeledContent("Category limits") { Text(verbatim: "\(store.plan.categoryLimits.count) set") }
            }
        }
        .listRowBackground(Self.row)
    }

    private func line(_ title: LocalizedStringKey, _ minorUnits: Int) -> some View {
        LabeledContent(title) { amount(minorUnits).contentTransition(.numericText()) }
    }

    private func amount(_ minorUnits: Int) -> Amount {
        Amount(Money(minorUnits: abs(minorUnits), currencyCode: store.currencyCode),
               prefix: minorUnits < 0 ? "−" : "")
    }
}

/// Which cards count toward the daily number.
private struct SpendCardsView: View {
    @Environment(MoneyStore.self) private var store

    var body: some View {
        Form {
            Section {
                ForEach(store.activeCards) { card in
                    // Money saved for a goal can't also be money to spend. Say so,
                    // rather than let the switch spring back.
                    let held = !card.isSpendable && store.hasLinkedSavingsGoal(cardID: card.id)
                    Toggle(isOn: Binding(get: { card.isSpendable },
                                         set: { store.setSpendable($0, forCardID: card.id) })) {
                        Text(verbatim: card.name)
                        if held { Text("Holds a savings goal").formNote() }
                    }
                    .disabled(held)
                }
            } footer: {
                Text("Cards switched on make up your daily number.").formNote()
            }
            .listRowBackground(Color(light: 0xF8F8F9, dark: 0x1C1C1E))
        }
        .font(.medeo(17))
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        // A switch is a control, not an icon: it keeps Apple's own colour.
        .navigationTitle("Cards in To spend")
        .navigationBarTitleDisplayMode(.inline)
    }
}
