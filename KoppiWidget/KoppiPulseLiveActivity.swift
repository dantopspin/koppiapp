import ActivityKit
import SwiftUI
import WidgetKit

/// The Dynamic Island and Lock Screen reminder after a payment is caught.
/// It carries only how many payments wait in the Check list, never an amount.
struct KoppiPulseLiveActivity: Widget {
    private static let checkList = URL(string: "moneyapp://checklist")!

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: KoppiPulseAttributes.self) { context in
            PulseBanner(count: context.state.pendingCount)
                .padding(16)
                .activityBackgroundTint(Color.black.opacity(0.6))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(Self.checkList)
        } dynamicIsland: { context in
            let count = context.state.pendingCount
            return DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    PulseHeader(count: count)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    OpenCheckListButton()
                        .padding(.top, 8)
                }
            } compactLeading: {
                PulseIcon(size: 14)
            } compactTrailing: {
                Text("\(count) to check")
                    .font(.medeo(13, .semibold))
                    .foregroundStyle(WidgetPalette.lilac)
                    .lineLimit(1)
            } minimal: {
                PulseIcon(size: 14)
            }
            .widgetURL(Self.checkList)
            .keylineTint(WidgetPalette.violet)
        }
    }
}

private func title(for count: Int) -> String {
    count == 1 ? "1 payment to check" : "\(count) payments to check"
}

private struct PulseIcon: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "checklist")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(WidgetPalette.lilac)
            .accessibilityHidden(true)
    }
}

private struct PulseHeader: View {
    let count: Int

    var body: some View {
        HStack(spacing: 12) {
            PulseIcon(size: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(for: count))
                    .font(.medeo(17, .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("Caught just now")
                    .font(.medeo(13))
                    .foregroundStyle(WidgetPalette.islandSecondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct OpenCheckListButton: View {
    var body: some View {
        Link(destination: URL(string: "moneyapp://checklist")!) {
            Text("Open Check list")
                .font(.medeo(15, .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Capsule().fill(WidgetPalette.violet))
        }
    }
}

/// The Lock Screen version: the same words on a dark card.
private struct PulseBanner: View {
    let count: Int

    var body: some View {
        VStack(spacing: 12) {
            PulseHeader(count: count)
            OpenCheckListButton()
        }
    }
}
