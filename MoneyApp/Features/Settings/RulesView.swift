import SwiftUI

/// Rules suggest a category when a new payment has the same note.
struct RulesView: View {
    @Environment(MoneyStore.self) private var store
    @State private var editor: RuleEditor?
    @State private var problem = false

    var body: some View {
        List {
            Section {
                if store.merchantRules.isEmpty {
                    Text("No rules yet. Tap + to add one.")
                        .foregroundStyle(KoppiColor.secondary)
                        .modifier(SettingsRowStyle())
                } else {
                    ForEach(store.merchantRules) { rule in
                        Button { editor = RuleEditor(rule: rule) } label: {
                            LabeledContent {
                                Text(verbatim: store.categoryName(rule.category))
                            } label: {
                                Text(verbatim: rule.merchant)
                                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                            }
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(KoppiColor.ink)
                        .modifier(SettingsRowStyle())
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                if !store.removeMerchantRule(rule.id) { problem = true }
                            }
                        }
                    }
                }
            } footer: {
                Text("Rules suggest a category when a new payment has the same note. Your choice always wins. Swipe a rule to delete it.")
            }
        }
        // Swiping away the last rule left the footer drawn over the empty row; rebuild the list instead.
        .id(store.merchantRules.isEmpty)
        .settingsPage("Transaction rules")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add rule", systemImage: "plus") { editor = RuleEditor(rule: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editor) { RuleEditorView(editing: $0.rule) }
        .alert("Couldn't delete the rule", isPresented: $problem) {
            Button("OK", role: .cancel) {}
        }
    }
}

private struct RuleEditor: Identifiable {
    let id = UUID()
    let rule: MerchantRule?
}

private struct RuleEditorView: View {
    let editing: MerchantRule?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var kind = Payment.Kind.moneyOut
    @State private var category = SpendCategory.eatingOut
    @State private var generation = UUID()
    @State private var opened = false
    @State private var problem = false
    @State private var saved = 0
    @FocusState private var typing: Bool

    private var merchant: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Note, e.g. Blue Bottle", text: $note)
                        .autocorrectionDisabled()
                        .focused($typing)
                    Picker("Direction", selection: $kind) {
                        Text("Money out").tag(Payment.Kind.moneyOut)
                        Text("Money in").tag(Payment.Kind.moneyIn)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Picker("Category", selection: $category) {
                        ForEach(store.categories(isIncome: kind == .moneyIn)) {
                            Text(verbatim: store.categoryName($0)).tag($0)
                        }
                    }
                } footer: {
                    Text("Only an exact note matches. Existing payments don't change.")
                }
                .modifier(SettingsRowStyle())
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "New rule" : "Edit rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(merchant.isEmpty)
                }
            }
            .onChange(of: kind) { _, new in
                let choices = store.categories(isIncome: new == .moneyIn)
                if !choices.contains(category) { category = choices.first ?? .other }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                generation = store.ledgerGeneration
                if let editing {
                    note = editing.merchant
                    kind = editing.kind
                    category = editing.category
                } else {
                    typing = true
                }
            }
            .alert("Couldn't save the rule", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("A rule for this note may already exist.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        var rule = editing ?? MerchantRule(merchant: merchant, kind: kind, category: category)
        rule.merchant = String(merchant.prefix(TextLimit.name))
        rule.kind = kind
        rule.category = category
        guard store.saveReviewedMerchantRule(rule, original: editing, generation: generation) else {
            problem = true
            return
        }
        saved += 1
        dismiss()
    }
}
