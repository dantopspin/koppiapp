import SwiftUI

struct QuickLogSection: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.quickLogCard") private var storedCard = ""
    @State private var logged = 0

    var body: some View {
        if let target = store.quickLogTarget(storedID: storedCard) {
            let items = store.quickLogItems(currencyCode: target.currencyCode)
            VStack(spacing: Space.m) {
                HStack {
                    SectionTitle("Quick log")
                    Menu {
                        Picker("Account", selection: Binding(get: { target.id.uuidString },
                                                             set: { storedCard = $0 })) {
                            ForEach(store.quickLogCards) { card in
                                Text(verbatim: card.name).tag(card.id.uuidString)
                            }
                        }
                    } label: {
                        HStack(spacing: Space.xs) {
                            Text(verbatim: target.name)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(KoppiColor.accent)
                    }
                }
                .frame(height: 32)
                if items.isEmpty {
                    EmptyLine("Payments you repeat show up here.")
                } else {
                    HStack(spacing: Space.s) {
                        ForEach(items) { item in
                            tile(item, to: target)
                        }
                    }
                }
            }
            .haptic(.success, trigger: logged)
        }
    }

    private func tile(_ item: QuickLogItem, to card: Card) -> some View {
        Button {
            if store.quickLog(item.template, to: card.id) { logged += 1 }
        } label: {
            VStack(alignment: .leading, spacing: Space.s) {
                Image(systemName: store.categorySymbol(item.template.category))
                    .font(.system(size: 18))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(height: 20)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: store.displayTitle(for: item.template))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                    Amount(item.template.amount)
                        .font(.medeo(17, weight: .semibold))
                        .minimumScaleFactor(0.5)
                }
                .lineLimit(1)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(KoppiColor.tappable, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct TodayPaymentsSection: View {
    let showHistory: () -> Void
    @Environment(MoneyStore.self) private var store

    var body: some View {
        let payments = Array(store.todaysPayments(for: .all).prefix(3))
        VStack(spacing: Space.s) {
            HStack {
                SectionTitle("Today’s payments")
                Button("History", action: showHistory)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(KoppiColor.accent)
                    .buttonStyle(.plain)
            }
            .frame(height: 32)
            if payments.isEmpty {
                EmptyLine("Nothing spent yet today.")
            } else {
                VStack(spacing: 0) {
                    ForEach(payments) { payment in
                        ListRow(symbol: store.categorySymbol(payment.category),
                                title: store.displayTitle(for: payment),
                                detail: detail(payment),
                                amount: payment.amount,
                                prefix: payment.kind == .moneyOut ? "−" : "",
                                divided: payment.id != payments.last?.id)
                    }
                }
            }
        }
    }

    private func detail(_ payment: Payment) -> String {
        let category = store.categoryName(payment.category)
        return [category == store.displayTitle(for: payment) ? nil : category, store.card(id: payment.cardID)?.name]
            .compactMap(\.self)
            .joined(separator: " · ")
    }
}

struct DueBillsSection: View {
    @Environment(MoneyStore.self) private var store

    var body: some View {
        let end = store.calendar.date(byAdding: .day, value: 8, to: store.startOfToday) ?? store.now
        let bills = store.bills.filter { !$0.isPaid && $0.dueDate < end }.sorted { $0.dueDate < $1.dueDate }
        VStack(spacing: Space.s) {
            HStack {
                SectionTitle("Due bills")
                Text("Next 7 days")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
            }
            .frame(height: 32)
            if bills.isEmpty {
                EmptyLine("No bills due this week.")
            } else {
                VStack(spacing: 0) {
                    ForEach(bills) { bill in
                        ListRow(symbol: bill.systemImage,
                                title: bill.name,
                                detail: bill.dueDate.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)),
                                amount: bill.amount,
                                divided: bill.id != bills.last?.id)
                    }
                }
            }
        }
    }
}

/// A quick log is one tap, so it needs one tap to take back.
struct UndoBanner: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false

    var body: some View {
        if let change = store.lastChange {
            HStack {
                Text(verbatim: text(change))
                    .font(.medeo(15, weight: .medium, relativeTo: .subheadline))
                    .lineLimit(1)
                Spacer()
                Button("Undo") { store.undoLastChange() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(KoppiColor.accent)
            }
            .padding(.horizontal, Space.l)
            .frame(minHeight: 48)
            .background(.regularMaterial, in: Capsule())
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.s)
        }
    }

    private func text(_ change: UndoableChange) -> String {
        if hidden { return change.maskedFeedback(locale: .current) }
        // Past tense: it has already happened, and Undo takes it back.
        let title = change.payment.displayTitle
        return switch change {
        // Marking a bill paid records its payment; say what was done, not how.
        case .saved(let payment) where payment.billID != nil: AppLanguage.localized("Paid \(title)")
        case .saved(let payment): goalMove(payment) ?? AppLanguage.localized("Saved \(title)")
        case .quickLogged(let payment):
            AppLanguage.localized("Logged \(title)") + " " + payment.amount.shown(main: store.currencyCode)
        case .savedBatch(let payments, _): AppLanguage.localized("Saved \(payments.count) payments")
        case .deleted: AppLanguage.localized("Deleted \(title)")
        }
    }

    /// A transfer in or out of a goal's account says which way it went.
    private func goalMove(_ payment: Payment) -> String? {
        guard payment.kind == .move else { return nil }
        if let goal = store.savingsGoals.first(where: { $0.cardID == payment.destinationCardID }) {
            return AppLanguage.localized("Added to \(goal.name)")
        }
        if let goal = store.savingsGoals.first(where: { $0.cardID == payment.cardID }) {
            return AppLanguage.localized("Withdrawn from \(goal.name)")
        }
        return nil
    }
}
