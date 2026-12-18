import SwiftUI

struct TodayView: View {
    @Environment(WatchModel.self) private var model
    @State private var path: [Route] = []

    enum Route: Hashable {
        case quickAdd
        case amount
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Text("Today")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WatchTheme.violetText)
                            // The system clock sits ~9 pt higher than a title placed here.
                            .offset(y: -9)
                    }
                }
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .quickAdd: QuickAddView(path: $path)
                    case .amount: AmountView(path: $path)
                    }
                }
        }
        .sheet(item: Bindable(model).confirmation) { confirmation in
            AddedView(confirmation: confirmation)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let payload = model.payload, !payload.isLocked, payload.hasPlan {
            GeometryReader { geo in
                VStack(spacing: 6) {
                    ring(payload, size: max(60, min(geo.size.width - 8, geo.size.height - 22)))
                    if let tomorrow = payload.tomorrowAmount {
                        Text("Tomorrow \(money(tomorrow, payload, whole: true))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 4)
            .safeAreaInset(edge: .bottom) {
                Button { path.append(.quickAdd) } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(WatchPillButtonStyle())
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
            }
            .ignoresSafeArea(edges: .bottom)
        } else {
            VStack(spacing: 8) {
                Image(systemName: model.payload?.isLocked == true ? "lock.fill" : "iphone")
                    .font(.title2)
                    .foregroundStyle(WatchTheme.violetText)
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
        }
    }

    private var message: LocalizedStringKey {
        guard let payload = model.payload else { return "Open Koppi on your iPhone" }
        if payload.isLocked { return "Unlock Koppi on your iPhone" }
        return "Set up your plan in Koppi"
    }

    private func ring(_ payload: WatchPayload, size: CGFloat) -> some View {
        let remaining = model.remainingNow
        let over = remaining < 0
        let progress = payload.dailyAmount > 0
            ? min(1, max(0, Double(remaining) / Double(payload.dailyAmount))) : 0
        return ZStack {
            Circle().stroke(WatchTheme.track, lineWidth: 7)
            Circle()
                .trim(from: 0, to: over ? 1 : progress)
                .stroke(over ? Color.red : WatchTheme.violet, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(over ? "over today" : "left today")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(money(abs(remaining), payload, whole: true))
                    .font(WatchFont.medeo(max(24, size * 0.36)))
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 12)
        }
        .frame(width: size - 7, height: size - 7)
        .frame(width: size, height: size)
    }

    private func money(_ minor: Int, _ payload: WatchPayload, whole: Bool = false) -> String {
        WatchMoney.text(minorUnits: minor, currencyCode: payload.currencyCode,
                        fractionDigits: payload.fractionDigits, wholeUnits: whole)
    }
}
