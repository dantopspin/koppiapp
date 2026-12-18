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
    /// The last answer, while it can still be taken back.
    @State private var answer: Answer?
    @State private var beforeFix: (snapshot: MoneySnapshot, item: CheckItem)?

    private struct Answer {
        let id = UUID()
        let text: String
        let before: MoneySnapshot
        let after: MoneySnapshot
    }

    private static let grey = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
    private static let button = Color(light: 0xFFFFFF, dark: 0x2C2C2E)
    private static let red = Color(light: 0xC8102E, dark: 0xFF6961)

    /// Leaving rows are gone before the others move; returning ones appear once there is room.
    private static var fade: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.15).delay(0.2)),
                    removal: .opacity.animation(.easeOut(duration: 0.1)))
    }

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
                            if large, !ready.isEmpty { heading("Ready to keep").geometryGroup().transition(Self.fade) }
                            ForEach(ready) { readyRow($0).geometryGroup().transition(Self.fade) }
                            if !review.isEmpty { heading("Needs a look").geometryGroup().transition(Self.fade) }
                            ForEach(review) { reviewCard($0).geometryGroup().transition(Self.fade) }
                        }
                        .padding(.horizontal, Space.xl)
                        .padding(.bottom, Space.l)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if let answer { undoBanner(answer) }
                    if !ready.isEmpty { keepButton(ready: ready, chosen: chosen) }
                }
                .background {
                    if answer != nil || !ready.isEmpty {
                        LinearGradient(stops: [.init(color: KoppiColor.background.opacity(0), location: 0),
                                               .init(color: KoppiColor.background, location: 0.2)],
                                       startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea()
                    }
                }
            }
            .task(id: answer?.id) {
                guard answer != nil else { return }
                try? await Task.sleep(for: .seconds(6))
                if !Task.isCancelled { withAnimation(.smooth(duration: 0.25)) { answer = nil } }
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
        .sheet(item: $fixing, onDismiss: afterFix) { item in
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
        .alert("That didn't work", isPresented: $problem) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Nothing was lost. Try fixing the payment instead.")
        }
    }

    // MARK: Pieces

    private func summary(ready: Int, review: Int) -> String {
        var parts: [String] = []
        if ready > 0 { parts.append(AppLanguage.localized("\(ready) ready")) }
        if review > 0 { parts.append(review == 1 ? AppLanguage.localized("1 needs a look") : AppLanguage.localized("\(review) need a look")) }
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
                    pill("Fix it") { fix(item) }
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
            Button { fix(item) } label: {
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
        let title = !chosen.isEmpty ? AppLanguage.localized("Keep \(chosen.count)")
            : ready.count > 1 ? AppLanguage.localized("Keep all \(ready.count)") : AppLanguage.localized("Keep 1")
        return Button { keepBatch(chosen) } label: {
            Text(verbatim: title)
                .font(.medeo(16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(KoppiColor.violet, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.xl)
        .padding(.top, answer == nil ? Space.l : 0)
        .padding(.bottom, Space.s)
    }

    private func undoBanner(_ answer: Answer) -> some View {
        HStack {
            Text(verbatim: answer.text)
                .font(.medeo(15, weight: .medium, relativeTo: .subheadline))
                .lineLimit(1)
            Spacer()
            Button("Undo") { undo(answer) }
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.accent)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, Space.l)
        .frame(minHeight: 48)
        .background(Color(light: 0xF2F2F7, dark: 0x2C2C2E), in: Capsule())
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.l)
        .padding(.bottom, Space.s)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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
        let before = store.snapshot
        var failed = false
        withAnimation(.smooth(duration: 0.25)) {
            if chosen.isEmpty {
                failed = store.confirmAll().failed
            } else {
                for item in chosen where !store.confirm(item) { failed = true }
            }
            picked = []
            open = nil
            let gone = before.checkItems.filter { item in !store.checkItems.contains { $0.id == item.id } }
            if let first = gone.first {
                offerUndo(gone.count == 1 ? "Kept \(name(first))" : "Kept \(gone.count) payments", from: before)
            }
        }
        if failed { problem = true } else { kept += 1 }
    }

    private func keep(_ item: CheckItem, needsCard: Bool) {
        let card = chosenCard[item.id]
        if needsCard && card == nil { return }
        answerItem("Kept \(name(item))") {
            if needsCard, let card { return store.confirm(item, on: card) }
            return store.confirm(item)
        }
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
        answerItem("Matched \(name(item))", haptic: false) {
            store.resolveRecordedCapture(item, matching: payment, generation: store.ledgerGeneration)
        }
    }

    private func discard(_ item: CheckItem) {
        picked.remove(item.id)
        answerItem("Removed \(name(item))", haptic: false) { store.reject(item) }
    }

    private func answerItem(_ text: String, haptic: Bool = true, _ action: () -> Bool) {
        let before = store.snapshot
        var done = false
        withAnimation(.smooth(duration: 0.25)) {
            done = action()
            if done { offerUndo(text, from: before) }
        }
        if !done { problem = true } else if haptic { kept += 1 }
    }

    private func offerUndo(_ text: String, from before: MoneySnapshot) {
        answer = Answer(text: text, before: before, after: store.snapshot)
    }

    private func undo(_ last: Answer) {
        var done = false
        withAnimation(.smooth(duration: 0.25)) {
            done = store.undoCheckAnswer(last.before, ifStill: last.after)
            answer = nil
        }
        if !done { problem = true }
    }

    private func name(_ item: CheckItem) -> String {
        item.merchant.isEmpty ? store.categoryName(item.suggestedCategory) : item.merchant
    }

    private func fix(_ item: CheckItem) {
        beforeFix = (store.snapshot, item)
        fixing = item
    }

    /// Saving or deleting inside "Fix it" gets the same Undo as answering here.
    private func afterFix() {
        guard let started = beforeFix else { return }
        let (before, item) = (started.snapshot, started.item)
        beforeFix = nil
        guard !store.checkItems.contains(where: { $0.id == item.id }) else { return }
        let saved = store.payments.contains { $0.id == item.id }
        // One Undo, here: Today's own would remove the payment without bringing the item back.
        store.clearUndo()
        withAnimation(.smooth(duration: 0.25)) {
            offerUndo(saved ? "Kept \(name(item))" : "Removed \(name(item))", from: before)
        }
    }
}
