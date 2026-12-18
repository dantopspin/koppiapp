import SwiftUI

/// The choices in History's Filter sheet.
struct HistoryChoices: Equatable {
    var period: HistoryDateRange.Preset = .thisMonth
    var cardID: Card.ID?
    var category: SpendCategory?

    var count: Int {
        (period != .thisMonth ? 1 : 0) + (cardID != nil ? 1 : 0) + (category != nil ? 1 : 0)
    }
}

struct HistoryView: View {
    @Environment(MoneyStore.self) private var store
    @State private var choices = HistoryChoices()
    @State private var kind = HistoryFilter.all
    @State private var search = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var selectedDay: Date?
    @State private var showFilter = false
    @State private var page: String?
    @State private var editing: Payment?
    @State private var deleted = 0
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Group {
                let sections = sections(for: choices, on: selectedDay)
                List {
                    summary(search.isEmpty ? sections : self.sections(for: choices, on: selectedDay, matching: ""))
                        .padding(.top, Space.l)
                        .plainRow()
                    // Edge to edge, so older days peek in from the side.
                    dayStrip
                        .padding(.top, Space.l)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(KoppiColor.background)
                    typeMenu
                        .padding(.top, Space.s)
                        .plainRow()

                    if sections.isEmpty {
                        Text("No payments match")
                            .font(.medeo(15, relativeTo: .subheadline))
                            .foregroundStyle(KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 96)
                            .plainRow()
                    }
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.payments) { payment in
                                row(payment, divided: payment.id != section.payments.last?.id)
                            }
                        } header: {
                            header(section)
                        }
                    }
                }
                .listStyle(.plain)
                .listSectionSpacing(Space.l)
                .environment(\.defaultMinListRowHeight, 0)
                .scrollIndicators(.hidden)
                .scrollContentBackground(.hidden)
            }
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .modifier(SoftScrollEdges())
            .overlay { TopFade().allowsHitTesting(false) }
            .safeAreaInset(edge: .bottom) { UndoBanner() }
            .haptic(.warning, trigger: deleted)
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            // The search field takes the header's place, as on the mockup.
            .safeAreaInset(edge: .top, spacing: 0) {
                if searching { searchBar }
            }
            .toolbar(searching ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ScreenTitle("History")
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Search", systemImage: "magnifyingglass") {
                        searching = true
                    }
                        .tint(KoppiColor.accent)
                    Button("Charts", systemImage: "chart.bar") { page = "Charts" }
                        .tint(KoppiColor.accent)
                    Menu {
                        Button("Import from bank", systemImage: "square.and.arrow.down") { importing = true }
                        Button("Spending calendar", systemImage: "calendar") { page = "Spending calendar" }
                        Button("Recurring suggestions", systemImage: "arrow.triangle.2.circlepath") { page = "Recurring suggestions" }
                        Button("Trip budgets", systemImage: "suitcase") { page = "Trip budgets" }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .tint(KoppiColor.accent)
                }
            }
            // A new filter starts from the whole period again.
            .onChange(of: choices) { selectedDay = nil }
            .navigationDestination(item: $page) { name in
                if name == "Charts" { ChartsView() } else { NotBuiltYet(title: name) }
            }
            .sheet(isPresented: $showFilter) {
                HistoryFilterSheet(choices: $choices, count: { draft in
                    sections(for: draft).reduce(0) { $0 + $1.payments.count }
                })
            }
            .sheet(item: $editing) { AddPaymentView(editing: $0, currencyCode: store.currencyCode) }
            .sheet(isPresented: $importing) { ImportView() }
        }
    }

    /// A picked day wins over the period: the strip can reach past it.
    private func sections(for choices: HistoryChoices, on day: Date? = nil,
                          matching query: String? = nil) -> [DaySection] {
        var tokens: [HistoryToken] = []
        if let id = choices.cardID, let card = store.card(id: id) { tokens.append(.card(id, name: card.name)) }
        if let category = choices.category { tokens.append(.category(category)) }
        let found = store.daySections(matching: query ?? search, tokens: tokens, filter: kind,
                                      range: day == nil ? choices.period.range(today: store.now, calendar: store.calendar) : nil)
        guard let day else { return found }
        return found.filter { $0.day == day }
    }

    private var searchBar: some View {
        HStack(spacing: Space.s) {
            HStack(spacing: Space.s) {
                Image(systemName: "magnifyingglass").foregroundStyle(KoppiColor.secondary)
                TextField("Search payments", text: $search)
                    .focused($searchFocused)
                    .submitLabel(.search)
            }
            .padding(.horizontal, Space.l)
            .frame(height: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            Button {
                search = ""
                searching = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close search"))
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.s)
        .background(KoppiColor.background)
        .onAppear { searchFocused = true }
    }

    // MARK: Summary

    private func summary(_ sections: [DaySection]) -> some View {
        let counted: Payment.Kind = switch kind {
        case .moneyIn: .moneyIn
        case .moves: .move
        case .all, .moneyOut: .moneyOut
        }
        let total = sections.flatMap(\.payments)
            .filter { $0.kind == counted }
            .reduce(0) { $0 + $1.planAmount.minorUnits }
        let verb = switch counted {
        case .moneyOut: AppLanguage.localized("Spent")
        case .moneyIn: AppLanguage.localized("Received")
        case .move: AppLanguage.localized("Moved")
        }
        let period = switch choices.period {
        case .last7Days: AppLanguage.localized("in the last 7 days")
        case .thisMonth: AppLanguage.localized("this month")
        case .lastMonth: AppLanguage.localized("last month")
        case .last3Months: AppLanguage.localized("in 3 months")
        }
        let when = selectedDay.map { AppLanguage.localized("on \($0.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))") } ?? period
        return HStack(alignment: .bottom, spacing: Space.m) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "\(verb) \(when)")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                Amount(Money(minorUnits: total, currencyCode: store.currencyCode))
                    .font(.medeo(40, weight: .semibold, relativeTo: .largeTitle))
                    .tracking(-0.5)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .frame(height: 48)
                if sections.flatMap(\.payments).contains(where: { $0.kind == counted && $0.isConversionPending(planCurrency: store.currencyCode) }) {
                    Text("Some payments are still waiting for rates")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                        .padding(.top, Space.xs)
                }
            }
            Spacer(minLength: 0)
            Button { showFilter = true } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text("Filter")
                    if choices.count > 0 {
                        Text(verbatim: "\(choices.count)")
                            .font(.medeo(11, weight: .bold, relativeTo: .caption2))
                            .foregroundStyle(.white)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(KoppiColor.violet, in: Circle())
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(KoppiColor.accent)
                .frame(height: 44)
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: Day strip

    private var dayStrip: some View {
        let calendar = store.calendar
        let today = store.startOfToday
        // This month so far, and never fewer than a week.
        let count = max(7, calendar.component(.day, from: today))
        let days = (0..<count).compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        let spent = store.historySpendingByDay
        return ScrollView(.horizontal) {
            HStack(spacing: Space.s) {
                ForEach(days, id: \.self) { day in
                    let on = day == selectedDay
                    Button {
                        // A second tap lets go of the day.
                        guard selectedDay != day else {
                            selectedDay = nil
                            return
                        }
                        selectedDay = day
                    } label: {
                        VStack(spacing: Space.xs) {
                            Text(verbatim: day.formatted(.dateTime.weekday(.abbreviated)))
                                .font(.medeo(11, relativeTo: .caption2))
                                .opacity(on ? 1 : 0.6)
                            Text(verbatim: "\(calendar.component(.day, from: day))")
                                .font(.medeo(17, weight: .semibold))
                            Group {
                                if let money = spent[day] {
                                    ChipAmount(money: whole(money))
                                } else {
                                    Text(verbatim: "–")
                                }
                            }
                            .font(.medeo(13, relativeTo: .footnote))
                            .opacity(on ? 1 : 0.6)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        }
                        .padding(.horizontal, 2)
                        .frame(width: 62, height: 72)
                        .foregroundStyle(on ? Color.white : KoppiColor.ink)
                        .background(on ? KoppiColor.violet : Color(light: 0xF4F4F5, dark: 0x1C1C1E),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            if on || day == today {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(KoppiColor.violet, lineWidth: 1.5)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .environment(\.layoutDirection, .leftToRight)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, Space.xl, for: .scrollContent)
        .environment(\.layoutDirection, .rightToLeft)
        .frame(height: 72)
    }

    private func whole(_ money: Money) -> Money {
        var scale = 1
        for _ in 0..<money.fractionDigits { scale *= 10 }
        return Money(minorUnits: (money.minorUnits + scale / 2) / scale * scale, currencyCode: money.currencyCode)
    }

    private var typeMenu: some View {
        Menu {
            Picker("Payment type", selection: $kind) {
                ForEach(HistoryFilter.allCases) { Text(verbatim: name($0)).tag($0) }
            }
        } label: {
            HStack(spacing: Space.s) {
                Text(verbatim: name(kind))
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
            }
            .font(.medeo(17, weight: .semibold))
            .foregroundStyle(KoppiColor.ink)
            .frame(height: 44)
        }
    }

    private func name(_ filter: HistoryFilter) -> String {
        switch filter {
        case .all: AppLanguage.localized("All payments")
        case .moneyOut: AppLanguage.localized("Expenses")
        case .moneyIn: AppLanguage.localized("Income")
        case .moves: AppLanguage.localized("Transfers")
        }
    }

    // MARK: Rows

    private func header(_ section: DaySection) -> some View {
        let calendar = store.calendar
        let date = section.day.formatted(.dateTime.day().month(.abbreviated))
        let title: String
        if section.day == store.startOfToday {
            title = AppLanguage.localized("Today, \(date)")
        } else if section.day == calendar.date(byAdding: .day, value: -1, to: store.startOfToday) {
            title = AppLanguage.localized("Yesterday, \(date)")
        } else {
            title = "\(section.day.formatted(.dateTime.weekday(.wide))), \(date)"
        }
        let counted = section.payments.filter { $0.kind != .move }
        let net = counted.reduce(0) { $0 + ($1.kind == .moneyOut ? -1 : 1) * $1.planAmount.minorUnits }
        return HStack {
            Text(verbatim: title)
            Spacer()
            if counted.contains(where: { $0.isConversionPending(planCurrency: store.currencyCode) }) {
                // A partial sum would look like a real one.
                Text("Waiting for rates")
            } else if !counted.isEmpty {
                Amount(Money(minorUnits: abs(net), currencyCode: store.currencyCode), prefix: net < 0 ? "−" : "+")
                    .fontWeight(.semibold)
            }
        }
        .font(.medeo(13, relativeTo: .footnote))
        .foregroundStyle(KoppiColor.secondary)
        .frame(height: 32)
        .padding(.horizontal, Space.xl)
        .background(KoppiColor.background)
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }

    private func row(_ payment: Payment, divided: Bool) -> some View {
        let from = store.card(id: payment.cardID)?.name
        let detail: String
        if payment.kind == .move, let to = payment.destinationCardID.flatMap({ store.card(id: $0)?.name }) {
            detail = "\(from ?? "") → \(to)"
        } else {
            let category = store.categoryName(payment.category)
            detail = [category == store.displayTitle(for: payment) ? nil : category, from]
                .compactMap(\.self).joined(separator: " · ")
        }
        let prefix = switch payment.kind {
        case .moneyOut: "−"
        case .moneyIn: "+"
        case .move: ""
        }
        return Button { editing = payment } label: {
            ListRow(symbol: payment.kind == .move ? "arrow.left.arrow.right" : store.categorySymbol(payment.category),
                    title: store.displayTitle(for: payment),
                    detail: detail,
                    amount: payment.amount,
                    prefix: prefix,
                    divided: divided)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) {
                store.delete(payment)
                deleted += 1
            }
            .tint(.red)
        }
    }
}

private extension View {
    func plainRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: Space.xl, bottom: 0, trailing: Space.xl))
            .listRowSeparator(.hidden)
            .listRowBackground(KoppiColor.background)
    }
}

/// The amount inside a day tab, with the short currency sign ("$", "¥", "₽") when the
/// currency has one. A currency that only has a code ("UZS") shows digits alone: every
/// tab is in the main currency, and the page total above already names it.
private struct ChipAmount: View {
    let money: Money
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false

    var body: some View {
        Text(verbatim: hidden ? "••••" : text)
            .monospacedDigit()
    }

    private var text: String {
        let full = money.shown(main: store.currencyCode, tidy: true)
        if full.range(of: "[A-Za-z]{2,}", options: .regularExpression) != nil {
            return money.decimalValue.formatted(.number.precision(.fractionLength(0)))
        }
        return full
    }
}
