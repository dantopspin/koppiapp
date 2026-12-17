import SwiftUI

struct HistoryFilterSheet: View {
    @Binding var choices: HistoryChoices
    /// How many payments a set of choices would show.
    let count: (HistoryChoices) -> Int

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft = HistoryChoices()

    var body: some View {
        let shown = count(draft)
        NavigationStack {
            Form {
                Picker("Period", selection: $draft.period) {
                    ForEach(HistoryDateRange.Preset.allCases) { Text($0.title).tag($0) }
                }
                Picker("Account", selection: $draft.cardID) {
                    Text("All accounts").tag(Card.ID?.none)
                    ForEach(store.activeCards) { Text(verbatim: $0.name).tag(Card.ID?.some($0.id)) }
                }
                Picker("Category", selection: $draft.category) {
                    Text("All").tag(SpendCategory?.none)
                    ForEach(store.categories(isIncome: false), id: \.self) {
                        Text(verbatim: store.categoryName($0)).tag(SpendCategory?.some($0))
                    }
                }
            }
            .contentMargins(.top, Space.s, for: .scrollContent)
            .pickerStyle(.menu)
            .tint(KoppiColor.accent)
            .safeAreaInset(edge: .bottom) {
                Button {
                    choices = draft
                    dismiss()
                } label: {
                    Text(verbatim: shown == 1 ? "Show 1 payment" : "Show \(shown) payments")
                        .font(.medeo(16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.violet, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Space.xl)
                .padding(.bottom, Space.s)
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Reset") { draft = HistoryChoices() }
                }
            }
        }
        // Only as tall as its three rows and button, as on the mockup.
        .presentationDetents([.height(330), .large])
        .presentationDragIndicator(.visible)
        .onAppear { draft = choices }
    }
}
