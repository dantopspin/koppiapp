import SwiftUI

/// Cards and payday: the two things the daily number needs.
struct SetupView: View {
    let done: () -> Void

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var adding: Card?
    /// Empty until picked: a guessed payday gives a confident, wrong number.
    @State private var payday: Date?
    @State private var draft = Date.now
    @State private var choosing = false
    @State private var rhythm = PayRhythm.monthly
    @State private var opened = false

    private var tomorrow: Date {
        store.calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
    }

    private var ready: Bool { !store.activeCards.isEmpty && payday != nil }

    private var action: LocalizedStringKey {
        if store.activeCards.isEmpty { return "Add a card to start" }
        return payday == nil ? "Choose your payday" : "Start"
    }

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
                    Button {
                        draft = payday ?? tomorrow
                        choosing = true
                    } label: {
                        LabeledContent("Next payday") {
                            Group {
                                if let payday {
                                    Text(payday, format: .dateTime.day().month(.abbreviated).year())
                                } else {
                                    Text("Choose")
                                }
                            }
                            .foregroundStyle(KoppiColor.accent)
                        }
                        .foregroundStyle(KoppiColor.ink)
                    }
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
                        Text(action)
                            .font(.medeo(16, weight: .semibold))
                            .foregroundStyle(ready ? Color.white : KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(ready ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
                    }
                    // Its own style, so the system doesn't fade the words out.
                    .buttonStyle(Unfaded())
                    .disabled(!ready)
                    Button {
                        store.adoptCardCurrency()
                        done()
                    } label: {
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
        .sheet(isPresented: $choosing) { calendarSheet }
        .onAppear {
            guard !opened else { return }
            opened = true
            UserDefaults.standard.set(true, forKey: MoneyStore.paydayPendingKey)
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

    private var calendarSheet: some View {
        NavigationStack {
            DatePicker("Next payday", selection: $draft, in: tomorrow..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .tint(KoppiColor.violet)
                .padding(.horizontal, Space.l)
                .frame(maxHeight: .infinity, alignment: .top)
                .navigationTitle("Next payday")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { choosing = false }
                            .tint(KoppiColor.accent)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") {
                            payday = draft
                            choosing = false
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(KoppiColor.violet)
                    }
                }
        }
        .presentationDetents([.height(480)])
        .presentationDragIndicator(.visible)
    }

    private func readPlan() {
        payday = max(store.plan.end, tomorrow)
        rhythm = store.plan.rhythm ?? .monthly
    }

    private func start() {
        guard let payday else { return }
        store.adoptCardCurrency()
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
