import SwiftUI

/// What each category may take out of this pay period, and how much it has.
struct CategoryLimitsView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var editor: LimitEditor?

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
    private static let line = Color(light: 0xE5E5EA, dark: 0x2C2C2E)
    private static let over = Color(light: 0xC8102E, dark: 0xFF6961)

    private var currency: String { store.plan.currencyCode }

    var body: some View {
        let limits = store.categories(isIncome: false).compactMap { category -> CategoryLimit? in
            guard let limit = store.plan.categoryLimits[category], limit > 0 else { return nil }
            return CategoryLimit(category: category, limit: limit, spent: store.spent(on: category),
                                 currencyCode: currency)
        }
        ScrollView {
            VStack(spacing: 0) {
                if limits.isEmpty {
                    EmptyLine("No limits yet.")
                } else {
                    total(spent: limits.map(\.spent).clampedSum, limit: limits.map(\.limit).clampedSum)
                    HStack {
                        SectionTitle("Categories")
                        Text("\(limits.count) set")
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                    .frame(height: 32)
                    .padding(.top, Space.xxl)
                    ForEach(limits) { row($0) }
                    Text("Tap a category to change its limit. Set zero to remove it.")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Space.l)
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
        }
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Category limits")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add category limit", systemImage: "plus") { editor = LimitEditor(category: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(item: $editor) { LimitEditorView(category: $0.category) }
    }

    private func total(spent: Int, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Spent of your limits")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(Money(minorUnits: spent, currencyCode: currency))
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            HStack(spacing: Space.xs) {
                Amount(Money(minorUnits: limit, currencyCode: currency), prefix: AppLanguage.localized("of") + " ")
                Text("this period")
            }
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
            bar(spent: spent, limit: limit).padding(.top, Space.s)
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ item: CategoryLimit) -> some View {
        let beyond = item.spent - item.limit
        let shown = hidden ? "••••" : Money(minorUnits: max(0, beyond), currencyCode: currency).shown(main: store.currencyCode)
        return Button {
            editor = LimitEditor(category: item.category)
        } label: {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: store.categorySymbol(item.category))
                    .font(.system(size: 18))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack(spacing: Space.xs) {
                        Text(verbatim: store.categoryName(item.category))
                        Spacer(minLength: Space.s)
                        Amount(Money(minorUnits: item.spent, currencyCode: currency), tidy: true)
                        Amount(Money(minorUnits: item.limit, currencyCode: currency), tidy: true, prefix: AppLanguage.localized("of") + " ")
                    }
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    bar(spent: item.spent, limit: item.limit)
                    Text(verbatim: beyond > 0 ? AppLanguage.localized("\(shown) over") : AppLanguage.localized("\(Int(item.fraction * 100))% used"))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(beyond > 0 ? Self.over : KoppiColor.secondary)
                }
            }
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) { Hairline(color: KoppiColor.rowLine) }
        }
        .buttonStyle(.plain)
    }

    private func bar(spent: Int, limit: Int) -> some View {
        let fraction = limit > 0 ? min(1, max(0, Double(spent) / Double(limit))) : 0
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Self.line)
                Capsule().fill(spent > limit ? Self.over : KoppiColor.violet)
                    .frame(width: proxy.size.width * fraction)
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

private struct LimitEditor: Identifiable {
    let id = UUID()
    let category: SpendCategory?
}

/// A new limit, or a change to one. Zero removes it.
private struct LimitEditorView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    private let editing: SpendCategory?
    @State private var category: SpendCategory?
    @State private var amount = ""
    @State private var opened = false
    @State private var problem = false
    @State private var saved = 0
    @FocusState private var typing: Bool

    private static let row = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    init(category: SpendCategory?) {
        editing = category
        _category = State(initialValue: category)
    }

    private var currency: String { store.plan.currencyCode }

    private var units: Int? {
        LiveAmountFormat.canonical(amount, locale: .current, fractionDigits: CurrencyInfo.fractionDigits(for: currency))
            .flatMap(LiveAmountFormat.decimal)
            .flatMap { Money.checked(major: $0, currencyCode: currency) }?.minorUnits
    }

    private var valid: Bool {
        guard category != nil, let units else { return false }
        return editing == nil ? units > 0 : units >= 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let editing {
                        LabeledContent("Category") { Text(verbatim: store.categoryName(editing)) }
                    } else {
                        Picker("Category", selection: $category) {
                            ForEach(store.categories(isIncome: false).filter { $0 == category || store.plan.categoryLimits[$0] == nil },
                                    id: \.self) {
                                Text(verbatim: store.categoryName($0)).tag(SpendCategory?.some($0))
                            }
                        }
                    }
                    LabeledContent("Limit each period") {
                        TextField(Money(minorUnits: 0, currencyCode: currency).shown(main: store.currencyCode, tidy: true),
                                  text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($typing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                } footer: {
                    if editing != nil { Text("Set zero to remove the limit.").formNote() }
                }
                .listRowBackground(Self.row)
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "New limit" : "Edit limit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }.disabled(!valid)
                }
            }
            .onAppear {
                guard !opened else { return }
                opened = true
                if let editing, let limit = store.plan.categoryLimits[editing] {
                    amount = LiveAmountFormat.display(
                        NSDecimalNumber(decimal: Money(minorUnits: limit, currencyCode: currency).decimalValue).stringValue,
                        locale: .current)
                } else {
                    category = store.categories(isIncome: false).first { store.plan.categoryLimits[$0] == nil }
                }
                typing = true
            }
            .alert("Couldn't save the limit", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the amount, then try again.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard valid, let category, let units else { return }
        guard store.saveHubCategoryLimit(category, amount: units) else { problem = true; return }
        saved += 1
        dismiss()
    }
}
