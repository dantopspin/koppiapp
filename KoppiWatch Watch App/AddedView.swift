import SwiftUI

/// A short "done" screen. It closes itself.
struct AddedView: View {
    @Environment(WatchModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let confirmation: WatchModel.Confirmation

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(WatchTheme.violet, in: Circle())
            Text("\(text(confirmation.added)) added")
                .font(WatchFont.medeo(22))
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Text(confirmation.remaining < 0 ? "\(text(-confirmation.remaining)) over today"
                                            : "\(text(confirmation.remaining)) left today")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .padding(.horizontal, 8)
        .task {
            try? await Task.sleep(for: .seconds(1.6))
            dismiss()
        }
    }

    private func text(_ minor: Int) -> String {
        guard let payload = model.payload else { return "" }
        return WatchMoney.text(minorUnits: minor, currencyCode: payload.currencyCode, fractionDigits: payload.fractionDigits)
    }
}
