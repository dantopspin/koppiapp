import Charts
import SwiftUI

/// Charts, from the approved board: spending by day, by category, and how the
/// cycle is going. Opens from History. Numbers come from `ChartsModel`.
struct ChartsView: View {
    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var interaction = ChartInteraction()
    @State private var pickedDay: Date?
    @State private var angle: Int?

    /// Biggest category first. Past six, the quieter card colours.
    private static let palette: [Color] = [
        KoppiColor.violet, Color(hex: 0x97C8F2), Color(hex: 0xAAD6A6), Color(hex: 0xF2D680),
        Color(hex: 0xF4BD98), Color(hex: 0xA8B0BD), Color(hex: 0x8C3B5E), Color(hex: 0x2F4F7F),
        Color(hex: 0x2F5D50), Color(hex: 0x6B4F45)
    ]
    private static let over = Color(hex: 0xFF6B61)
    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)

    var body: some View {
        let model = ChartsModel(store: store, offset: interaction.offset)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                periodBar(model)
                total(model)
                daily(model)
                categories(model)
                payday(model)
            }
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.xxl)
        }
        .scrollIndicators(.hidden)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
        .modifier(SoftScrollEdges())
        .navigationTitle("Charts")
        .navigationBarTitleDisplayMode(.large)
        .onChange(of: interaction.offset) {
            pickedDay = nil
            angle = nil
        }
        .onChange(of: model.categorySlices) { _, new in interaction.reconcile(slices: new) }
        .onChange(of: angle) { _, new in interaction.scrub(angle: new, in: model.categorySlices) }
        .haptic(.selection, trigger: interaction.selectedCategory)
    }

    // MARK: Period

    private func periodBar(_ model: ChartsModel) -> some View {
        let earliest = store.payments.map(\.date).min()
        return HStack(spacing: Space.xs) {
            Button("Earlier period", systemImage: "chevron.left") {
                interaction.earlier(before: model.interval.start, earliestPayment: earliest)
            }
            .disabled(!interaction.canGoEarlier(before: model.interval.start, earliestPayment: earliest))
            Text(verbatim: rangeLabel(model))
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .frame(minWidth: 96)
            Button("Later period", systemImage: "chevron.right") { interaction.later() }
                .disabled(interaction.offset >= 0)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .foregroundStyle(KoppiColor.accent)
        .font(.system(size: 17, weight: .semibold))
        .padding(.leading, -Space.m)
        .padding(.top, Space.s)
    }

    private func rangeLabel(_ model: ChartsModel) -> String {
        let last = model.calendar.date(byAdding: .day, value: -1, to: model.interval.end) ?? model.interval.end
        let sameMonth = model.calendar.isDate(model.interval.start, equalTo: last, toGranularity: .month)
        let end = sameMonth ? last.formatted(.dateTime.day()) : last.formatted(.dateTime.day().month(.abbreviated))
        return model.interval.start.formatted(.dateTime.month(.abbreviated).day()) + " – " + end
    }

    private func total(_ model: ChartsModel) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Amount(Money(minorUnits: model.totalSpent, currencyCode: store.currencyCode))
                    .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                Text("spent")
                    .font(.medeo(17, relativeTo: .body))
                    .foregroundStyle(KoppiColor.secondary)
            }
            if let change = model.comparisonChange {
                Text(verbatim: changeText(change, model))
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            }
        }
        .padding(.top, Space.l)
    }

    private func changeText(_ change: Double, _ model: ChartsModel) -> String {
        let percent = Int((abs(change) * 100).rounded())
        let before = String(localized: model.usesCalendarPeriods ? "last month" : "last cycle")
        if percent == 0 { return String(localized: "Same as") + " " + before + " " + String(localized: "by now") }
        let word = String(localized: change < 0 ? "less than" : "more than")
        return "\(percent)% \(word) \(before) " + String(localized: "by now")
    }

    // MARK: Daily

    private func money(_ minorUnits: Int) -> String {
        hidden ? "••••" : Money(minorUnits: minorUnits, currencyCode: store.currencyCode).shown(main: store.currencyCode)
    }

    /// The daily number while the cycle runs, otherwise the average.
    private func reference(_ model: ChartsModel) -> (label: String, value: Int)? {
        if model.isCurrentCycle, let daily = store.availableAllowance?.dailyAmount, daily > 0 {
            return (String(localized: "Daily number"), daily)
        }
        return model.dailyAverage > 0 ? (String(localized: "Daily average"), model.dailyAverage) : nil
    }

    private func daily(_ model: ChartsModel) -> some View {
        let days = model.dailyTotals
        let ref = reference(model)
        let picked = ChartInteraction.selectedTotal(pickedDay, in: days, calendar: model.calendar)
        let live = model.isCurrentCycle
        let overCount = live ? ref.map { r in days.filter { $0.total > r.value }.count } ?? 0 : 0
        let tomorrow = model.calendar.date(byAdding: .day, value: 1, to: model.calendar.startOfDay(for: model.now)) ?? model.now
        let upper = min(model.interval.end, tomorrow)
        let lastDay = model.calendar.date(byAdding: .day, value: -1, to: upper) ?? upper
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Daily spending").font(.medeo(17, weight: .semibold, relativeTo: .headline))
                Spacer(minLength: Space.s)
                if let picked {
                    let extra = live ? ref.map { picked.total > $0.value ? " · " + money(picked.total - $0.value) + " " + String(localized: "over") : "" } ?? "" : ""
                    Text(verbatim: picked.day.formatted(.dateTime.day().month(.abbreviated)) + " · " + money(picked.total) + extra)
                        .foregroundStyle(extra.isEmpty ? KoppiColor.accent : Color(hex: 0xC8102E))
                } else if live, ref != nil {
                    Text(overCount == 0 ? "No days over" : overCount == 1 ? "1 day over" : "\(overCount) days over")
                        .foregroundStyle(overCount == 0 ? KoppiColor.accent : Color(hex: 0xC8102E))
                }
            }
            .font(.medeo(13, weight: .semibold, relativeTo: .footnote))
            .frame(minHeight: 44)
            .padding(.top, Space.xxl)

            if days.isEmpty || upper <= model.interval.start {
                EmptyLine("No everyday spending in this period yet.")
            } else {
                if let ref {
                    Text(verbatim: ref.label + " " + money(ref.value) + ", " + String(localized: "dashed"))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                }
                Chart {
                    ForEach(days) { day in
                        BarMark(x: .value("Day", day.day, unit: .day), y: .value("Spent", day.total))
                            .cornerRadius(4)
                            .foregroundStyle(barColor(day, reference: live ? ref?.value : nil, picked: picked))
                    }
                    if let ref {
                        RuleMark(y: .value("Reference", ref.value))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                }
                .chartXSelection(value: $pickedDay)
                .chartXScale(domain: model.interval.start...model.interval.end)
                .chartYAxis(.hidden)
                .chartXAxis {
                    AxisMarks(values: [model.interval.start, lastDay]) { _ in
                        AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    }
                }
                .frame(height: 144)
                .padding(.top, Space.m)
                .overlay { if hidden { hiddenNote } }
            }
        }
    }

    private func barColor(_ day: ChartsModel.DayTotal, reference: Int?, picked: ChartsModel.DayTotal?) -> Color {
        let base = reference.map { day.total > $0 } == true ? Self.over : KoppiColor.violet
        return picked == nil || picked?.id == day.id ? base : base.opacity(0.35)
    }

    private var hiddenNote: some View {
        VStack(spacing: Space.xs) {
            Text("Charts are hidden").font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            Button("Show amounts") { hidden = false }
                .font(.medeo(15, relativeTo: .subheadline))
                .tint(KoppiColor.accent)
        }
        .padding(Space.l)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Categories

    private func color(_ slice: ChartsModel.Slice, in slices: [ChartsModel.Slice]) -> Color {
        let index = slices.firstIndex { $0.category == slice.category } ?? 0
        return Self.palette[index % Self.palette.count]
    }

    private func categories(_ model: ChartsModel) -> some View {
        let slices = model.categorySlices
        let selected = interaction.selectedCategory
        let shown = slices.first { $0.category == selected } ?? slices.first
        let circular = interaction.categoryMode == .circular
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("By category").font(.medeo(17, weight: .semibold, relativeTo: .headline))
                Spacer(minLength: Space.s)
                Picker("Chart type", selection: $interaction.categoryMode) {
                    Image(systemName: "chart.pie").accessibilityLabel(Text("Circular"))
                        .tag(ChartInteraction.CategoryMode.circular)
                    Image(systemName: "chart.bar.xaxis").accessibilityLabel(Text("Linear"))
                        .tag(ChartInteraction.CategoryMode.linear)
                }
                .pickerStyle(.segmented)
                .frame(width: 112)
            }
            .frame(minHeight: 44)
            .padding(.top, Space.xxl)

            if let shown {
                if circular {
                    Chart(slices) { slice in
                        SectorMark(angle: .value("Spent", slice.total), innerRadius: .ratio(0.72), angularInset: 1)
                            .foregroundStyle(color(slice, in: slices).opacity(selected == nil || selected == slice.category ? 1 : 0.33))
                    }
                    .chartLegend(.hidden)
                    .chartAngleSelection(value: $angle)
                    .frame(width: 200, height: 200)
                    .frame(maxWidth: .infinity)
                    .overlay { centre(shown, slices) }
                    .padding(.top, Space.l)
                    .padding(.bottom, Space.l)
                } else {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(verbatim: store.categoryName(shown.category))
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                        Text(verbatim: money(shown.total))
                            .font(.medeo(28, weight: .semibold, relativeTo: .title))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.s)
                    .padding(.bottom, Space.s)
                }
                let biggest = Double(slices.first?.total ?? 1)
                ForEach(slices) { slice in
                    legendRow(slice, slices, circular: circular, biggest: biggest, selected: selected == slice.category)
                }
            } else {
                EmptyLine("No spending in this period yet.")
            }
        }
    }

    private func centre(_ slice: ChartsModel.Slice, _ slices: [ChartsModel.Slice]) -> some View {
        VStack(spacing: 0) {
            Text(verbatim: store.categoryName(slice.category))
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Text(verbatim: money(slice.total))
                .font(.medeo(28, weight: .semibold, relativeTo: .title))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(verbatim: "\(Int((ChartsModel.categoryShare(slice, in: slices) * 100).rounded()))%")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .frame(width: 128, height: 128)
        .contentShape(Circle())
        .onTapGesture { interaction.resetSelection() }
        .accessibilityElement(children: .combine)
    }

    private func legendRow(_ slice: ChartsModel.Slice, _ slices: [ChartsModel.Slice],
                           circular: Bool, biggest: Double, selected: Bool) -> some View {
        let tint = color(slice, in: slices)
        return Button { interaction.toggle(slice.category, in: slices) } label: {
            VStack(spacing: Space.s) {
                HStack(spacing: Space.m) {
                    Circle().fill(tint).frame(width: 12, height: 12)
                    Text(verbatim: store.categoryName(slice.category))
                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    Spacer(minLength: Space.s)
                    Text(verbatim: "\(Int((ChartsModel.categoryShare(slice, in: slices) * 100).rounded()))%")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                    Text(verbatim: money(slice.total))
                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        .monospacedDigit()
                        .frame(minWidth: 72, alignment: .trailing)
                }
                if !circular {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(KoppiColor.tappable)
                            Capsule().fill(tint).frame(width: proxy.size.width * Double(slice.total) / biggest)
                        }
                    }
                    .frame(height: 8)
                }
            }
            .padding(Space.m)
            .background(selected ? KoppiColor.tappable : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Payday

    @ViewBuilder
    private func payday(_ model: ChartsModel) -> some View {
        if let use = model.utilization {
            let live = model.isCurrentCycle
            let pace = live ? model.paceRemaining : nil
            let left = pace ?? use.remaining
            let isOver = pace.map { $0 < 0 } ?? (use.overBy > 0)
            let heading = live ? LocalizedStringKey("Till payday") : LocalizedStringKey("How it ended")
            VStack(alignment: .leading, spacing: 0) {
                Text(heading).font(.medeo(17, weight: .semibold, relativeTo: .headline))
                    .frame(minHeight: 44)
                    .padding(.top, Space.xxl)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: isOver
                         ? String(localized: "Over by") + " " + money(abs(pace ?? use.overBy))
                         : money(left) + " " + (live ? AppLanguage.localized("left") : AppLanguage.localized("left over")))
                        .font(.medeo(28, weight: .semibold, relativeTo: .title))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                    Text(live ? (pace != nil ? "on payday, at your usual pace" : "free right now") : "at the end of that cycle")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                    cycleBar(use)
                        .padding(.top, Space.l)
                    HStack(alignment: .top) {
                        legend("Spent", use.spent, tint: KoppiColor.violet, alignment: .leading)
                        Spacer(minLength: Space.s)
                        legend("Reserved", use.reserved, tint: Color(hex: 0xC9C2FF), alignment: .center)
                        Spacer(minLength: Space.s)
                        legend(live ? "Free now" : "Unspent", use.remaining,
                               tint: Color(light: 0xD9D9DE, dark: 0x3A3A3C), alignment: .trailing)
                    }
                    .padding(.top, Space.s)
                }
                .padding(Space.l)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private func cycleBar(_ use: ChartsModel.CycleUtilization) -> some View {
        let parts = [Double(use.spent), Double(use.reserved), Double(use.remaining)]
        let sum = max(1, parts.reduce(0, +))
        let tints: [Color] = [KoppiColor.violet, Color(hex: 0xC9C2FF), Color(light: 0xD9D9DE, dark: 0x3A3A3C)]
        return GeometryReader { proxy in
            HStack(spacing: 2) {
                ForEach(parts.indices, id: \.self) { index in
                    if parts[index] > 0 {
                        Rectangle().fill(tints[index])
                            .frame(width: max(0, (proxy.size.width - 4) * parts[index] / sum))
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func legend(_ title: LocalizedStringKey, _ minorUnits: Int, tint: Color,
                        alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            HStack(spacing: Space.xs) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(title).font(.medeo(13, relativeTo: .footnote)).foregroundStyle(KoppiColor.secondary)
            }
            Text(verbatim: money(minorUnits))
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .monospacedDigit()
        }
    }
}

#if DEBUG
#Preview {
    NavigationStack { ChartsView() }
        .environment(MoneyStore.designDemo())
}
#endif
