import SwiftUI

/// Payments the app caught, waiting to be kept. Half height first, full on a swipe.
struct CheckListView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var detent = PresentationDetent.medium
    @State private var picked: Set<UUID> = []
    @State private var open: UUID?
    /// The card chosen for an item that didn't say which one paid.
    @State private var chosenCard: [UUID: Card.ID] = [:]
    @State private var fixing: CheckItem?
    @State private var choosing: CheckItem?
    @State private var problem = false
    @State private var kept = 0

    private static let grey = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
    private static let button = Color(light: 0xFFFFFF, dark: 0x2C2C2E)
    private static let red = Color(light: 0xC8102E, dark: 0xFF6961)

    var body: some View {
        let groups = store.checkReviewGroups
        let ready = groups.ready
        let review = groups.accountReview + groups.individualReview
        let chosen = ready.filter { picked.contains($0.id) }
        let large = detent == .large

        NavigationStack {
            Group {
                if store.checkItems.isEmpty {
                    empty
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.s) {
                            if large {
                                Text("Nothing counts until you keep it.")
                                    .font(.medeo(15, relativeTo: .subheadline))
                                    .foregroundStyle(KoppiColor.secondary)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Button { detent = .large } label: {
                                    Text(verbatim: summary(ready: ready.count, review: review.count))
                                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                                        .foregroundStyle(KoppiColor.accent)
                                        .frame(maxWidth: .infinity, minHeight: 24)
                                }
                                .buttonStyle(.plain)
                            }
                            if large, !ready.isEmpty { heading("Ready to keep") }
                            ForEach(ready) { readyRow($0) }
                            if !review.isEmpty { heading("Needs a look") }
                            ForEach(review) { reviewCard($0) }
                        }
                        .padding(.horizontal, Space.xl)
                        .padding(.bottom, Space.l)
                    }
                    .safeAreaInset(edge: .bottom) {
                        if !ready.isEmpty { keepButton(ready: ready, chosen: chosen) }
                    }
                }
            }
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle("Check list")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(KoppiColor.background)
        .haptic(.success, trigger: kept)
        .sheet(item: $fixing) { item in
            AddPaymentView(fixing: item, currencyCode: store.currencyCode)
        }
        .confirmationDialog("Which one is it?", isPresented: Binding(
            get: { choosing != nil }, set: { if !$0 { choosing = nil } }
        ), titleVisibility: .visible, presenting: choosing) { item in
            ForEach(store.recordedCaptureCandidates(item)) { payment in
                Button(store.displayTitle(for: payment) + " · " + payment.date.formatted(.dateTime.day().month(.abbreviated))) {
                    match(item, payment)
                }
            }
        }
        .alert("Couldn't keep it", isPresented: $problem) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Tap the payment to fix it, then save.")
        }
    }

    // MARK: Pieces

    private func summary(ready: Int, review: Int) -> String {
        var parts: [String] = []
        if ready > 0 { parts.append("\(ready) ready") }
        if review > 0 { parts.append(review == 1 ? "1 needs a look" : "\(review) need a look") }
        return parts.joined(separator: " · ")
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.medeo(17, weight: .semibold, relativeTo: .headline))
            .padding(.top, Space.l)
    }

    private func line(_ item: CheckItem, detail: String) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: item.source.systemImage)
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 24)
                .accessibilityLabel(Text(item.source.title))
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: item.merchant.isEmpty ? store.categoryName(item.suggestedCategory) : item.merchant)
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            Amount(item.amount)
                .font(.medeo(17, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
        }
        .contentShape(Rectangle())
    }

    private func detail(_ item: CheckItem, card: Bool = true) -> String {
        var parts = [store.categoryName(item.suggestedCategory)]
        if card, let name = store.card(id: item.suggestedCardID)?.name {
            parts.append(name)
        } else {
            parts.append(String(localized: item.source.title))
        }
        return parts.joined(separator: " · ")
    }

    private func readyRow(_ item: CheckItem) -> some View {
        let on = picked.contains(item.id)
        return VStack(spacing: 0) {
            HStack(spacing: Space.xs) {
                Button {
                    if on { picked.remove(item.id) } else { picked.insert(item.id) }
                } label: {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24))
                        .foregroundStyle(on ? KoppiColor.accent : KoppiColor.secondary)
                        .frame(width: 44, height: 64)
                }
                .accessibilityLabel(Text("Select \(item.merchant)"))
                .accessibilityAddTraits(on ? .isSelected : [])
                Button {
                    withAnimation(.smooth(duration: 0.2)) { open = open == item.id ? nil : item.id }
                } label: {
                    line(item, detail: detail(item)).frame(minHeight: 64)
                }
            }
            .buttonStyle(.plain)
            .padding(.leading, Space.s)
            .padding(.trailing, Space.l)
            if open == item.id {
                HStack(spacing: Space.s) {
                    pill("Fix it") { fixing = item }
                    pill("Not mine", text: Self.red) { discard(item) }
                }
                .padding([.horizontal, .bottom], Space.m)
            }
        }
        .background(Self.grey, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func reviewCard(_ item: CheckItem) -> some View {
        let needsCard = store.captureRequiresAccountReview(item)
        let copy = !needsCard && store.mayAlreadyBeRecorded(item)
        // The likely card first, then the ones in the daily number, so they show without scrolling.
        let eligible = store.activeCards.filter { $0.currencyCode == item.amount.currencyCode }
        let rank = { (card: Card) in card.id == item.suggestedCardID ? 0 : card.isSpendable ? 1 : 2 }
        let cards = eligible.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)

        return VStack(alignment: .leading, spacing: Space.m) {
            Text(needsCard ? "Which card?" : copy ? "Maybe a copy" : "Check it")
                .font(.medeo(11, weight: .bold, relativeTo: .caption2))
                .foregroundStyle(Color(light: 0x111518, dark: 0x111518))
                .padding(.horizontal, Space.s)
                .padding(.vertical, Space.xs)
                .background(Color(light: 0xF2D680, dark: 0xF2D680), in: Capsule())
            Button { fixing = item } label: {
                line(item, detail: needsCard
                     ? detail(item, card: false)
                     : detail(item) + " · " + String(localized: item.source.title))
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Fix it"))
            if needsCard {
                ScrollView(.horizontal) {
                    HStack(spacing: Space.s) {
                        ForEach(cards) { card in
                            let on = chosenCard[item.id] == card.id
                            Button { chosenCard[item.id] = card.id } label: {
                                Text(verbatim: card.name)
                                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                                    .padding(.horizontal, Space.l)
                                    .frame(minWidth: 120, minHeight: 44)
                                    .background(Self.button, in: Capsule())
                                    .overlay { if on { Capsule().strokeBorder(KoppiColor.ink, lineWidth: 2) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            HStack(spacing: Space.s) {
                pill("Keep", text: .white, fill: KoppiColor.violet) { keep(item, needsCard: needsCard) }
                    .disabled(needsCard && chosenCard[item.id] == nil)
                if copy {
                    pill("Already recorded") { alreadyRecorded(item) }
                } else {
                    pill("Not mine", text: Self.red) { discard(item) }
                }
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.m)
        .padding(.bottom, Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.grey, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func pill(_ title: LocalizedStringKey, text: Color = KoppiColor.ink, fill: Color = CheckListView.button,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(text)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func keepButton(ready: [CheckItem], chosen: [CheckItem]) -> some View {
        let title = !chosen.isEmpty ? "Keep \(chosen.count)"
            : ready.count > 1 ? "Keep all \(ready.count)" : "Keep 1"
        return Button { keepBatch(chosen) } label: {
            Text(verbatim: title)
                .font(.medeo(16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(KoppiColor.violet, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.l)
        .padding(.bottom, Space.s)
        .background {
            LinearGradient(stops: [.init(color: KoppiColor.background.opacity(0), location: 0),
                                   .init(color: KoppiColor.background, location: 0.3)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
    }

    private var empty: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "checkmark")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(KoppiColor.violet, in: Circle())
            Text("All caught up").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            Text("Captured payments wait here for you.")
                .font(.medeo(15, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    /// The ticked ones, or everything ready when nothing is ticked.
    private func keepBatch(_ chosen: [CheckItem]) {
        var failed = false
        if chosen.isEmpty {
            failed = store.confirmAll().failed
        } else {
            for item in chosen where !store.confirm(item) { failed = true }
        }
        picked = []
        open = nil
        if failed { problem = true } else { kept += 1 }
    }

    private func keep(_ item: CheckItem, needsCard: Bool) {
        let done: Bool
        if needsCard {
            guard let card = chosenCard[item.id] else { return }
            done = store.confirm(item, on: card)
        } else {
            done = store.confirm(item)
        }
        if done { kept += 1 } else { problem = true }
    }

    private func alreadyRecorded(_ item: CheckItem) {
        let candidates = store.recordedCaptureCandidates(item)
        switch candidates.count {
        case 0: discard(item)
        case 1: match(item, candidates[0])
        default: choosing = item
        }
    }

    private func match(_ item: CheckItem, _ payment: Payment) {
        if !store.resolveRecordedCapture(item, matching: payment, generation: store.ledgerGeneration) {
            problem = true
        }
    }

    private func discard(_ item: CheckItem) {
        picked.remove(item.id)
        if !store.reject(item) { problem = true }
    }
}
