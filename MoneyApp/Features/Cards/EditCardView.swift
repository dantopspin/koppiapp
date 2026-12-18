import SwiftUI

/// The Edit card sheet, opened from the front card on Today.
struct EditCardView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var model: CardEditorModel
    @State private var tab = 0
    @State private var balanceText: String
    private let startingBalanceText: String
    /// The balance when the sheet opened; `nil` when it was never set.
    private let recorded: Money?
    @State private var confirmArchive = false
    @State private var confirmDelete = false
    @State private var problem: String?
    @State private var saved = 0
    private let card: Card
    private let isNew: Bool

    init(card: Card, balance: Money?, defaultCurrency: String, isNew: Bool = false) {
        self.card = card
        self.isNew = isNew
        self.recorded = balance
        _model = State(initialValue: CardEditorModel(card: card, defaultCurrency: defaultCurrency))
        let text = balance.map { Self.plain($0.decimalValue, digits: $0.fractionDigits) } ?? ""
        _balanceText = State(initialValue: text)
        startingBalanceText = text
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    preview
                    Picker("Look", selection: $tab) {
                        Text("Colour").tag(0)
                        Text("Symbol").tag(1)
                        Text("Pattern").tag(2)
                    }
                    .pickerStyle(.segmented)
                    choices.frame(height: 104, alignment: .top)
                    fields
                    if !isNew { actions }
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.s)
            }
            .keyboardDone()
            .scrollDismissesKeyboard(.interactively)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle(isNew ? "New card" : "Edit card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", action: save)
                        .buttonStyle(.borderedProminent)
                        .tint(KoppiColor.violet)
                        .disabled(!canSave)
                }
            }
        }
        .presentationDragIndicator(.visible)
        // Nothing is converted, so a new currency needs its balance typed again.
        .onChange(of: model.currencyCode) {
            if !isNew { balanceText = model.changingCurrency ? "" : startingBalanceText }
        }
        .alert("Couldn't save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
        .haptic(.success, trigger: saved)
    }

    // MARK: The card as it will look

    private var preview: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s) {
                CardSymbol(symbol: model.symbol, size: 17)
                (model.trimmedName.isEmpty ? (isNew ? Text("Card name") : Text(verbatim: card.name)) : Text(verbatim: model.trimmedName))
                    .font(.medeo(17, weight: .semibold))
                if model.lastFour.count == 4 {
                    Text(verbatim: "•• \(model.lastFour)").font(.medeo(13, relativeTo: .footnote))
                }
                Spacer()
            }
            .lineLimit(1)
            .frame(height: 20)
            Group {
                if let shown = typedBalance ?? (model.changingCurrency || isNew ? nil : recorded) {
                    Amount(shown)
                } else {
                    Text("Set balance")
                }
            }
            .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
            .tracking(-1.5)
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .frame(height: 56)
            .padding(.top, Space.m)
            Spacer(minLength: 0)
            // Long languages (Russian) can't fit "spent today": drop that word, never cut the amount.
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label(model.isSpendable ? "In your daily number" : "Not counted",
                          systemImage: model.isSpendable ? "checkmark.circle" : "minus.circle")
                    Spacer()
                    HStack(spacing: Space.xs) {
                        Amount(spentToday, tidy: true)
                        Text("spent today")
                    }
                }
                HStack {
                    Label(model.isSpendable ? "In your daily number" : "Not counted",
                          systemImage: model.isSpendable ? "checkmark.circle" : "minus.circle")
                    Spacer()
                    HStack(spacing: Space.xs) {
                        Amount(spentToday, tidy: true)
                    }
                }
            }
            .font(.medeo(13, relativeTo: .footnote))
            .lineLimit(1)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.l)
        .frame(height: 144)
        .foregroundStyle(model.tint.foreground)
        .background {
            shape.fill(model.tint.fill)
                .overlay(CardPattern(pattern: model.pattern, color: model.tint.foreground).clipShape(shape))
                .shadow(color: .black.opacity(0.14), radius: 7, y: 4)
        }
        .animation(.easeInOut(duration: 0.25), value: model.tint)
    }

    private var spentToday: Money {
        let total = store.todaysPayments(for: .card(card.id))
            .filter { $0.kind == .moneyOut && $0.cardID == card.id && $0.amount.currencyCode == card.currencyCode }
            .reduce(0) { $0 + $1.amount.minorUnits }
        return Money(minorUnits: total, currencyCode: card.currencyCode)
    }

    // MARK: Look

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 5)

    @ViewBuilder
    private var choices: some View {
        switch tab {
        case 0:
            LazyVGrid(columns: columns, spacing: Space.s) {
                ForEach(CardStyle.tints, id: \.tint) { item in
                    // Older cards saved as ink look the same as Slate.
                    let on = model.tint == item.tint || (model.tint == .ink && item.tint == .lavender)
                    choice(item.name, on: on) { model.tint = item.tint } label: {
                        Circle().fill(item.tint.fill)
                            .frame(width: 40, height: 40)
                            .overlay(ring(on, Circle()))
                            .frame(height: 48)
                    }
                }
            }
        case 1:
            LazyVGrid(columns: columns, spacing: Space.s) {
                ForEach(CardStyle.symbols, id: \.name) { item in
                    let on = model.symbol == item.symbol
                    choice(item.name, on: on) { model.symbol = item.symbol } label: {
                        Image(systemName: item.symbol ?? "circle.slash")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(KoppiColor.accent)
                            .frame(width: 44, height: 44)
                            .background(KoppiColor.tappable, in: Circle())
                            .overlay(ring(on, Circle()))
                            .frame(height: 48)
                    }
                }
            }
        default:
            LazyVGrid(columns: columns, spacing: Space.s) {
                ForEach(CardStyle.patterns, id: \.name) { item in
                    let on = model.pattern == item.pattern
                    let swatch = RoundedRectangle(cornerRadius: 12, style: .continuous)
                    choice(item.name, on: on) { model.pattern = item.pattern } label: {
                        VStack(spacing: Space.s) {
                            swatch.fill(model.tint.fill)
                                .overlay(CardPattern(pattern: item.pattern, color: model.tint.foreground).clipShape(swatch))
                                .frame(width: 56, height: 72)
                                .overlay(ring(on, swatch))
                            Text(verbatim: item.name).font(.medeo(13, relativeTo: .footnote))
                        }
                    }
                }
            }
            .padding(.top, Space.xs)
        }
    }

    private func choice(_ name: String, on: Bool, action: @escaping () -> Void,
                        @ViewBuilder label: () -> some View) -> some View {
        Button(action: action, label: label)
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func ring(_ on: Bool, _ shape: some InsettableShape) -> some View {
        shape.inset(by: -3).stroke(on ? KoppiColor.ink : .clear, lineWidth: 2)
    }

    // MARK: Details

    private var fields: some View {
        VStack(spacing: 0) {
            balanceRow
            line
            row("Name") {
                TextField("Card name", text: $model.name)
                    // Bank names are not words to correct.
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(KoppiColor.secondary)
            }
            if isNew { bankShortcuts }
            line
            row("Last 4") {
                TextField("Optional", text: $model.lastFour)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(KoppiColor.secondary)
            }
            line
            currencyRow
            line
            Toggle("Money in To spend", isOn: $model.isSpendable)
                .disabled(heldByGoal)
                .frame(minHeight: 48)
            if heldByGoal {
                note("A savings goal uses this card, so it stays out.")
                    .padding(.bottom, Space.m)
            }
            if !model.isSpendable {
                line
                Toggle("Spending counts against today", isOn: $model.countsSpending)
                    .frame(minHeight: 48)
            }
        }
        .font(.medeo(15, relativeTo: .subheadline))
        .padding(.horizontal, Space.l)
        .background(Color(light: 0xF8F8F9, dark: 0x1C1C1E),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Optional name shortcuts for a new card. The region only picks which names are offered;
    /// nothing is chosen for the person, and typing a name works as before.
    private var bankShortcuts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.s) {
                ForEach(BankSuggestion.suggestions(for: Locale.current.region)) { bank in
                    Button {
                        model.name = bank.name
                    } label: {
                        Text(verbatim: bank.name)
                            .font(.medeo(15, relativeTo: .subheadline))
                            .foregroundStyle(KoppiColor.ink)
                            .padding(.horizontal, Space.l)
                            .frame(minHeight: 36)
                            .background(KoppiColor.tappable, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, Space.m)
        }
        .scrollClipDisabled()
    }

    /// A card a savings goal sits on can't join the daily number.
    private var heldByGoal: Bool { store.hasLinkedSavingsGoal(cardID: card.id) && !card.isSpendable }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var line: some View {
        Color(light: 0xDCDCE0, dark: 0x38383A).frame(height: 0.5)
    }

    private func row(_ title: LocalizedStringKey, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: Space.l) {
            Text(title).fixedSize()
            Spacer(minLength: 0)
            value()
        }
        .frame(minHeight: 48)
    }

    private var balanceRow: some View {
        VStack(spacing: 0) {
            row("Balance") {
                if hidden {
                    Text(verbatim: "••••").foregroundStyle(KoppiColor.secondary)
                } else {
                    HStack(spacing: Space.xs) {
                        Text(verbatim: symbol).foregroundStyle(KoppiColor.secondary)
                        TextField(model.changingCurrency && !isNew ? "New balance" : "0", text: $balanceText)
                            // The decimal pad has no minus, which an overdrawn card needs.
                            .keyboardType((recorded?.minorUnits ?? 0) < 0 ? .numbersAndPunctuation : .decimalPad)
                            .multilineTextAlignment(.trailing)
                            .fixedSize()
                            .disabled(recorded == nil && !isNew)
                            .groupedAmount($balanceText, currencyCode: currencyCode, allowsNegative: true)
                    }
                }
            }
            if model.changingCurrency && !isNew {
                note("Not converted. Enter the balance in \(currencyCode).")
                    .padding(.bottom, Space.m)
            }
            if let difference, !hidden {
                HStack {
                    Text("\(difference.minorUnits > 0 ? "+" : "−")\(difference.magnitude.shown(main: store.currencyCode)) correction")
                    Spacer()
                    if let change = todayChange {
                        Text(verbatim: change)
                    }
                }
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
                .padding(.bottom, Space.m)
            }
        }
    }

    @ViewBuilder
    private var currencyRow: some View {
        if store.canChangeCurrency(of: card) {
            NavigationLink {
                CurrencyList(selection: $model.currencyCode)
            } label: {
                row("Currency") {
                    Text(verbatim: model.currencyCode).foregroundStyle(KoppiColor.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(KoppiColor.secondary)
                }
            }
            .buttonStyle(.plain)
        } else {
            VStack(alignment: .leading, spacing: Space.xs) {
                row("Currency") {
                    Text(verbatim: model.currencyCode).foregroundStyle(KoppiColor.secondary)
                }
                Text("A card keeps its currency once it has payments, so past amounts never change meaning. To switch, add a new card in the new currency and move the money across.")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .padding(.horizontal, Space.l)
            }
        }
    }

    // MARK: Archive and delete

    private var actions: some View {
        HStack {
            Button("Archive card") { confirmArchive = true }
                .foregroundStyle(KoppiColor.accent)
                .disabled(!store.canArchiveCard(id: card.id))
                .confirmationDialog("Archive this card?", isPresented: $confirmArchive, titleVisibility: .visible) {
                    Button("Archive") {
                        if store.archiveCard(id: card.id) { dismiss() } else { problem = "Please try again." }
                    }
                } message: {
                    Text("Its payments stay in History.")
                }
            Spacer()
            Button("Delete card") { confirmDelete = true }
                .foregroundStyle(Color(light: 0xC8102E, dark: 0xFF6961))
                .disabled(!store.canDeleteCard(id: card.id))
                .confirmationDialog("Delete this card?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete card and its payments", role: .destructive) {
                        if store.deleteCard(id: card.id) { dismiss() } else { problem = "Please try again." }
                    }
                } message: {
                    Text("This can't be undone.")
                }
        }
        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
        .frame(height: 44)
    }

    // MARK: Balance

    private var currencyCode: String { model.currencyCode }

    /// Written the way every other amount in the app is: "$" for the main currency.
    private var symbol: String {
        Money(minorUnits: 0, currencyCode: currencyCode)
            .shown(main: store.currencyCode, tidy: true)
            .replacingOccurrences(of: "0", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func plain(_ value: Decimal, digits: Int) -> String {
        value.formatted(.number.grouping(.automatic).precision(.fractionLength(digits)))
    }

    /// The typed balance, or `nil` while it isn't a number.
    private var typedBalance: Money? {
        // Any precision here: Money rounds to what the currency holds.
        guard let text = LiveAmountFormat.canonical(balanceText, locale: .current, fractionDigits: 8,
                                                    allowsNegative: true),
              text.range(of: #"^-?[0-9]{1,12}(\.[0-9]*)?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return Money.checked(major: value, currencyCode: currencyCode)
    }

    private var balanceChanged: Bool { balanceText != startingBalanceText }

    private var difference: Money? {
        guard balanceChanged, !model.changingCurrency, let recorded, let typed = typedBalance,
              typed.minorUnits != recorded.minorUnits else { return nil }
        return Money(minorUnits: typed.minorUnits - recorded.minorUnits, currencyCode: recorded.currencyCode)
    }

    private var todayChange: String? {
        guard let recorded, let typed = typedBalance, let now = store.availableAllowance,
              let next = store.reconciliationPreview(cardID: card.id, target: typed, baseline: recorded),
              next.remainingToday != now.remainingToday else { return nil }
        func text(_ minorUnits: Int) -> String {
            let amount = Money(minorUnits: minorUnits, currencyCode: store.currencyCode)
            let shown = amount.magnitude.shown(main: store.currencyCode)
            return minorUnits < 0 ? "\(shown) over" : shown
        }
        return "Left today \(text(now.remainingToday)) → \(text(next.remainingToday))"
    }

    // MARK: Save

    private var canSave: Bool {
        !model.trimmedName.isEmpty && (!balanceChanged || typedBalance != nil)
            && (!model.changingCurrency || typedBalance != nil)
    }

    private func add() {
        model.openingBalance = typedBalance?.decimalValue
        guard model.canSave || balanceText.isEmpty else {
            problem = "\(currencyCode) can't hold that amount. Check the balance."
            return
        }
        let next = model.makeCard()
        Task {
            do {
                #if DEBUG
                try await store.saveCardWithEntitlement(next, lookup: { true })
                #else
                try await store.saveCardWithEntitlement(next)
                #endif
                saved += 1
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func save() {
        if isNew { return add() }
        // A new currency restates the opening balance. Otherwise the balance is
        // corrected on today's date, after the card itself is saved.
        if model.changingCurrency {
            model.openingBalance = typedBalance?.decimalValue
            guard model.canSave else {
                problem = "\(currencyCode) can't hold that amount. Check the balance."
                return
            }
        }
        let next = model.makeCard(existing: card)
        if next != card, !store.upsertCard(next, correcting: card) {
            problem = "Check the name and try again."
            return
        }
        if !model.changingCurrency, difference != nil, let recorded, let typed = typedBalance,
           !store.reconcileAccount(cardID: card.id, actualBalance: typed, expectedRecorded: recorded) {
            problem = "The card is saved, but its balance couldn't be corrected."
            return
        }
        saved += 1
        dismiss()
    }
}

/// Every currency, searchable.
private struct CurrencyList: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var codes: [String] {
        let all = Locale.commonISOCurrencyCodes
        guard !search.isEmpty else { return all }
        return all.filter {
            $0.localizedCaseInsensitiveContains(search) || name($0).localizedCaseInsensitiveContains(search)
        }
    }

    private func name(_ code: String) -> String {
        Locale.current.localizedString(forCurrencyCode: code) ?? code
    }

    var body: some View {
        List(codes, id: \.self) { code in
            Button {
                selection = code
                dismiss()
            } label: {
                HStack {
                    Text(verbatim: name(code))
                    Spacer()
                    Text(verbatim: code).foregroundStyle(KoppiColor.secondary)
                    if code == selection {
                        Image(systemName: "checkmark").foregroundStyle(KoppiColor.accent)
                    }
                }
                .font(.medeo(17))
                .foregroundStyle(KoppiColor.ink)
            }
        }
        .listStyle(.plain)
        .searchable(text: $search)
        .navigationTitle("Currency")
        .navigationBarTitleDisplayMode(.inline)
    }
}
