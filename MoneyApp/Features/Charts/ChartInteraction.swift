import Foundation

/// Renderer-independent interaction state. The new UI owns its layout, gestures,
/// visual feedback and animation timing; this type owns only selection semantics.
@MainActor
struct ChartInteraction {
    enum CategoryMode: String, CaseIterable {
        case circular, linear
    }

    private(set) var offset = 0
    private(set) var customRange: HistoryDateRange?
    var categoryMode: CategoryMode
    private(set) var selectedCategory: SpendCategory?

    init(customRange: HistoryDateRange? = nil, categoryMode: CategoryMode = .circular) {
        self.customRange = customRange
        self.categoryMode = categoryMode
    }

    func canGoEarlier(before start: Date, earliestPayment: Date?) -> Bool {
        customRange == nil && offset > Int.min && (earliestPayment.map { $0 < start } ?? false)
    }

    @discardableResult
    mutating func earlier(before start: Date, earliestPayment: Date?) -> Bool {
        guard canGoEarlier(before: start, earliestPayment: earliestPayment) else { return false }
        offset -= 1
        selectedCategory = nil
        return true
    }

    @discardableResult
    mutating func later() -> Bool {
        guard customRange == nil, offset < 0 else { return false }
        offset += 1
        selectedCategory = nil
        return true
    }

    mutating func setRange(_ range: HistoryDateRange?) {
        customRange = range
        offset = 0
        selectedCategory = nil
    }

    /// Call when the interval or currency changes.
    mutating func resetSelection() { selectedCategory = nil }

    mutating func reconcile(slices: [ChartsModel.Slice]) {
        selectedCategory = ChartsModel.validSelection(selectedCategory, in: slices)
    }

    mutating func toggle(_ category: SpendCategory, in slices: [ChartsModel.Slice]) {
        guard ChartsModel.validSelection(category, in: slices) != nil else { return }
        selectedCategory = selectedCategory == category ? nil : category
    }

    /// Angle values are cumulative minor-unit weights, not degrees.
    static func category(at angle: Int?, in slices: [ChartsModel.Slice]) -> SpendCategory? {
        guard let angle, angle >= 0 else { return nil }
        var upperBound = 0
        for slice in slices where slice.total > 0 {
            upperBound = upperBound.addingClamped(slice.total)
            if angle < upperBound { return slice.category }
        }
        return nil
    }

    /// Scrubbing is idempotent: repeated values in the same segment never toggle off.
    mutating func scrub(angle: Int?, in slices: [ChartsModel.Slice]) {
        guard let category = Self.category(at: angle, in: slices) else { return }
        selectedCategory = category
    }

    static func selectedTotal(_ selection: Date?, in days: [ChartsModel.DayTotal], calendar: Calendar) -> ChartsModel.DayTotal? {
        guard let selection, selection.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return days.first { calendar.isDate($0.day, inSameDayAs: selection) }
    }

    /// Keyboard/assistive navigation follows recorded dates, never invented zero days.
    static func adjacentDay(_ selection: Date?, in days: [ChartsModel.DayTotal],
                            step: Int, calendar: Calendar) -> Date? {
        guard !days.isEmpty, step == 1 || step == -1 else { return nil }
        guard let selected = selectedTotal(selection, in: days, calendar: calendar),
              let index = days.firstIndex(where: { $0.id == selected.id }) else {
            return step > 0 ? days.first?.day : days.last?.day
        }
        let next = index + step
        return days.indices.contains(next) ? days[next].day : selected.day
    }

    static let scenarioHorizons = [30, 60, 90]

    static func scenarioPoint(_ selection: Date?, in scenario: CashFlowScenario,
                              calendar: Calendar) -> CashFlowScenario.Point? {
        guard let selection, selection.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return scenario.points.first { calendar.isDate($0.day, inSameDayAs: selection) }
    }
}
