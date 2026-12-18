import SwiftUI

/// Targets on accounts kept out of the daily number. A goal holds no money of
/// its own: adding and withdrawing are ordinary transfers.
struct SavingsGoalsView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var editor: GoalEditor?
    @State private var move: GoalMove?

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
    private static let line = Color(light: 0xE5E5EA, dark: 0x2C2C2E)

    var body: some View {
        let rows = store.savingsGoalsModel.rows
        ScrollView {
            VStack(spacing: Space.m) {
                if rows.isEmpty {
                    EmptyLine("No savings goals yet.")
                } else {
                    total(rows)
                    ForEach(rows) { card($0) }
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
        }
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Savings goals")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add savings goal", systemImage: "plus") { editor = GoalEditor(goal: nil) }
                    .tint(KoppiColor.accent)
            }
        }
        .safeAreaInset(edge: .bottom) { UndoBanner() }
        .sheet(item: $editor) { GoalEditorView(goal: $0.goal) }
        .sheet(item: $move) { GoalMoveView(move: $0) }
    }

    private func total(_ rows: [SavingsGoalRowReadModel]) -> some View {
        let values = rows.compactMap(\.balance)
        let converted = values.compactMap { store.toPlanCurrency($0)?.minorUnits }
        let count = rows.count == 1 ? AppLanguage.localized("1 goal") : AppLanguage.localized("\(rows.count) goals")
        return VStack(alignment: .leading, spacing: Space.s) {
            Text("Total saved")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Amount(Money(minorUnits: converted.clampedSum, currencyCode: store.currencyCode))
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(verbatim: converted.count < values.count ? AppLanguage.localized("Some goals need an exchange rate.") : AppLanguage.localized("Across \(count)"))
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func card(_ row: SavingsGoalRowReadModel) -> some View {
        let currency = row.goal.target.currencyCode
        return VStack(alignment: .leading, spacing: Space.m) {
            Button {
                editor = GoalEditor(goal: row.goal)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(verbatim: row.goal.name)
                        .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                    Spacer(minLength: Space.s)
                    Text(verbatim: row.account?.name ?? AppLanguage.localized("No account"))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                }
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Edit goal"))

            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Amount(row.balance ?? Money(minorUnits: 0, currencyCode: currency))
                    .font(.medeo(34, weight: .semibold, relativeTo: .title))
                    .contentTransition(.numericText())
                Amount(row.goal.target, prefix: AppLanguage.localized("of") + " ")
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.4)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Self.line)
                    Capsule().fill(KoppiColor.violet)
                        .frame(width: proxy.size.width * (row.progress ?? 0))
                }
            }
            .frame(height: 8)
            .accessibilityElement()
            .accessibilityLabel(Text("Progress"))
            .accessibilityValue(Text(verbatim: "\(Int((row.progress ?? 0) * 100))%"))

            let pace = status(row)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: pace.headline).fontWeight(.semibold)
                if let note = pace.note {
                    Text(verbatim: note).foregroundStyle(KoppiColor.secondary)
                }
            }
            .font(.medeo(13, relativeTo: .footnote))

            HStack(spacing: Space.s) {
                action("Add", filled: true) { move = GoalMove(goal: row.goal, withdrawing: false) }
                action("Withdraw", filled: false) { move = GoalMove(goal: row.goal, withdrawing: true) }
            }
            .disabled(!row.canMove)
            .opacity(row.canMove ? 1 : 0.4)
        }
        .padding(Space.l)
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Self.line, lineWidth: 1)
        }
        .animation(.smooth(duration: 0.25), value: row.balance?.minorUnits)
    }

    private func action(_ title: LocalizedStringKey, filled: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title)
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(filled ? Color.white : KoppiColor.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(filled ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// What to do next: the deadline's pace first, then the pace seen so far.
    private func status(_ row: SavingsGoalRowReadModel) -> (headline: String, note: String?) {
        guard row.account != nil, let balance = row.balance else {
            return (AppLanguage.localized("This goal needs an account."), AppLanguage.localized("Tap its name to choose one."))
        }
        if row.isComplete { return (AppLanguage.localized("Goal reached"), nil) }
        func day(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).year()) }
        func shown(_ money: Money) -> String { hidden ? "••••" : money.shown(main: store.currencyCode) }
        if let monthly = row.requiredMonthly, let deadline = row.goal.deadline {
            return (AppLanguage.localized("Save about \(shown(monthly)) a month"), AppLanguage.localized("To reach it by \(day(deadline))"))
        }
        let remaining = Money(minorUnits: max(0, row.goal.target.minorUnits - balance.minorUnits),
                              currencyCode: balance.currencyCode)
        if let deadline = row.goal.deadline, deadline <= store.now {
            return (AppLanguage.localized("\(shown(remaining)) to go"), AppLanguage.localized("The deadline, \(day(deadline)), has passed."))
        }
        if let date = row.estimatedCompletion {
            // A guess from a few transfers: the month is as exact as it can honestly be.
            let month = date.formatted(.dateTime.month(.abbreviated).year())
            return (AppLanguage.localized("On track for \(month)"), AppLanguage.localized("Based on your transfers over the last 90 days"))
        }
        return (AppLanguage.localized("\(shown(remaining)) to go"), nil)
    }
}

private struct GoalEditor: Identifiable {
    let id = UUID()
    let goal: SavingsGoal?
}

private struct GoalMove: Identifiable {
    let id = UUID()
    let goal: SavingsGoal
    let withdrawing: Bool
}

private func typedMoney(_ text: String, _ currency: String) -> Money? {
    LiveAmountFormat.canonical(text, locale: .current, fractionDigits: CurrencyInfo.fractionDigits(for: currency))
        .flatMap(LiveAmountFormat.decimal)
        .flatMap { Money.checked(major: $0, currencyCode: currency) }
        .flatMap { $0.minorUnits > 0 ? $0 : nil }
}

private let formRow = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

/// A new goal, or a change to one.
private struct GoalEditorView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    private let editing: SavingsGoal?
    @State private var name: String
    @State private var accountID: Card.ID?
    @State private var target: String
    @State private var dated: Bool
    @State private var deadline: Date
    @State private var deleting = false
    @State private var problem = false
    @State private var saved = 0

    init(goal: SavingsGoal?) {
        editing = goal
        _name = State(initialValue: goal?.name ?? "")
        _accountID = State(initialValue: goal?.cardID)
        _target = State(initialValue: goal.map {
            LiveAmountFormat.display(NSDecimalNumber(decimal: $0.target.decimalValue).stringValue, locale: .current)
        } ?? "")
        _dated = State(initialValue: goal?.deadline != nil)
        _deadline = State(initialValue: goal?.deadline ?? Calendar.current.date(byAdding: .month, value: 6, to: .now) ?? .now)
    }

    private var accounts: [Card] {
        var list = store.availableGoalAccounts(excluding: editing?.id)
        // The goal keeps its own account even when that one has since gone below zero.
        if let editing, let own = store.goalAccount(editing), !list.contains(where: { $0.id == own.id }) {
            list.append(own)
        }
        return list
    }

    private var account: Card? { accounts.first { $0.id == accountID } }
    private var currency: String { account?.currencyCode ?? editing?.target.currencyCode ?? store.currencyCode }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { !title.isEmpty && account != nil && typedMoney(target, currency) != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("Holiday", text: $name).multilineTextAlignment(.trailing)
                    }
                    Picker("Savings account", selection: $accountID) {
                        Text("Choose").tag(Card.ID?.none)
                        ForEach(accounts) { Text(verbatim: $0.name).tag(Card.ID?.some($0.id)) }
                    }
                    LabeledContent("Target") {
                        TextField(Money(minorUnits: 0, currencyCode: currency).shown(main: store.currencyCode, tidy: true),
                                  text: $target)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .groupedAmount($target, currencyCode: currency)
                    }
                    Toggle("Set a deadline", isOn: $dated)
                    if dated {
                        DatePicker("Reach it by", selection: $deadline,
                                   in: min(deadline, store.now)..., displayedComponents: .date)
                    }
                } footer: {
                    if accounts.isEmpty {
                        Text("No free account. A goal needs a card that is left out of your daily number and has no goal yet.")
                            .formNote()
                    }
                }
                .listRowBackground(formRow)

                if editing != nil {
                    Section {
                        Button("Delete goal", role: .destructive) { deleting = true }
                            .confirmationDialog("Delete this goal?", isPresented: $deleting, titleVisibility: .visible) {
                                Button("Delete goal", role: .destructive) { delete() }
                            } message: {
                                Text("The money stays in the account.")
                            }
                    }
                    .listRowBackground(formRow)
                }
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle(editing == nil ? "New goal" : "Edit goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }.disabled(!valid)
                }
            }
            .alert("Couldn't save the goal", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the account and target, then try again.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard valid, let account, let money = typedMoney(target, currency) else { return }
        let goal = SavingsGoal(id: editing?.id ?? UUID(), cardID: account.id, name: title,
                               target: money, deadline: dated ? deadline : nil)
        guard store.saveGoal(goal) else { problem = true; return }
        saved += 1
        dismiss()
    }

    private func delete() {
        guard let editing, store.deleteGoal(id: editing.id) else { problem = true; return }
        dismiss()
    }
}

/// Money into a goal from a spending card, or back out.
private struct GoalMoveView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("today.maskBalances") private var hidden = false

    let move: GoalMove
    @State private var otherID: Card.ID?
    @State private var amount = ""
    @State private var problem = false
    @State private var saved = 0
    @FocusState private var typing: Bool

    private var currency: String { move.goal.target.currencyCode }

    private var others: [Card] {
        store.cards.filter {
            $0.isActive && $0.isSpendable && $0.currencyCode == currency && store.availableBalance(of: $0) != nil
        }
    }

    private var other: Card? { others.first { $0.id == otherID } }

    /// The card the money leaves.
    private var source: Card? { move.withdrawing ? store.goalAccount(move.goal) : other }

    private var short: Bool {
        guard let money = typedMoney(amount, currency), let source,
              let balance = store.availableBalance(of: source) else { return false }
        return money.minorUnits > balance.minorUnits
    }

    private var valid: Bool { other != nil && typedMoney(amount, currency) != nil && !short }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(move.withdrawing ? "To" : "From", selection: $otherID) {
                        ForEach(others) { Text(verbatim: $0.name).tag(Card.ID?.some($0.id)) }
                    }
                    LabeledContent("Amount") {
                        TextField(Money(minorUnits: 0, currencyCode: currency).shown(main: store.currencyCode, tidy: true),
                                  text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($typing)
                            .groupedAmount($amount, currencyCode: currency)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: Space.s) {
                        if short, let source, let balance = store.availableBalance(of: source) {
                            let shown = hidden ? "••••" : balance.shown(main: store.currencyCode)
                            Text("Only \(shown) in \(source.name).")
                        }
                        Text("This records a transfer in Koppi. It does not move money at your bank.")
                    }
                    .formNote()
                }
                .listRowBackground(formRow)
            }
            .keyboardDone()
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle("Move money")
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
                if otherID == nil {
                    otherID = (others.first { $0.id == store.defaultCardID } ?? others.first)?.id
                    typing = true
                }
            }
            .alert("Couldn't move the money", isPresented: $problem) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the amount and the card, then try again.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: saved)
    }

    private func save() {
        guard valid, let other, let money = typedMoney(amount, currency) else { return }
        guard store.moveGoalMoney(goalID: move.goal.id, otherCardID: other.id, amount: money,
                                  withdrawing: move.withdrawing) else { problem = true; return }
        saved += 1
        dismiss()
    }
}
