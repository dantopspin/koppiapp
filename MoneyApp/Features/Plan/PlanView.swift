import SwiftUI

struct PlanView: View {
    @Environment(MoneyStore.self) private var store
    @State private var asking = false
    /// What was asked about, carried to Add payment once that sheet has closed.
    @State private var toAdd: Asked?
    @State private var adding: Asked?

    private struct Asked: Identifiable {
        let id = UUID()
        let amount: Money
    }
    @State private var page: String?
    @State private var addingBill = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    payday
                    SectionDivider(height: Space.xxxl)
                    bills
                    SectionDivider(height: Space.xxxl)
                    tools
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.l)
                .padding(.bottom, Space.xxl)
            }
            .scrollIndicators(.hidden)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .modifier(SoftScrollEdges())
            .overlay { TopFade() }
            .navigationTitle("Plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                ScreenTitle("Plan")
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { asking = true } label: {
                        // A dollar in a dashed ring: money not spent yet.
                        ZStack {
                            Image(systemName: "circle.dashed").font(.system(size: 21, weight: .medium))
                            Image(systemName: "dollarsign").font(.system(size: 11, weight: .bold))
                        }
                    }
                    .tint(KoppiColor.accent)
                    .accessibilityLabel(Text("What if I spend"))
                    Button("Configure your plan", systemImage: "slider.horizontal.3") { page = "Your plan" }
                        .tint(KoppiColor.accent)
                }
            }
            .navigationDestination(item: $page) { title in
                switch title {
                case "Bills": BillsView()
                case "Your plan": YourPlanView()
                case "Savings goals": SavingsGoalsView()
                case "Net worth": NetWorthView(showDebts: { self.page = "Debts" })
                case "Recurring income": RecurringIncomeView()
                case "Debts": DebtsView()
                case "Subscriptions": SubscriptionsView()
                case "Category limits": CategoryLimitsView()
                default: NotBuiltYet(title: title)
                }
            }
            .safeAreaInset(edge: .bottom) { UndoBanner() }
            .sheet(isPresented: $addingBill) { NewBillView() }
            .sheet(isPresented: $asking, onDismiss: { adding = toAdd; toAdd = nil }) {
                WhatIfView { toAdd = Asked(amount: $0); asking = false }
            }
            .sheet(item: $adding) { AddPaymentView(amount: $0.amount) }
        }
    }

    // MARK: Next payday

    private var payday: some View {
        // What is left to live on until payday, once bills and set-aside are out.
        let left = max(0, store.maxSetAside - (store.plan.setAside ?? 0))
        // Zero would read as "nothing spare, but fine" when the bills aren't covered.
        let short = max(0, -store.uncommitted)
        return VStack(alignment: .leading, spacing: Space.m) {
            HStack {
                Text("Next payday").font(.medeo(17, weight: .semibold))
                Spacer()
                if store.hasActivatedBudget {
                    Text(verbatim: store.plan.end.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                        .font(.medeo(13, relativeTo: .footnote))
                }
            }
            .frame(minHeight: 20)
            if store.hasActivatedBudget {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Amount(Money(minorUnits: short > 0 ? short : left, currencyCode: store.currencyCode))
                        .font(.medeo(64, weight: .semibold, relativeTo: .largeTitle))
                        .tracking(-1)
                        .shadow(color: Color(hex: 0x1E1464).opacity(0.35), radius: 0, y: 1.5)
                        .contentTransition(.numericText())
                    if short > 0 {
                        Text("short").font(.medeo(17))
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .frame(height: 64)
                HStack {
                    Text(short > 0 ? LocalizedStringKey("Bills at risk") : "After bills and set-aside")
                    Spacer()
                    Text(verbatim: "\(store.daysUntilPayday) days to payday")
                }
                .font(.medeo(13, relativeTo: .footnote))
            } else {
                Text("Set up a budget to see your payday.")
                    .font(.medeo(17))
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.xl)
        .padding(.bottom, Space.xxl)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        .foregroundStyle(.white)
        .background { CaseBackground() }
    }

    // MARK: Bills

    private var bills: some View {
        let due = store.billsDueBeforePayday
        let shown = Array(due.prefix(3))
        return VStack(spacing: Space.s) {
            HStack {
                SectionTitle("Bills before payday")
                Button("View all") { page = "Bills" }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(KoppiColor.accent)
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("View all bills"))
            }
            .frame(height: 32)
            if store.bills.isEmpty {
                Button("Add your first bill") { addingBill = true }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .buttonStyle(.plain)
            } else if shown.isEmpty {
                EmptyLine("No bills before payday.")
            } else {
                VStack(spacing: 0) {
                    ForEach(shown) { bill in
                        Button { page = "Bills" } label: {
                            ListRow(symbol: bill.systemImage,
                                    title: bill.name,
                                    detail: bill.dueDate.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)),
                                    amount: bill.amount,
                                    divided: bill.id != shown.last?.id)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Planning tools

    private var tools: some View {
        let summary = store.planHubSummary
        return VStack(spacing: Space.s) {
            SectionTitle("Planning tools").frame(height: 32)
            VStack(spacing: 0) {
                tool("Net worth", "chart.bar") {
                    Amount(Money(minorUnits: summary.worth.total, currencyCode: store.currencyCode))
                }
                tool("Savings goals", "target") { Text(verbatim: "\(summary.activeGoals) active") }
                tool("Subscriptions", "arrow.triangle.2.circlepath") { Text(verbatim: "\(summary.subscriptions.active.count) active") }
                tool("Recurring income", "arrow.down.to.line") { Text(verbatim: "\(summary.recurringCount)") }
                tool("Debts", "arrow.left.arrow.right") { Text(verbatim: "\(summary.openDebts) open") }
                tool("Category limits", "gauge.with.needle", divided: false) { Text(verbatim: "\(summary.limitCount) set") }
            }
        }
    }

    private func tool<Value: View>(_ title: String, _ symbol: String, divided: Bool = true,
                                   @ViewBuilder value: () -> Value) -> some View {
        Button { page = title } label: {
            HStack(spacing: Space.m) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 28)
                VStack(spacing: 0) {
                    HStack(spacing: Space.s) {
                        Text(verbatim: title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        Spacer(minLength: Space.s)
                        value()
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    }
                    .frame(minHeight: 52)
                    if divided { Hairline(color: KoppiColor.rowLine) }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
