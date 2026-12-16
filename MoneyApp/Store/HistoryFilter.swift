import Foundation

enum HistoryFilter: String, CaseIterable, Identifiable, Hashable {
    case all, moneyOut, moneyIn, moves

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .all: "Everything"
        case .moneyOut: "Money out"
        case .moneyIn: "Money in"
        case .moves: "Moves"
        }
    }

    var symbol: String {
        switch self {
        case .all: "list.bullet"
        case .moneyOut: "arrow.up.right"
        case .moneyIn: "arrow.down.left"
        case .moves: "arrow.left.arrow.right"
        }
    }

    func includes(_ payment: Payment) -> Bool {
        switch self {
        case .all: true
        case .moneyOut: payment.kind == .moneyOut
        case .moneyIn: payment.kind == .moneyIn
        case .moves: payment.kind == .move
        }
    }
}


/// ESBar-inspired activation, using native List scroll phase and geometry.
/// Only a deliberate top-edge pull can activate search; ordinary scrolling,
/// programmatic scrolls and release-time bounce do not qualify.
enum HistorySearchPull {
    static let activationDistance: CGFloat = 88

    static func canArm(offset: CGFloat, browsing: Bool) -> Bool {
        browsing && offset.isFinite && abs(offset) <= 2
    }

    static func shouldActivate(armed: Bool, offset: CGFloat, browsing: Bool) -> Bool {
        armed && browsing && offset.isFinite && offset <= -activationDistance
    }
}


/// A deliberate horizontal swipe on the fitted filter strip advances exactly
/// one filter. Vertical/diagonal movement, invalid geometry and edge swipes
/// never change the filter. The transaction List owns all of its own gestures.
enum HistoryFilterSwipe {
    static func destination(from current: HistoryFilter, translation: CGSize,
                            rightToLeft: Bool = false) -> HistoryFilter? {
        let x = translation.width
        let y = translation.height
        guard x.isFinite, y.isFinite, abs(x) >= 44,
              abs(x) >= abs(y) * 1.5,
              let index = HistoryFilter.allCases.firstIndex(of: current) else { return nil }
        let next = index + ((x < 0) != rightToLeft ? 1 : -1)
        guard HistoryFilter.allCases.indices.contains(next) else { return nil }
        return HistoryFilter.allCases[next]
    }
}


/// Layout-only math: preserve each label's measured ideal width, giving every
/// button the same share of any spare space. If the labels cannot fit, report
/// their real required width so ViewThatFits selects native overflow.
enum HistoryFilterStripSizing {
    static func widths(minimums: [CGFloat], available: CGFloat?) -> [CGFloat] {
        guard !minimums.isEmpty else { return [] }
        let total = minimums.reduce(0, +)
        guard let available, available.isFinite, available > total else { return minimums }
        let extra = (available - total) / CGFloat(minimums.count)
        return minimums.map { $0 + extra }
    }
}
