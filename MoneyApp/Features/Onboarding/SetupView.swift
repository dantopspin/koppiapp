import SwiftUI

/// Cards and payday: the two things the daily number needs.
struct SetupView: View {
    let done: () -> Void

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var adding: Card?
    @State private var payday = Date.now
    @State private var rhythm = PayRhythm.monthly
    @State private var opened = false

    private var tomorrow: Date {
        store.calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
    }

    private var ready: Bool { !store.activeCards.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.activeCards) { card in
                        LabeledContent {
                            if let balance = store.availableBalance(of: card) { Amount(balance) }
                        } label: {
                            Text(verbatim: card.name)
                        }
                    }
                    Button("Add card", systemImage: "plus") {
                        adding = Card(name: "", currencyCode: store.currencyCode, tint: .ocean, openingBalance: 0)
                    }
                } header: {
                    caption("Your money")
                } footer: {
                    caption("Add the bank card or cash you spend from, with its balance.")
                }
                .modifier(SettingsRowStyle())

                Section {
                    DatePicker("Next payday", selection: $payday, in: tomorrow..., displayedComponents: .date)
                    Picker("Repeats", selection: $rhythm) {
                        ForEach(PayRhythm.allCases) { Text($0.title).tag($0) }
                    }
                } header: {
                    caption("Payday")
                }
                .modifier(SettingsRowStyle())
            }
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .tint(KoppiColor.accent)
            .navigationTitle("Set up your number")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // Someone moving to a new phone starts here, not from scratch.
                    NavigationLink("Restore") { BackupView() }
                        .tint(KoppiColor.accent)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: Space.xs) {
                    Button(action: start) {
                        Text(ready ? "Start" : "Add a card to start")
                            .font(.medeo(16, weight: .semibold))
                            .foregroundStyle(ready ? Color.white : KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(ready ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
                    }
                    // Its own style, so the system doesn't fade the words out.
                    .buttonStyle(Unfaded())
                    .disabled(!ready)
                    Button(action: done) {
                        Text("Set up later")
                            .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                            .foregroundStyle(KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Space.xxl)
                .padding(.bottom, Space.s)
                .background(KoppiColor.background)
            }
        }
        .sheet(item: $adding) { card in
            EditCardView(card: card, balance: nil, defaultCurrency: store.currencyCode, isNew: true)
        }
        .onAppear {
            guard !opened else { return }
            opened = true
            UserDefaults.standard.set(true, forKey: MoneyStore.paydayPendingKey)
            readPlan()
        }
        // Restoring a backup brings its own payday; show it, don't overwrite it.
        .onChange(of: store.plan.end) { readPlan() }
        .onChange(of: store.plan.rhythm) { readPlan() }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
    }

    private func readPlan() {
        payday = max(store.plan.end, tomorrow)
        rhythm = store.plan.rhythm ?? .monthly
    }

    private func start() {
        store.updatePlan(payday: payday, rhythm: rhythm)
        done()
    }
}

private struct Unfaded: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

#Preview {
    SetupView {}
        .environment(MoneyStore.designDemo())
}
