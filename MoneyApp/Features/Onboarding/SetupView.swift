import SwiftUI

/// Cards and payday: the two things the daily number needs.
struct SetupView: View {
    let done: () -> Void

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var adding: Card?
    @State private var editing: Card?
    /// Empty until picked: a guessed payday gives a confident, wrong number.
    @State private var payday: Date?
    @State private var draft = Date.now
    @State private var choosing = false
    @State private var rhythm = PayRhythm.monthly
    @State private var opened = false
    /// Which violet word is softly lit by the one-time "these are tappable" hint.
    @State private var hint: Int?
    @State private var touched = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tomorrow: Date {
        store.calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
    }

    private var ready: Bool { !store.activeCards.isEmpty && payday != nil }

    private var action: LocalizedStringKey {
        if store.activeCards.isEmpty { return "Add a card to start" }
        return payday == nil ? "Choose your payday" : "Start"
    }

    /// The card the sentence is about: one that counts toward To spend, else any.
    private var firstCard: Card? { store.activeCards.first(where: \.isSpendable) ?? store.activeCards.first }

    /// Today's own rules run for the chosen payday, so this is the number Today shows after Start.
    private var preview: (amount: Money, days: Int)? {
        guard !store.activeCards.isEmpty, let payday, let result = store.setupPreview(payday: payday) else { return nil }
        return (Money(minorUnits: max(0, result.remainingToday), currencyCode: store.currencyCode), result.daysLeft)
    }

    private var rhythmWords: LocalizedStringKey {
        switch rhythm {
        case .monthly: "monthly"
        case .everyTwoWeeks: "every 2 weeks"
        case .weekly: "weekly"
        case .changes: "irregularly"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxxl) {
                    sentence
                    toSpendCase
                    Text("Tap the violet words to change them. Your daily number moves with them.")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                        .padding(.horizontal, Space.xs)
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.s)
            }
            .font(.medeo(17))
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .tint(KoppiColor.accent)
            .navigationTitle("Set up your number")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // Someone moving to a new phone starts here, not from scratch.
                    NavigationLink("Restore") { BackupView() }
                        .tint(KoppiColor.accent)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: Space.xs) {
                    Button(action: start) {
                        Text(action)
                            .font(.medeo(16, weight: .semibold))
                            .foregroundStyle(ready ? Color.white : KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(ready ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
                    }
                    // Its own style, so the system doesn't fade the words out.
                    .buttonStyle(Unfaded())
                    .disabled(!ready)
                    Button {
                        store.adoptCardCurrency()
                        done()
                    } label: {
                        Text("Set up later")
                            .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                            .foregroundStyle(KoppiColor.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Space.xxl)
                .padding(.bottom, Space.s)
                .background(KoppiColor.background)
            }
        }
        .sheet(item: $adding) { card in
            EditCardView(card: card, balance: nil, defaultCurrency: store.currencyCode, isNew: true)
        }
        .sheet(item: $editing) { card in
            EditCardView(card: card, balance: store.availableBalance(of: card), defaultCurrency: store.currencyCode)
        }
        .sheet(isPresented: $choosing) { calendarSheet }
        // One calm pass over the tappable words, then it stops. Never with Reduce Motion, never after a tap.
        .task {
            guard !reduceMotion else { return }
            try? await Task.sleep(for: .seconds(1))
            for word in 0..<4 {
                guard !touched, !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.35)) { hint = word }
                try? await Task.sleep(for: .milliseconds(550))
            }
            withAnimation(.easeInOut(duration: 0.35)) { hint = nil }
        }
        .onAppear {
            guard !opened else { return }
            opened = true
            UserDefaults.standard.set(true, forKey: MoneyStore.paydayPendingKey)
        }
        // Restoring a backup brings its own payday; show it, don't overwrite it.
        .onChange(of: store.plan.end) { readPlan() }
        .onChange(of: store.plan.rhythm) { readPlan() }
    }

    // MARK: The sentence

    /// Russian puts the card before its name ("на карте Cash, а зарплату…"), so the comma follows the name.
    private var commaAfterCard: Bool {
        AppLanguage.activeEffectiveLocale().language.languageCode?.identifier == "ru"
    }

    private var sentence: some View {
        SentenceFlow {
            word(AppLanguage.localized("I have"))
            value(index: 0, trailing: nil, action: openCard) {
                if let card = firstCard, let balance = store.availableBalance(of: card) {
                    Amount(balance)
                } else {
                    Text("your balance")
                }
            }
            word(AppLanguage.localized("on my"))
            value(index: 1, trailing: commaAfterCard ? "," : nil, action: openCard) {
                if let card = firstCard { Text(verbatim: card.name) } else { Text("bank card") }
            }
            word(AppLanguage.localized("card, and I get paid on"))
            value(index: 2, trailing: ",", action: openCalendar) {
                if let payday {
                    Text(payday, format: .dateTime.day().month(.abbreviated))
                } else {
                    Text("a day")
                }
            }
            Menu {
                Picker("Repeats", selection: $rhythm) {
                    ForEach(PayRhythm.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                HStack(spacing: 0) {
                    Text(rhythmWords).underline(true, color: KoppiColor.violet)
                    Text(verbatim: ".")
                }
                .font(.medeo(26, weight: .semibold, relativeTo: .title))
                .foregroundStyle(KoppiColor.violet)
                .frame(minHeight: 44)
                .modifier(HintGlow(lit: hint == 3))
            }
            .simultaneousGesture(TapGesture().onEnded { touched = true })
        }
    }

    /// One word of the sentence at a time, so the line can wrap anywhere.
    @ViewBuilder
    private func word(_ text: String) -> some View {
        ForEach(text.split(separator: " ").map(String.init), id: \.self) { piece in
            Text(verbatim: piece)
                .font(.medeo(26, weight: .semibold, relativeTo: .title))
                .frame(minHeight: 44)
        }
    }

    private func value<Label: View>(
        index: Int, trailing: String?, action: @escaping () -> Void, @ViewBuilder label: () -> Label
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                label().underline(true, color: KoppiColor.violet)
            }
            .buttonStyle(.plain)
            .foregroundStyle(KoppiColor.violet)
            .modifier(HintGlow(lit: hint == index))
            if let trailing { Text(verbatim: trailing).foregroundStyle(KoppiColor.ink) }
        }
        .font(.medeo(26, weight: .semibold, relativeTo: .title))
        .frame(minHeight: 44)
    }

    private func openCard() {
        touched = true
        if let card = firstCard {
            editing = card
        } else {
            adding = Card(name: "", currencyCode: store.currencyCode, tint: .ocean, openingBalance: 0)
        }
    }

    private func openCalendar() {
        touched = true
        draft = payday ?? tomorrow
        choosing = true
    }

    // MARK: To spend

    private var toSpendCase: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("To spend").font(.medeo(15, weight: .semibold))
            Spacer(minLength: 0)
            if let preview {
                Amount(preview.amount, tidy: true)
                    .font(.medeo(56, weight: .semibold, relativeTo: .largeTitle))
                    .tracking(-1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .contentTransition(.numericText())
                Text(verbatim: String(localized: "left today") + " · " + String(localized: "\(preview.days) days to payday"))
                    .font(.medeo(15, relativeTo: .subheadline))
            } else {
                // A faded example, so the empty case shows what is coming. Yours replaces it.
                Amount(Money(minorUnits: 6200, currencyCode: store.currencyCode), tidy: true)
                    .font(.medeo(56, weight: .semibold, relativeTo: .largeTitle))
                    .tracking(-1)
                    .lineLimit(1)
                    .opacity(0.45)
                Text("Example. Yours appears when you pick a day.")
                    .font(.medeo(15, relativeTo: .subheadline))
            }
        }
        .foregroundStyle(Color.white)
        .padding(Space.xxl)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .leading)
        .background(KoppiColor.violet, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: KoppiColor.violet.opacity(0.24), radius: 24, y: 12)
        .animation(.smooth(duration: 0.3), value: preview?.amount)
        .accessibilityElement(children: .combine)
    }

    private var calendarSheet: some View {
        NavigationStack {
            DatePicker("Next payday", selection: $draft, in: tomorrow..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .tint(KoppiColor.violet)
                .padding(.horizontal, Space.l)
                .frame(maxHeight: .infinity, alignment: .top)
                .navigationTitle("Next payday")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { choosing = false }
                            .tint(KoppiColor.accent)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") {
                            payday = draft
                            choosing = false
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(KoppiColor.violet)
                    }
                }
        }
        .presentationDetents([.height(480)])
        .presentationDragIndicator(.visible)
    }

    private func readPlan() {
        payday = max(store.plan.end, tomorrow)
        rhythm = store.plan.rhythm ?? .monthly
    }

    private func start() {
        guard let payday else { return }
        store.adoptCardCurrency()
        store.updatePlan(payday: payday, rhythm: rhythm)
        done()
    }
}

/// A soft violet wash behind a word while the hint passes over it.
private struct HintGlow: ViewModifier {
    let lit: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Space.xs)
            .background(KoppiColor.violet.opacity(lit ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, -Space.xs)
    }
}

private struct Unfaded: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}


/// Lays words and tappable values out left to right and wraps like a paragraph.
private struct SentenceFlow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews)
        for (index, point) in result.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        let gap = Space.s - Space.xs / 2 // a word space
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + gap
            widest = max(widest, x - gap)
            rowHeight = max(rowHeight, size.height)
        }
        return (points, CGSize(width: widest, height: y + rowHeight))
    }
}

#if DEBUG
#Preview {
    SetupView {}
        .environment(MoneyStore.designDemo())
}
#endif

