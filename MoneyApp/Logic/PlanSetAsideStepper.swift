/// Saturating reserve adjustment used by the store and covered by the reserve tests.
/// Used by the Plan editor.
enum PlanSetAsideStepper {
    /// One step from `value`, kept within 0...max. Saturating, so a held button on a
    /// huge amount can't overflow on its way to the bound.
    static func stepped(_ value: Int, by delta: Int, max upper: Int) -> Int {
        let ceiling = Swift.max(0, upper)
        return Swift.min(ceiling, Swift.max(0, value.addingClamped(delta)))
    }
}
