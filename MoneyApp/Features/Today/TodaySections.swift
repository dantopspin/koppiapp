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
            .sensoryFeedback(.success, trigger: logged)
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
        [store.categoryName(payment.category), store.card(id: payment.cardID)?.name]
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

private struct SectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.medeo(17, weight: .bold, relativeTo: .headline))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct EmptyLine: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.medeo(15, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ListRow: View {
    let symbol: String
    let title: String
    let detail: String
    let amount: Money
    var prefix = ""
    let divided: Bool

    var body: some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 28)
            VStack(spacing: 0) {
                HStack(spacing: Space.m) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        Text(verbatim: detail)
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    Amount(amount, prefix: prefix)
                        .font(.medeo(17, weight: .medium))
                        .lineLimit(1)
                }
                .frame(minHeight: 52)
                if divided { Hairline(color: KoppiColor.rowLine) }
            }
        }
        .accessibilityElement(children: .combine)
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
        guard case .quickLogged(let payment) = change else { return change.actionName }
        return change.actionName.replacing(payment.amount.formatted(),
                                           with: payment.amount.shown(main: store.currencyCode))
    }
}
