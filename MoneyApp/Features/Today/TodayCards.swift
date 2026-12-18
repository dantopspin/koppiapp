import SwiftUI

/// The To spend case with the card stack under it.
struct TodayCards: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var order: CardStackOrder { .shared }
    @State private var showAll = false
    @State private var editing: Card?
    @Namespace private var zoom

    private let caseHeight: CGFloat = 208
    private let peek: CGFloat = 44
    private let frontHeight: CGFloat = 136

    private var stack: [Card] {
        // The default account starts at the front.
        order.stack(of: store.activeCards)
    }

    var body: some View {
        let hiddenCount = max(0, stack.count - 3)
        VStack(spacing: 0) {
            cardStack
            if hiddenCount > 0 {
                // The other cards are behind the stack: say so, and open the full list.
                Button { showAll = true } label: {
                    Text("+\(hiddenCount) more")
                        .font(.medeo(13, weight: .medium, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.ink.opacity(0.75))
                        .padding(.horizontal, Space.m)
                        .frame(height: 28)
                        .background(KoppiColor.tappable, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .padding(.vertical, -8)
                .accessibilityLabel("\(hiddenCount) more cards, show all")
            }
        }
        .sheet(isPresented: $showAll) { allCards }
        .sheet(item: $editing) { card in
            EditCardView(card: card, balance: store.availableBalance(of: card), defaultCurrency: store.currencyCode)
                .navigationTransition(.zoom(sourceID: card.id, in: zoom))
        }
    }

    private var cardStack: some View {
        let shown = Array(stack.suffix(3))
        return ZStack(alignment: .top) {
            toSpend
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, card in
                let isFront = index == shown.count - 1
                // A tap brings a card forward; a tap on the front one edits it.
                Button {
                    if isFront { editing = card } else { bringForward(card.id) }
                } label: {
                    CardFace(card: card, isFront: isFront)
                        .frame(height: isFront ? frontHeight : 80, alignment: .top)
                        .matchedTransitionSource(id: card.id, in: zoom)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Space.s)
                .offset(y: caseHeight - 24 + CGFloat(index) * peek)
                .zIndex(Double(index + 1))
                .transition(.opacity)
            }
        }
        .frame(height: caseHeight - 24 + CGFloat(max(0, shown.count - 1)) * peek + (shown.isEmpty ? 24 : frontHeight),
               alignment: .top)
    }

    private func bringForward(_ id: Card.ID) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3)) {
            order.bringForward(id, in: store.activeCards)
        }
    }

    // MARK: To spend

    private var toSpend: some View {
        let allowance = store.availableAllowance
        let total = store.cardSummaries.first { $0.id == .all }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("To spend").font(.medeo(17, weight: .semibold))
                Spacer()
                Button { showAll = true } label: {
                    HStack(spacing: Space.xs) {
                        if let total, total.isBalanceAvailable {
                            Amount(total.balance)
                            Text(verbatim: "·")
                        }
                        Text("\(store.activeCards.count) cards")
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                    }
                    .font(.medeo(13, relativeTo: .footnote))
                }
                .buttonStyle(.plain)
            }
            if let allowance {
                let remaining = Money(minorUnits: allowance.remainingToday, currencyCode: store.currencyCode)
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Amount(remaining.magnitude, tidy: true)
                        .font(.medeo(64, weight: .semibold, relativeTo: .largeTitle))
                        .tracking(-1)
                        .shadow(color: Color(hex: 0x1E1464).opacity(0.35), radius: 0, y: 1.5)
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                    Text(allowance.isOver ? "over today" : "left today")
                        .font(.medeo(17, weight: .medium))
                        .fixedSize()
                }
                .frame(height: 64)
                .padding(.top, Space.m)
                meter(allowance)
                    .padding(.top, Space.m)
                HStack {
                    HStack(spacing: Space.xs) {
                        Amount(Money(minorUnits: allowance.spentToday, currencyCode: store.currencyCode), tidy: true)
                        Text("of")
                        Amount(Money(minorUnits: allowance.dailyAmount, currencyCode: store.currencyCode), tidy: true)
                        Text("spent")
                    }
                    Spacer()
                    Text("\(allowance.daysLeft) days to payday")
                }
                .font(.medeo(13, relativeTo: .footnote))
                .padding(.top, Space.m)
            } else {
                Text(UserDefaults.standard.bool(forKey: MoneyStore.paydayPendingKey)
                     ? "Choose your payday to see today's number."
                     : "Set up a budget to see today's number.")
                    .font(.medeo(17))
                    .padding(.top, Space.xl)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.xl)
        .foregroundStyle(.white)
        .frame(height: caseHeight)
        .background { CaseBackground() }
    }

    private func meter(_ allowance: DailyAllowance) -> some View {
        let spent = allowance.dailyAmount > 0
            ? min(1, max(0, Double(allowance.spentToday) / Double(allowance.dailyAmount)))
            : 1
        return PrivateMeter(fraction: spent)
    }

    // MARK: All cards

    private var allCards: some View {
        NavigationStack {
            List {
                Section("In stack") {
                    ForEach(order.inStack(of: store.activeCards)) { cardRow($0) }
                }
                let behind = order.notInStack(of: store.activeCards)
                if !behind.isEmpty {
                    Section("Not in stack") {
                        ForEach(behind) { cardRow($0) }
                    }
                }
            }
            .navigationTitle("All cards")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func cardRow(_ card: Card) -> some View {
        Button {
            bringForward(card.id)
            showAll = false
        } label: {
            HStack(spacing: Space.m) {
                RoundedRectangle(cornerRadius: 5).fill(card.tint.fill).frame(width: 32, height: 22)
                Text(verbatim: card.name)
                Spacer()
                if let balance = store.availableBalance(of: card) {
                    Amount(balance).foregroundStyle(KoppiColor.secondary)
                } else {
                    Text("Set balance").foregroundStyle(KoppiColor.secondary)
                }
            }
            .font(.medeo(17))
            .foregroundStyle(KoppiColor.ink)
        }
    }
}

private struct PrivateMeter: View {
    let fraction: Double
    @AppStorage("today.maskBalances") private var hidden = false

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.black.opacity(0.22))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white)
                        .frame(width: hidden ? 0 : proxy.size.width * fraction)
                }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

private struct CardFace: View {
    let card: Card
    let isFront: Bool
    @Environment(MoneyStore.self) private var store

    var body: some View {
        let balance = store.availableBalance(of: card)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                CardSymbol(symbol: card.symbol)
                Text(verbatim: card.name).font(.medeo(17, weight: .semibold))
                if let lastFour = card.lastFour {
                    Text(verbatim: "•• \(lastFour)").font(.medeo(13, relativeTo: .footnote))
                }
                Spacer()
                if !isFront, let balance {
                    Amount(balance).font(.medeo(17, weight: .medium))
                }
            }
            .lineLimit(1)
            .frame(height: 20)
            if isFront {
                Group {
                    if let balance {
                        Amount(balance)
                    } else {
                        Text("Set balance")
                    }
                }
                .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                .tracking(-1.5)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .frame(height: 56)
                .padding(.top, Space.s)
                Spacer(minLength: 0)
                // Long languages (Russian) can't fit "spent today": drop that word, never cut the amount.
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Label(card.isSpendable ? "In your daily number" : "Not counted",
                              systemImage: card.isSpendable ? "checkmark.circle" : "minus.circle")
                        Spacer()
                        HStack(spacing: Space.xs) {
                            Amount(spentToday, tidy: true)
                            Text("spent today")
                        }
                    }
                    HStack {
                        Label(card.isSpendable ? "In your daily number" : "Not counted",
                              systemImage: card.isSpendable ? "checkmark.circle" : "minus.circle")
                        Spacer()
                        HStack(spacing: Space.xs) {
                            Amount(spentToday, tidy: true)
                        }
                    }
                }
                .font(.medeo(13, relativeTo: .footnote))
                .lineLimit(1)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.l)
        .padding(.bottom, Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(card.tint.foreground)
        .background {
            shape.fill(card.tint.fill)
                .overlay(CardPattern(pattern: card.pattern, color: card.tint.foreground).clipShape(shape))
                .overlay(shape.strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .shadow(color: Color(hex: 0x140A46).opacity(0.24), radius: 8, y: -5)
        }
        .contentShape(shape)
    }

    private var spentToday: Money {
        let total = store.todaysPayments(for: .card(card.id))
            .filter { $0.kind == .moneyOut && $0.cardID == card.id && $0.amount.currencyCode == card.currencyCode }
            .reduce(0) { $0 + $1.amount.minorUnits }
        return Money(minorUnits: total, currencyCode: card.currencyCode)
    }
}
