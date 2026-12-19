import SwiftUI
import Charts

/// Optional Plan presentation for the existing reliable CycleUtilization.
/// Colors come from the destination design system; no new palette. The root
/// must pass its privacy-eye state and omit this view for tracking/uncertain
/// periods. Geometry uses ratios only; all visible money stays integer-based.
@MainActor
struct BudgetAllocationBar: View {
    let utilization: ChartsModel.CycleUtilization?
    let limit: Int?
    let currencyCode: String
    let amountsVisible: Bool
    let spentColor: Color
    let reservedColor: Color
    let availableColor: Color
    @Environment(\.locale) private var locale

    var body: some View {
        if amountsVisible, let limit, let utilization,
           let segments = BudgetAllocationSegments(limit: limit, spent: utilization.spent, reserved: utilization.reserved) {
            let spentEnd = Double(segments.spent) / Double(limit)
            let reservedEnd = Double(segments.spent + segments.reserved) / Double(limit)
            VStack(alignment: .leading, spacing: 8) {
                Chart {
                    if segments.spent > 0 {
                        BarMark(xStart: .value("Start", 0.0), xEnd: .value("End", spentEnd),
                                y: .value("Allocation", "Budget"), height: .fixed(12))
                            .foregroundStyle(spentColor)
                    }
                    if segments.reserved > 0 {
                        BarMark(xStart: .value("Start", spentEnd), xEnd: .value("End", reservedEnd),
                                y: .value("Allocation", "Budget"), height: .fixed(12))
                            .foregroundStyle(reservedColor)
                    }
                    if segments.available > 0 {
                        BarMark(xStart: .value("Start", reservedEnd), xEnd: .value("End", 1.0),
                                y: .value("Allocation", "Budget"), height: .fixed(12))
                            .foregroundStyle(availableColor)
                    }
                }
                .chartXScale(domain: 0.0...1.0)
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
                .frame(height: 16)
                .accessibilityHidden(true) // Exact labelled figures below are the accessible equivalent.

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        metric("Spent", units: utilization.spent, color: spentColor)
                        Spacer(minLength: 0)
                        metric("Reserved", units: utilization.reserved, color: reservedColor)
                        Spacer(minLength: 0)
                        metric("Available", units: segments.available, color: availableColor)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        metric("Spent", units: utilization.spent, color: spentColor)
                        metric("Reserved", units: utilization.reserved, color: reservedColor)
                        metric("Available", units: segments.available, color: availableColor)
                    }
                }
                if segments.overBy > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Over budget", tableName: "BudgetAllocation")
                            .font(.caption)
                        Text(Money(minorUnits: segments.overBy, currencyCode: currencyCode).formatted(locale: locale))
                            .monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func metric(_ title: String.LocalizationValue, units: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(String(localized: title, table: "BudgetAllocation", locale: locale))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(Money(minorUnits: units, currencyCode: currencyCode).formatted(locale: locale))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
