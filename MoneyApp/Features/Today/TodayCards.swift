import SwiftUI

/// The To spend case with the card stack under it.
struct TodayCards: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Back to front. Cards not listed sit behind in their saved order.
    @State private var order: [Card.ID] = []
    @State private var showAll = false

    private let caseHeight: CGFloat = 208
    private let peek: CGFloat = 44
    private let frontHeight: CGFloat = 136

    private var stack: [Card] {
        // The default account starts at the front.
        let cards = store.activeCards
        let ids = order.isEmpty ? cards.map(\.id) : order
        let known = ids.compactMap { id in cards.first { $0.id == id } }
        return cards.filter { !ids.contains($0.id) } + known
    }

    var body: some View {
        let shown = Array(stack.suffix(3))
        ZStack(alignment: .top) {
            toSpend
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, card in
                let isFront = index == shown.count - 1
                Button { bringForward(card.id) } label: {
                    CardFace(card: card, isFront: isFront)
                        .frame(height: isFront ? frontHeight : 80, alignment: .top)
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
        .sheet(isPresented: $showAll) { allCards }
    }

    private func bringForward(_ id: Card.ID) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3)) {
            order = stack.map(\.id).filter { $0 != id } + [id]
        }
    }

    // MARK: To spend

    private var toSpend: some View {
        let allowance = store.availableAllowance
        let spendable = store.activeCards.filter(\.isSpendable)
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
                        Text(verbatim: "\(spendable.count) of \(store.activeCards.count) cards")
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
                        .tracking(-2)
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
                    Text(verbatim: "\(allowance.daysLeft) days to payday")
                }
                .font(.medeo(13, relativeTo: .footnote))
                .padding(.top, Space.m)
            } else {
                Text("Set up a budget to see today's number.")
                    .font(.medeo(17))
                    .padding(.top, Space.xl)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.xl)
        .foregroundStyle(.white)
        .frame(height: caseHeight)
        .background {
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
            shape.fill(KoppiColor.violet)
                .overlay {
                    shape.fill(RadialGradient(colors: [.white.opacity(0.14), .clear],
                                              center: .init(x: 0.18, y: 0), startRadius: 0, endRadius: 320))
                }
                .overlay {
                    // The stitched edge that makes it a case rather than a card:
                    // a light thread one point below a dark one.
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .strokeBorder(Color(hex: 0x2C2178).opacity(0.55), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [5, 4]))
                        .padding(6)
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .strokeBorder(.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
                        .padding(6)
                        .offset(y: 1)
                }
                .shadow(color: KoppiColor.violet.opacity(0.28), radius: 14, y: 14)
        }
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
            List(store.activeCards) { card in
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
            .navigationTitle("All cards")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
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
                HStack {
                    Label(card.isSpendable ? "In your daily number" : "Not counted",
                          systemImage: card.isSpendable ? "checkmark.circle" : "minus.circle")
                    Spacer()
                    HStack(spacing: Space.xs) {
                        Amount(spentToday, tidy: true)
                        Text("spent today")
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
