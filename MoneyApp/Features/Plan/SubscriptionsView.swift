import SwiftUI

/// What renews, what it costs a month and a year, and which prices moved.
/// A subscription is a repeating bill, so nothing here is counted twice.
struct SubscriptionsView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var adding = false
    @State private var finding = false
    @State private var editing: Bill?
    @State private var stopping: Bill?

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    var body: some View {
        let model = store.subscriptionsModel
        let active = model.summary.active
        List {
            Group {
                if active.isEmpty {
                    EmptyLine("No subscriptions yet.")
                } else {
                    summary(model.summary)
                    SectionTitle("Upcoming renewals").padding(.top, Space.l)
                    ForEach(active) { row($0, change: model.priceChanges[$0.subscriptionIdentity],
                                          last: $0.id == active.last?.id) }
                }
                Button { finding = true } label: {
                    Text("Find subscriptions in my payments")
                        .font(.medeo(16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.tappable, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, Space.l)
                Text("These are recurring costs, not extra spending. Renewals are already in your bills and use the same reminders.")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .padding(.vertical, Space.l)
            }
            .listRowSeparator(.hidden)
            .listRowBackground(KoppiColor.background)
            .listRowInsets(EdgeInsets(top: 0, leading: Space.xl, bottom: 0, trailing: Space.xl))
        }
        .listStyle(.plain)
        .animation(.smooth(duration: 0.25), value: store.bills)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Subscriptions")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add subscription", systemImage: "plus") { adding = true }
                    .tint(KoppiColor.accent)
            }
        }
        .sheet(isPresented: $adding) { NewBillView(subscription: true) }
        .sheet(item: $editing) { NewBillView(editing: $0, subscription: true) }
        .sheet(isPresented: $finding) { FoundSubscriptionsView() }
    }

    private func summary(_ summary: SubscriptionSummary) -> some View {
        let count = AppLanguage.localized("\(summary.active.count) active")
        return VStack(alignment: .leading, spacing: Space.s) {
            Text(summary.isEstimate ? "Monthly cost, estimated" : "Monthly cost")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            if let monthly = summary.monthly, let annual = summary.annual {
                Amount(monthly)
                    .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                HStack(spacing: Space.xs) {
                    Amount(annual)
                    Text("a year · \(count)")
                }
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            } else {
                Text("Needs an exchange rate · \(count)").font(.medeo(17))
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ bill: Bill, change: SubscriptionPriceChange.Change?, last: Bool) -> some View {
        let date = bill.dueDate.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        let detail: String
        if let change {
            detail = AppLanguage.localized("\(date) · was \(hidden ? "••••" : change.previous.shown(main: store.currencyCode))")
        } else {
            detail = "\(date) · \(cadence(bill.repeats))"
        }
        let yearly = change.flatMap { $0.annualDifference(interval: bill.repeats) }
        return Button {
            editing = store.bills.first { $0.id == bill.id } ?? bill
        } label: {
            HStack(spacing: Space.m) {
                Image(systemName: bill.systemImage)
                    .font(.system(size: 18))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 28)
                VStack(spacing: 0) {
                    HStack(spacing: Space.m) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: bill.name).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                            Text(verbatim: detail)
                                .font(.medeo(13, relativeTo: .footnote))
                                .foregroundStyle(KoppiColor.secondary)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 0) {
                            Amount(bill.amount).font(.medeo(17, weight: .medium))
                            if let yearly {
                                HStack(spacing: Space.xs) {
                                    Amount(yearly, prefix: yearly.minorUnits > 0 ? "+" : "")
                                    Text("a year")
                                }
                                .font(.medeo(13, relativeTo: .footnote))
                                .foregroundStyle(KoppiColor.secondary)
                            }
                        }
                        .lineLimit(1)
                    }
                    .frame(minHeight: 60)
                    if !last { Hairline(color: KoppiColor.rowLine) }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .confirmationDialog("Stop this subscription?", isPresented: Binding(
            get: { stopping?.id == bill.id }, set: { if !$0 { stopping = nil } }
        ), titleVisibility: .visible) {
            Button("Stop \(bill.name)", role: .destructive) { _ = store.stopBillSeries(bill) }
        } message: {
            Text("Future renewals are removed. Paid and overdue ones stay.")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Stop") { stopping = bill }.tint(.red)
        }
    }
}

private func cadence(_ repeats: Bill.Repeat) -> String {
    switch repeats {
    case .weekly: AppLanguage.localized("weekly")
    case .everyTwoWeeks: AppLanguage.localized("every 2 weeks")
    case .monthly: AppLanguage.localized("monthly")
    case .everyThreeMonths: AppLanguage.localized("every 3 months")
    case .yearly: AppLanguage.localized("yearly")
    }
}

/// Repeating charges noticed in past payments. Nothing is added until saved.
private struct FoundSubscriptionsView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: RecurringSuggestions.Candidate?

    var body: some View {
        let found = RecurringSuggestions.candidates(payments: store.payments, bills: store.bills, today: store.now,
                                                    calendar: store.calendar, forSubscriptions: true)
        NavigationStack {
            List {
                Group {
                    if found.isEmpty {
                        EmptyLine("Nothing found. A charge has to repeat with the same note to be noticed.")
                            .padding(.top, Space.l)
                    }
                    ForEach(found) { item in
                        Button { chosen = item } label: {
                            ListRow(symbol: store.categorySymbol(item.category),
                                    title: item.name,
                                    detail: "\(cadence(item.repeats)) · seen \(item.evidenceCount) times",
                                    amount: item.amount,
                                    divided: item.id != found.last?.id)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(KoppiColor.background)
                .listRowInsets(EdgeInsets(top: 0, leading: Space.xl, bottom: 0, trailing: Space.xl))
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle("Found in payments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
            }
            .sheet(item: $chosen) { NewBillView(subscription: true, suggestion: $0) }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
    }
}
