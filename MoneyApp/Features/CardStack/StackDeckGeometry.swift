import CoreGraphics

/// Geometry only. The caller supplies dimensions and separation; no legacy visual metrics.
enum StackDeckGeometry {
    static func interpolate(rest: CGFloat, expanded: CGFloat, progress: CGFloat) -> CGFloat {
        let p = progress.isFinite ? min(1, max(0, progress)) : 1
        return rest + (expanded - rest) * p
    }

    static func expandedHeight(cardHeight: CGFloat, panelHeight: CGFloat, tailHeight: CGFloat, panelGap: CGFloat, tailGap: CGFloat) -> CGFloat {
        cardHeight + panelGap + panelHeight + (tailHeight > 0 ? tailGap + tailHeight : 0)
    }

    static func tuckedOrigin(cardHeight: CGFloat, panelHeight: CGFloat, panelGap: CGFloat, tailGap: CGFloat) -> CGFloat {
        cardHeight + panelGap + panelHeight + tailGap
    }
}

enum CardStackLayout {
    /// Normal scrolling translates the page without changing its internal geometry.
    /// Only pulling past the top drives the stack's existing fan-out.
    static func overscrollOffset(_ offset: CGFloat) -> CGFloat {
        offset.isFinite ? min(0, offset) : 0
    }

    /// Signed offset; native overscroll drives fan-out, active upward drag compresses.
    /// Cap total displacement for long decks and preserve at least 90% of each strip.
    static func accordion(offset: CGFloat, interacting: Bool, peek: CGFloat, count: Int) -> CGFloat {
        guard offset.isFinite, count > 1 else { return 0 }
        let depth = CGFloat(count - 1)
        if offset < 0 {
            let cap = min(18, 48 / depth)
            return cap * (-offset) / (90 - offset)
        }
        guard interacting else { return 0 }
        let cap = min(5, peek * 0.10, 18 / depth)
        return -cap * offset / (100 + offset)
    }

    /// How much of each strip shows: the full `base` up to four strips, then four
    /// strips' worth shared between them, never less than `floor`.
    static func stripPeek(base: CGFloat, count: Int, tightens: Bool, floor: CGFloat) -> CGFloat {
        guard tightens, count > 4 else { return base }
        return max(floor, base * 4 / CGFloat(count))
    }

    static func compactHeight(height: CGFloat, peek: CGFloat, overlapAllowance: CGFloat) -> CGFloat {
        min(height, peek + overlapAllowance)
    }

    /// Keep the original draw order, but reserve the hero's layer (60) even
    /// when a Pro ledger contains more than sixty accounts.
    static func restingZ(index: Int, count: Int) -> Double {
        guard count > 0, index >= 0, index < count else { return 0 }
        if count <= 60 { return Double(index) }
        return 59 * Double(index) / Double(count - 1)
    }

    static func restScale(index: Int, count: Int, isAggregate: Bool, flat: Bool) -> CGFloat {
        guard !flat, !isAggregate else { return 1 }
        let depth = max(1, count - index)
        return 1 - min(CGFloat(depth) * 0.012, 0.036)
    }

    /// Preserve the existing tucked order: individual accounts in source
    /// order, aggregate last. Compute once in O(n), not once per card.
    /// The selected card's rank is unused (it occupies the front).
    static func tuckedRanks(isAggregate: [Bool], selectedIndex: Int) -> [Int] {
        guard isAggregate.indices.contains(selectedIndex) else {
            return Array(repeating: 0, count: isAggregate.count)
        }
        var next = 0
        var ranks = Array(repeating: 0, count: isAggregate.count)
        for index in isAggregate.indices where index != selectedIndex && !isAggregate[index] {
            ranks[index] = next
            next += 1
        }
        for index in isAggregate.indices where index != selectedIndex && isAggregate[index] {
            ranks[index] = next
        }
        return ranks
    }

    /// Depth transform interpolates with dismissal progress.
    static func tuckedScale(index: Int, selectedIndex: Int, restScale: CGFloat,
                            progress: CGFloat, flat: Bool) -> CGFloat {
        guard !flat else { return 1 }
        guard index >= 0, selectedIndex >= 0, index != selectedIndex else { return 1 }
        let rest = restScale.isFinite ? min(1, max(0.94, restScale)) : 1
        let depth = CGFloat(min(3, abs(index - selectedIndex)))
        let focused: CGFloat = index < selectedIndex
            ? 0.976 - depth * 0.006
            : 0.994 - depth * 0.003
        return StackDeckGeometry.interpolate(rest: rest, expanded: focused, progress: progress)
    }

    static func restTop(index: Int, hasAggregate: Bool, height: CGFloat, peek: CGFloat, spread: CGFloat, aggregateGap: CGFloat) -> CGFloat {
        guard index > 0 else { return 0 }
        if hasAggregate {
            return height + aggregateGap + CGFloat(index - 1) * peek + CGFloat(index - 1) * spread + max(0, spread)
        }
        return CGFloat(index) * (peek + spread)
    }

    static func restHeight(count: Int, hasAggregate: Bool, height: CGFloat, peek: CGFloat, aggregateGap: CGFloat, overlapAllowance: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        if hasAggregate && count == 1 { return height }
        return restTop(index: count - 1, hasAggregate: hasAggregate, height: height, peek: peek, spread: 0, aggregateGap: aggregateGap)
            + compactHeight(height: height, peek: peek, overlapAllowance: overlapAllowance)
    }
}
