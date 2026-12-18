import SwiftUI

/// Favourites first: one tap records the payment. "Other amount" opens the crown screen.
struct QuickAddView: View {
    @Environment(WatchModel.self) private var model
    @Binding var path: [TodayView.Route]

    var body: some View {
        List {
            if let payload = model.payload {
                ForEach(payload.presets) { preset in
                    Button {
                        model.add(amountMinorUnits: preset.amountMinorUnits,
                                  categoryRaw: preset.categoryRaw, title: preset.title)
                        path.removeAll()
                    } label: {
                        HStack {
                            Text(verbatim: preset.title).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(verbatim: WatchMoney.text(minorUnits: preset.amountMinorUnits,
                                                           currencyCode: payload.currencyCode,
                                                           fractionDigits: payload.fractionDigits))
                                .fontWeight(.semibold)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        }
                    }
                }
            }
            Button { path.append(.amount) } label: {
                Label("Other amount", systemImage: "number")
            }
        }
        .navigationTitle("Add")
    }
}
