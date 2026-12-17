import SwiftUI

/// Payday, what is set aside, and the sum behind Plan's number.
struct YourPlanView: View {
    @Environment(MoneyStore.self) private var store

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
    }

    private var payday: some View {
        let tomorrow = store.calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
        let rhythm = store.plan.rhythm ?? .monthly
        return Section("Payday") {
            DatePicker("Next payday",
                       selection: Binding(get: { store.plan.end },
                                          set: { store.updatePlan(payday: $0, rhythm: rhythm) }),
                       in: tomorrow..., displayedComponents: .date)
            Picker("Repeats", selection: Binding(get: { rhythm },
                                                 set: { store.updatePlan(payday: store.plan.end, rhythm: $0) })) {
                ForEach(PayRhythm.allCases) { Text($0.title).tag($0) }
            }
        }
        .listRowBackground(Self.row)
    }

    private var setAside: some View {
        let value = store.plan.setAside ?? 0
        let step = Money(major: 50, currencyCode: store.currencyCode).minorUnits
        return Section {
            Stepper {
                LabeledContent("Put aside") { amount(value).fontWeight(.semibold) }
            } onIncrement: {
                store.setAside(value + step)
            } onDecrement: {
                store.setAside(value - step)
            }
        } header: {
            Text("Set aside")
        } footer: {
            Text("Kept until payday. It comes out of your daily number.")
        }
        .listRowBackground(Self.row)
    }

    private var workings: some View {
        let out = store.periodOutgoings(plan: store.plan, payments: store.payments, bills: store.bills, rates: store.rates)
        let aside = store.plan.setAside ?? 0
        let budget = store.plan.limit.minorUnits
        // Not clamped: when it has gone over, the sum should say by how much.
        let left = budget - out.bills - out.spent - aside
        let days = store.daysUntilPayday
        return Section("How your number is worked out") {
            line("Money for this period", budget)
            line("Bills this period", -out.bills)
            line("Spent so far", -out.spent)
            line("Put aside", -aside)
            line("Until payday", left).fontWeight(.semibold)
            LabeledContent("A day, for \(days) days") {
                amount(store.allowance.dailyAmount).contentTransition(.numericText())
            }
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
                    Toggle(card.name, isOn: Binding(get: { card.isSpendable },
                                                    set: { store.setSpendable($0, forCardID: card.id) }))
                }
            } footer: {
                Text("Cards switched on make up your daily number.")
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
