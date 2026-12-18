import SwiftUI

/// Asks before the main currency changes, and says exactly what will happen.
struct MainCurrencySheet: View {
    let preview: MoneyStore.MainCurrencyPreview
    let confirm: () async -> Void
    let cancel: () -> Void

    @Environment(\.locale) private var locale
    /// The sheet is exactly as tall as its content, whatever the language or text size.
    @State private var contentHeight: CGFloat = 480
    /// True from the tap until the switch is done, so it is clear the app is working.
    @State private var working = false

    var body: some View {
        VStack(spacing: Space.l) {
            VStack(spacing: Space.s) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 28))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 64, height: 64)
                    .background(KoppiColor.accent.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                Group {
                    if working {
                        Text("Switching to \(preview.to)…")
                    } else {
                        Text("Switch main currency to \(preview.to)?")
                    }
                }
                .font(.medeo(22, weight: .semibold, relativeTo: .title2))
                    .multilineTextAlignment(.center)
                Group {
                    if working {
                        Text("Getting rates and converting your history. Keep the app open.")
                    } else {
                        Text("Every payment keeps the currency it was made in. Your budget and totals are shown in the new currency.")
                    }
                }
                    .font(.system(.subheadline))
                    .foregroundStyle(KoppiColor.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, Space.xl)

            VStack(spacing: 0) {
                row("Cycle budget", Text(verbatim: "\(preview.currentBudget.formatted(locale: locale)) → \(preview.convertedBudget.formatted(locale: locale))"))
                Divider().overlay(KoppiColor.rowLine)
                row("Rate today", Text(verbatim: "1 \(preview.from) = \(preview.rate.formatted(.number.precision(.significantDigits(4)))) \(preview.to)"))
                Divider().overlay(KoppiColor.rowLine)
                row("Past spending", Text("At each day's rate"))
            }
            .background(Color(light: 0xF8F8F9, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 16))

            Text("Nothing is deleted. You can switch back any time.")
                .font(.footnote)
                .foregroundStyle(KoppiColor.secondary)
                .multilineTextAlignment(.center)

            VStack(spacing: Space.s) {
                Button {
                    guard !working else { return }
                    working = true
                    Task {
                        await confirm()
                        working = false
                    }
                } label: {
                    HStack(spacing: Space.m) {
                        if working {
                            ProgressView().tint(.white)
                        }
                        if working {
                            Text("Switching…")
                        } else {
                            Text("Switch to \(preview.to)")
                        }
                    }
                    .font(.medeo(17, weight: .semibold, relativeTo: .body))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(KoppiColor.violet, in: Capsule())
                }
                .accessibilityAddTraits(working ? .updatesFrequently : [])
                Button("Cancel", action: cancel)
                    .font(.medeo(17, weight: .semibold, relativeTo: .body))
                    .foregroundStyle(working ? KoppiColor.secondary.opacity(0.6) : KoppiColor.accent)
                    .frame(minHeight: 44)
                    .disabled(working)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.xxl)
        // Take the height the text needs, never the height the sheet currently has,
        // so nothing is cut off while the sheet resizes.
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(KoppiColor.background)
        .presentationDetents([.height(contentHeight), .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(working)
    }

    /// Label on the left, value on the right. When the value is too long for one line
    /// it drops under the label instead of wrapping in the middle.
    private func row(_ title: LocalizedStringKey, _ value: Text) -> some View {
        let label = Text(title).foregroundStyle(KoppiColor.secondary)
        let figure = value
            .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            .lineLimit(1)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.m) {
                label
                Spacer(minLength: Space.m)
                figure
            }
            VStack(alignment: .leading, spacing: Space.xs) {
                label
                figure.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.system(.subheadline))
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(minHeight: 48)
    }
}
