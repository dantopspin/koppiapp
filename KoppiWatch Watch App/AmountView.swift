import SwiftUI

/// Turn the Digital Crown to set the amount, pick a category, tap Add.
struct AmountView: View {
    @Environment(WatchModel.self) private var model
    @Binding var path: [TodayView.Route]
    @State private var units: Double = 0
    @State private var categoryRaw: String = ""
    /// The Digital Crown only turns the view that has focus. The amount must have it, not the picker.
    @FocusState private var crownFocused: Bool

    var body: some View {
        if let payload = model.payload {
            let step = WatchMoney.crownStep(dailyMinorUnits: payload.dailyAmount, fractionDigits: payload.fractionDigits)
            let minor = minorUnits(payload, step: step)
            VStack(spacing: 8) {
                Text(verbatim: WatchMoney.text(minorUnits: minor, currencyCode: payload.currencyCode,
                                               fractionDigits: payload.fractionDigits))
                    .font(WatchFont.medeo(48))
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                    .contentTransition(.numericText())
                    .focusable()
                    .focused($crownFocused)
                    // Keep the range small: watchOS prepares a haptic click for every step, so a huge range freezes the screen.
                    .digitalCrownRotation($units, from: 0, through: step * 2000, by: step,
                                          sensitivity: .medium, isContinuous: false,
                                          isHapticFeedbackEnabled: true)
                Text("Turn the Digital Crown")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if !payload.categories.isEmpty {
                    Picker("Category", selection: $categoryRaw) {
                        ForEach(payload.categories) { category in
                            Text(verbatim: category.name).tag(category.raw)
                        }
                    }
                    // A list that opens on tap, so the picker never takes the Digital Crown from the amount.
                    .pickerStyle(.navigationLink)
                }
            }
            .padding(.horizontal, 8)
            .navigationTitle("Amount")
            .safeAreaInset(edge: .bottom) {
                Button("Add") {
                    model.add(amountMinorUnits: minor, categoryRaw: categoryRaw, title: "")
                    path.removeAll()
                }
                .buttonStyle(WatchPillButtonStyle())
                .disabled(minor <= 0 || categoryRaw.isEmpty)
                .padding(.horizontal, 12)
            }
            .onAppear {
                if categoryRaw.isEmpty { categoryRaw = payload.categories.first?.raw ?? "" }
            }
            .task {
                // Give the screen a moment to finish sliding in, then hand the crown to the amount.
                try? await Task.sleep(for: .milliseconds(400))
                crownFocused = true
            }
        }
    }

    private func minorUnits(_ payload: WatchPayload, step: Double) -> Int {
        var scale = 1.0
        for _ in 0..<max(0, payload.fractionDigits) { scale *= 10 }
        // Snap to the crown step, so a smooth scroll never gives odd amounts like $7.44.
        let snapped = step > 0 ? (units / step).rounded() * step : units
        return Int((snapped * scale).rounded())
    }
}
