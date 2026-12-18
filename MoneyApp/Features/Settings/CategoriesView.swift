import SwiftUI

/// Your own categories, then the built-in ones. Only your own can be edited.
struct CategoriesView: View {
    @Environment(MoneyStore.self) private var store
    @State private var editor: CategoryEditor?

    var body: some View {
        let counts = Dictionary(store.payments.map { ($0.category, 1) }, uniquingKeysWith: +)
        List {
            Section("Your own") {
                if store.customCategories.isEmpty {
                    Text("None yet. Tap + to add one.")
                        .foregroundStyle(KoppiColor.secondary)
                        .modifier(SettingsRowStyle())
                } else {
                    ForEach(store.customCategories) { custom in
                        Button { editor = CategoryEditor(custom: custom) } label: {
                            row(custom.category, counts)
                        }
                        .foregroundStyle(KoppiColor.ink)
                        .modifier(SettingsRowStyle())
                    }
                }
            }
            Section("Spending") {
                ForEach(SpendCategory.spending) { row($0, counts).modifier(SettingsRowStyle()) }
            }
            Section("Income") {
                ForEach(SpendCategory.incoming) { row($0, counts).modifier(SettingsRowStyle()) }
            }
        }
        .settingsPage("Categories")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New category", systemImage: "plus") { editor = CategoryEditor(custom: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editor) { CategoryEditorView(editing: $0.custom) }
    }

    private func row(_ category: SpendCategory, _ counts: [SpendCategory: Int]) -> some View {
        let count = counts[category] ?? 0
        return LabeledContent {
            Text(verbatim: count == 1 ? "1 payment" : "\(count) payments")
        } label: {
            Label {
                Text(verbatim: store.categoryName(category))
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            } icon: {
                Image(systemName: store.categorySymbol(category))
                    .foregroundStyle(store.categoryDetails(category)?.tint.color ?? KoppiColor.accent)
            }
        }
        .contentShape(Rectangle())
    }
}

private extension CustomCategory.Tint {
    var color: Color {
        switch self {
        case .violetText: KoppiColor.accent
        case .ink: KoppiColor.ink
        case .iron: KoppiColor.secondary
        case .careText: Color(light: 0xA45A00, dark: 0xF5B352)
        }
    }

    var label: String {
        switch self {
        case .violetText: "Violet"
        case .ink: "Ink"
        case .iron: "Grey"
        case .careText: "Amber"
        }
    }
}

private struct CategoryEditor: Identifiable {
    let id = UUID()
    let custom: CustomCategory?
}

private struct CategoryEditorView: View {
    let editing: CustomCategory?

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var income = false
    @State private var symbol = "tag"
    @State private var tint = CustomCategory.Tint.violetText
    @State private var replacement = SpendCategory.other
    @State private var opened = false
    @State private var confirmDelete = false
    @State private var problem: String?
    @State private var saved = 0
    @FocusState private var naming: Bool

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var targets: [SpendCategory] {
        store.categories(isIncome: income).filter { $0 != editing?.category }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Category name", text: $name)
                        .focused($naming)
                    if editing == nil {
                        Picker("Type", selection: $income) {
                            Text("Spending").tag(false)
                            Text("Income").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
                .modifier(SettingsRowStyle())

                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: Space.s) {
                        ForEach(CustomCategory.symbols, id: \.self) { option in
                            Button { symbol = option } label: {
                                Image(systemName: option)
                                    .font(.system(size: 18))
                                    .frame(width: 44, height: 44)
                                    .foregroundStyle(symbol == option ? Color.white : KoppiColor.ink)
                                    .background(symbol == option ? KoppiColor.violet : KoppiColor.tappable, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(symbol == option ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, Space.xs)
                }
                .modifier(SettingsRowStyle())

                Section("Colour") {
                    HStack(spacing: Space.l) {
                        ForEach(CustomCategory.Tint.allCases, id: \.self) { option in
                            Button { tint = option } label: {
                                Circle()
                                    .fill(option.color)
                                    .frame(width: 28, height: 28)
                                    .padding(Space.xs)
                                    .overlay(Circle().stroke(option.color, lineWidth: tint == option ? 2 : 0))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.label)
                            .accessibilityAddTraits(tint == option ? .isSelected : [])
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .modifier(SettingsRowStyle())

                if let editing {
                    Section {
                        Picker("Move payments to", selection: $replacement) {
                            ForEach(targets) { Text(verbatim: store.categoryName($0)).tag($0) }
                        }
                        Button("Delete category", role: .destructive) { confirmDelete = true }
                            .frame(maxWidth: .infinity)
                            .confirmationDialog("Delete category?", isPresented: $confirmDelete,
                                                titleVisibility: .visible) {
                                Button("Move and delete", role: .destructive) { delete(editing) }
                            } message: {
                                Text("Delete “\(editing.name)”? Its payments move to \(store.categoryName(replacement)).")
                            }
                    } footer: {
                        Text("Payments, bills, limits and pending items are moved, not deleted.")
                    }
                    .modifier(SettingsRowStyle())
                }
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "Category" : "Edit category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(title.isEmpty)
                }
            }
            .onChange(of: income) { _, _ in
                if !targets.contains(replacement) { replacement = .other }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                if let editing {
                    name = editing.name
                    income = editing.isIncome
                    symbol = editing.systemImage
                    tint = editing.tint
                } else {
                    naming = true
                }
            }
            .alert("Couldn't save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: problem ?? "")
            }
        }
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        do {
            let value = String(title.prefix(TextLimit.name))
            if let editing {
                try store.updateCategory(id: editing.id, name: value, symbol: symbol, tint: tint)
            } else {
                try store.addCategory(name: value, symbol: symbol, tint: tint, isIncome: income)
            }
            saved += 1
            dismiss()
        } catch MoneyStore.CategoryProblem.duplicateName {
            problem = "You already have a category with that name."
        } catch {
            problem = "Nothing was changed. Try again."
        }
    }

    private func delete(_ category: CustomCategory) {
        do {
            try store.deleteCategory(id: category.id, replacement: replacement)
            dismiss()
        } catch {
            problem = "Nothing was changed. Try again."
        }
    }
}
