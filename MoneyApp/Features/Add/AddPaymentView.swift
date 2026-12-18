import SwiftUI

/// The Add payment sheet, also used to edit one.
struct AddPaymentView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var model: AddPaymentModel
    @State private var scrolledCard: Card.ID?
    @State private var showCalendar = false
    @State private var confirmDiscard = false
    @State private var problem: String?
    @State private var page: String?
    @State private var saved = 0
    /// Height the screen's content has to work with; decides how tall the cards are.
    @State private var contentHeight: CGFloat = 0
    /// The status line as it was on Save. Once the ledger holds the payment,
    /// working it out again would count the amount twice while the sheet closes.
    @State private var leaving: (text: String, color: Color)?
    private let editing: Payment?
    /// Set when this is "Fix it" on a caught payment: saving keeps it.
    private let capture: CheckItem?
    @State private var generation: UUID?

    init(editing: Payment? = nil, currencyCode: String) {
        self.editing = editing
        capture = nil
        _model = State(initialValue: AddPaymentModel(editing: editing, currencyCode: currencyCode))
    }

    init(amount: Money) {
        editing = nil
        capture = nil
        _model = State(initialValue: AddPaymentModel(amount: amount))
    }

    init(fixing item: CheckItem, currencyCode: String) {
        editing = item.asPayment
        capture = item
        _model = State(initialValue: AddPaymentModel(editing: item.asPayment, currencyCode: currencyCode))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                cardSwiper.padding(.top, Space.l)
                dots
                statusLine
                Spacer(minLength: Space.m)
                AddDetailsRow(model: model, showCalendar: $showCalendar)
                    .padding(.horizontal, Space.xl)
                chips.padding(.top, Space.m)
                saveButton
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.m)
                AddKeypad(model: model)
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.m)
                    .padding(.bottom, Space.s)
            }
            .keyboardDone()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .navigationDestination(item: $page) { NotBuiltYet(title: $0) }
            .onAppear { if generation == nil { generation = store.ledgerGeneration } }
        }
        .interactiveDismissDisabled(model.hasMeaningfulDraft)
        .sheet(isPresented: $showCalendar) { AddCalendarSheet(model: model) }
        .alert("Couldn't save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
        .haptic(.impact(weight: .light), trigger: model.keyTicks)
        .haptic(.error, trigger: model.refusedTicks)
        .haptic(.success, trigger: saved)
        .onAppear {
            model.start(in: store)
            scrolledCard = model.cardID
            chooseDestination()
        }
        .onChange(of: scrolledCard) { _, id in
            if let id { model.cardID = id }
        }
        .onChange(of: model.cardID) {
            model.reviewCurrencyChange(to: model.currencyCode(in: store))
            chooseDestination()
        }
        .onChange(of: model.kind) {
            chooseDestination()
            suggest()
        }
        .onChange(of: model.note) { suggest() }
        .onChange(of: model.input) { quote() }
        .onChange(of: model.destinationCardID) { quote() }
    }

    private var cards: [Card] {
        var list = stacked
        if let id = model.cardID, !list.contains(where: { $0.id == id }), let card = store.card(id: id) {
            list.append(card)
        }
        return list
    }

    /// The default card first, then the rest as Today stacks them.
    private var stacked: [Card] {
        let list = Array(store.activeCards.reversed())
        guard let first = store.defaultCard?.id else { return list }
        return list.filter { $0.id == first } + list.filter { $0.id != first }
    }

    private var others: [Card] { stacked.filter { $0.id != model.cardID } }

    private func chooseDestination() {
        guard model.kind == .move else { return }
        if model.destinationCardID == nil || model.destinationCardID == model.cardID {
            model.destinationCardID = others.first?.id
        }
        quote()
    }

    private func suggest() {
        model.suggestCategory(from: store.payments, rules: store.merchantRules, revision: store.paymentsRevision)
    }

    private func quote() {
        guard let destination = model.destinationCardID.flatMap({ store.card(id: $0) }) else { return }
        model.updateTransferQuote(from: model.currencyCode(in: store), to: destination.currencyCode, rates: store.rates)
    }

    // MARK: Top bar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close", systemImage: "xmark") {
                if model.hasMeaningfulDraft { confirmDiscard = true } else { dismiss() }
            }
            .tint(KoppiColor.accent)
            .confirmationDialog("Discard this payment?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
        }
        ToolbarItem(placement: .principal) {
            Picker("Type", selection: $model.kind) {
                Text("Expense").tag(Payment.Kind.moneyOut)
                Text("Income").tag(Payment.Kind.moneyIn)
                Text("Move").tag(Payment.Kind.move)
            }
            .pickerStyle(.segmented)
            .frame(width: 232)
        }
        ToolbarItem(placement: .topBarTrailing) {
            if editing != nil || model.kind == .moneyOut {
                moreMenu
            }
        }
    }

    private var moreMenu: some View {
            Menu {
                if let capture {
                    Button("Delete payment", systemImage: "trash", role: .destructive) {
                        if store.reject(capture) { dismiss() } else { problem = "Please try again." }
                    }
                } else if let editing {
                    Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(editing) }
                    if model.kind == .moneyOut {
                        Button("Split across categories", systemImage: "arrow.triangle.branch") { page = "Split across categories" }
                    }
                    if store.canDeletePayment(editing) {
                        Button("Delete payment", systemImage: "trash", role: .destructive) {
                            leaving = status
                            store.delete(editing)
                            dismiss()
                        }
                    }
                } else {
                    Button("Split across categories", systemImage: "arrow.triangle.branch") { page = "Split across categories" }
                    Menu("Repeat a past payment", systemImage: "arrow.triangle.2.circlepath") {
                        ForEach(AddEntrySuggestions.make(from: store.payments, now: store.now).templates) { item in
                            Button(store.displayTitle(for: item) + "  " + item.amount.shown(main: store.currencyCode)) {
                                model.applyRepeatTemplate(item)
                            }
                        }
                    }
                    .disabled(!model.canApplyRepeatTemplate)
                    Button("Scan receipt", systemImage: "camera") { page = "Scan receipt" }
                }
            } label: {
                Label("More options", systemImage: "ellipsis")
            }
            .tint(KoppiColor.accent)
    }

    // MARK: Cards

    private var cardSwiper: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.s) {
                ForEach(cards) { card in
                    face(card)
                        .containerRelativeFrame(.horizontal) { width, _ in width - Space.xxxl }
                        .onTapGesture { withAnimation { scrolledCard = card.id } }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, Space.xl, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $scrolledCard)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .frame(height: cardHeight)
    }

    /// A little taller where the screen has room (iPhone 16 and up, Plus and Pro Max);
    /// the original height on short screens so nothing gets squeezed.
    private var cardHeight: CGFloat { contentHeight >= 715 ? 184 : 164 }

    private func face(_ card: Card) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let balance = store.availableBalance(of: card)
        let selected = card.id == model.cardID
        return VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                CardSymbol(symbol: card.symbol)
                Text(verbatim: card.name).font(.medeo(17, weight: .semibold))
                if let lastFour = card.lastFour {
                    Text(verbatim: "•• \(lastFour)").font(.medeo(13, relativeTo: .footnote))
                }
                Spacer()
            }
            Text(verbatim: selected ? expression : " ")
                .font(.medeo(13, relativeTo: .footnote))
                .frame(height: 16)
            Text(verbatim: selected ? typed(card.currencyCode) : "")
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .tracking(-1.5)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .contentTransition(.numericText())
                .opacity(model.input.text.isEmpty && !model.input.isCalculating ? 0.75 : 1)
                .frame(height: 52)
            Spacer(minLength: 0)
            HStack {
                if let balance {
                    HStack(spacing: Space.xs) {
                        Text("Balance")
                        Amount(balance)
                    }
                } else {
                    Text("Set balance")
                }
                Spacer()
                Text(card.isSpendable ? "In your daily number" : "Not counted")
            }
            .font(.medeo(13, relativeTo: .footnote))
            .lineLimit(1)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.l)
        .frame(height: cardHeight)
        .foregroundStyle(card.tint.foreground)
        .background {
            shape.fill(card.tint.fill)
                .shadow(color: .black.opacity(0.08), radius: 3, y: 2)
                .shadow(color: .black.opacity(0.08), radius: 8, y: 6)
                .overlay(CardPattern(pattern: card.pattern, color: card.tint.foreground).clipShape(shape))
        }
        .contentShape(shape)
    }

    /// What has been typed, keeping a trailing point or zero as it was typed.
    private func typed(_ code: String) -> String {
        let input = model.input
        // A loaded amount shows as money ($2.50); a typed one as typed ($2.5).
        if input.isCalculating || input.text.isEmpty || model.amountIsLoaded {
            let money = Money(minorUnits: input.minorUnits, currencyCode: code)
            return money.shown(main: store.currencyCode, tidy: true)
        }
        let parts = input.text.split(separator: ".", omittingEmptySubsequences: false)
        let digits = CurrencyInfo.fractionDigits(for: code)
        let whole = Int(parts.first ?? "0") ?? 0
        var scale = 1
        for _ in 0..<digits { scale *= 10 }
        var text = Money(minorUnits: whole * scale, currencyCode: code)
            .formatted(showsFraction: false, narrow: code == store.currencyCode)
        if parts.count == 2, let last = text.lastIndex(where: \.isNumber) {
            let point = Locale.current.decimalSeparator ?? "."
            text.insert(contentsOf: point + String(parts[1]), at: text.index(after: last))
        }
        return text
    }

    private var expression: String {
        guard let pending = model.input.pendingExpression else { return " " }
        var scale = 1
        for _ in 0..<model.input.fractionDigits { scale *= 10 }
        let left = (Decimal(pending.lhs) / Decimal(scale)).formatted()
        return "\(left) \(pending.op.symbol) \(model.input.text.isEmpty ? "…" : model.input.text)"
    }

    private var dots: some View {
        HStack(spacing: Space.l) {
            ForEach(cards) { card in
                Capsule()
                    .fill(card.id == model.cardID ? KoppiColor.ink : Color(light: 0xD2D2D7, dark: 0x48484A))
                    .frame(width: card.id == model.cardID ? 24 : 8, height: 8)
                    .onTapGesture { withAnimation { scrolledCard = card.id } }
            }
        }
        .frame(height: 24)
        .accessibilityHidden(true)
    }

    // MARK: What it does to today

    private func money(_ minorUnits: Int, _ code: String? = nil) -> String {
        hidden ? "••••" : Money(minorUnits: minorUnits, currencyCode: code ?? store.currencyCode)
            .shown(main: store.currencyCode)
    }

    @ViewBuilder
    private var statusLine: some View {
        if model.pendingAmountCurrency != nil {
            Button("Clear the amount to use this card's currency") { model.clearAmountForNewCurrency() }
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.accent)
                .frame(height: 20)
        } else if let destination = foreignDestination {
            HStack(spacing: Space.s) {
                Text("Arrives in \(destination.currencyCode)")
                    .foregroundStyle(KoppiColor.secondary)
                TextField("Amount", value: Binding(get: { model.receivedMajor },
                                                   set: { model.setReceivedManually($0) }),
                          format: .number)
                    .keyboardType(.decimalPad)
                    .fixedSize()
            }
            .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            .frame(height: 20)
        } else {
            let line = leaving ?? (capture == nil ? status : (text: "Counts once you keep it", color: KoppiColor.secondary))
            Text(verbatim: line.text)
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(line.color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .contentTransition(.numericText())
                .frame(height: 20)
                .padding(.horizontal, Space.xl)
        }
    }

    private var foreignDestination: Card? {
        guard model.kind == .move,
              let destination = model.destinationCardID.flatMap({ store.card(id: $0) }),
              destination.currencyCode != model.currencyCode(in: store) else { return nil }
        return destination
    }

    private var status: (text: String, color: Color) {
        let card = model.cardID.flatMap { store.card(id: $0) }
        let red = Color(light: 0xC8102E, dark: 0xFF6961)
        if model.kind == .move {
            let destination = model.destinationCardID.flatMap { store.card(id: $0) }
            guard let card, let destination else { return (AppLanguage.localized("Add another card to move money"), KoppiColor.secondary) }
            return (AppLanguage.localized("Moving from \(card.name) to \(destination.name)"), KoppiColor.secondary)
        }
        if model.kind == .moneyOut, let card, card.skipsDailyNumber {
            return (AppLanguage.localized("\(card.name) isn't counted in today's money"), KoppiColor.secondary)
        }
        switch model.meter(in: store) {
        case .left(let n): return (AppLanguage.localized("\(money(n)) left today"), KoppiColor.ink)
        case .over(let n): return (AppLanguage.localized("\(money(n)) over today's money"), red)
        case .leftAfter(let n, _): return (AppLanguage.localized("\(money(n)) left today after this"), KoppiColor.ink)
        case .overAfter(let n, _): return (AppLanguage.localized("\(money(n)) over today's money"), red)
        case .countsOn(let date):
            return (AppLanguage.localized("Counts on \(date.formatted(.dateTime.day().month(.abbreviated)))"), KoppiColor.secondary)
        case .recorded(let date):
            return (AppLanguage.localized("Recorded on \(date.formatted(.dateTime.day().month(.abbreviated)))"), KoppiColor.secondary)
        case .changed(let before, let after):
            return (AppLanguage.localized("Left today \(money(before)) → \(money(after))"), KoppiColor.ink)
        case .goesTo(let name): return (AppLanguage.localized("Goes to \(name)"), KoppiColor.secondary)
        case .moneyIn: return (AppLanguage.localized("Money in"), KoppiColor.secondary)
        case nil: return (" ", KoppiColor.secondary)
        }
    }

    // MARK: What for

    @ViewBuilder
    private var chips: some View {
        if model.kind == .move {
            ScrollView(.horizontal) {
                HStack(spacing: Space.s) {
                    ForEach(others) { card in
                        chip("To \(card.name)", on: model.destinationCardID == card.id) {
                            model.destinationCardID = card.id
                        }
                    }
                }
            }
            .contentMargins(.horizontal, Space.xl, for: .scrollContent)
            .scrollIndicators(.hidden)
            .frame(height: 44)
        } else {
            categoryChips
        }
    }

    private var categoryChips: some View {
        let income = model.kind == .moneyIn
        let all = store.categories(isIncome: income)
        let selected = income ? model.incomeCategory : model.category
        var shown = Array(all.prefix(income ? 4 : 6))
        if !shown.contains(selected) { shown.insert(selected, at: 0) }
        let rest = all.filter { !shown.contains($0) }
        return HStack(spacing: Space.s) {
            ScrollView(.horizontal) {
                HStack(spacing: Space.s) {
                    ForEach(shown, id: \.self) { category in
                        chip(store.categoryName(category), on: category == selected) {
                            model.selectCategory(category)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            if !rest.isEmpty {
                Menu {
                    ForEach(rest, id: \.self) { category in
                        Button(store.categoryName(category), systemImage: store.categorySymbol(category)) {
                            model.selectCategory(category)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(KoppiColor.accent)
                        .frame(width: 44, height: 44)
                        .background(Color(light: 0xF4F4F5, dark: 0x1C1C1E), in: Circle())
                }
                .accessibilityLabel(Text("More categories"))
            }
        }
        .frame(height: 44)
        .padding(.horizontal, Space.xl)
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.medeo(13, weight: .semibold, relativeTo: .footnote))
                .foregroundStyle(on ? Color.white : KoppiColor.ink)
                .padding(.horizontal, Space.m)
                .frame(height: 36)
                .background(on ? KoppiColor.violet : Color(light: 0xF4F4F5, dark: 0x1C1C1E), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Save

    private var saveButton: some View {
        let valid = model.canSave && (model.kind != .move || model.destinationCardID != nil)
        let unchanged = valid && capture == nil && editing != nil && !model.hasMeaningfulDraft
        let ready = valid && !unchanged
        let code = model.currencyCode(in: store)
        let title: String
        if unchanged {
            title = AppLanguage.localized("No changes yet")
        } else if ready && capture != nil {
            title = AppLanguage.localized("Save and keep")
        } else if ready && editing != nil {
            title = AppLanguage.localized("Save changes")
        } else if ready {
            let amount = Money(minorUnits: model.input.minorUnits, currencyCode: code).shown(main: store.currencyCode)
            title = model.kind == .move ? AppLanguage.localized("Move \(amount)") : AppLanguage.localized("Save \(amount)")
        } else {
            title = switch model.input.expressionIssue {
            case .divisionByZero: AppLanguage.localized("Can't divide by zero")
            case .missingOperand: AppLanguage.localized("Finish the sum")
            case nil: AppLanguage.localized("Enter amount")
            }
        }
        return Button(action: save) {
            Text(verbatim: title)
                .font(.medeo(16, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(ready ? Color.white : KoppiColor.secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(ready ? KoppiColor.violet : Color(light: 0xF4F4F5, dark: 0x1C1C1E), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
    }

    private func save() {
        let destination = model.destinationCardID.flatMap { store.card(id: $0) }
        guard let payment = model.makePayment(currencyCode: model.currencyCode(in: store),
                                              destinationCurrency: destination?.currencyCode) else {
            problem = "Check the amount and the cards."
            return
        }
        let line = status
        let stored: Bool
        if let capture {
            stored = store.saveReviewedPayment(payment, original: capture.asPayment,
                                               ledgerGeneration: generation ?? store.ledgerGeneration)
        } else {
            stored = store.save(payment)
        }
        guard stored else {
            problem = store.saveProblem.map { String(localized: $0.message) } ?? "Please try again."
            return
        }
        leaving = line
        saved += 1
        dismiss()
    }

    private func duplicate(_ payment: Payment) {
        var copy = Payment(kind: payment.kind, amount: payment.amount, category: payment.category,
                           cardID: payment.cardID, note: payment.note, date: store.now,
                           destinationCardID: payment.destinationCardID,
                           destinationAmount: payment.destinationAmount)
        copy.attachmentFilename = nil
        let line = status
        if store.save(copy) {
            leaving = line
            saved += 1
            dismiss()
        } else {
            problem = store.saveProblem.map { String(localized: $0.message) } ?? "Please try again."
        }
    }
}
