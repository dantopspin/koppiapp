import Foundation

/// A presentation-only decomposition of the existing utilization. The bar
/// never exceeds the budget width or adds the same reserved money twice.
/// Overspend is separate, not a misleading fourth slice within the limit.
struct BudgetAllocationSegments: Equatable, Sendable {
    let spent: Int
    let reserved: Int
    let available: Int
    let overBy: Int

    init?(limit: Int, spent: Int, reserved: Int) {
        guard limit > 0, spent >= 0, reserved >= 0 else { return nil }
        let used = spent.addingReportingOverflow(reserved)
        guard !used.overflow else { return nil }
        self.spent = min(spent, limit)
        self.reserved = min(reserved, limit - self.spent)
        self.available = limit - self.spent - self.reserved
        self.overBy = max(0, used.partialValue - limit)
    }
}
