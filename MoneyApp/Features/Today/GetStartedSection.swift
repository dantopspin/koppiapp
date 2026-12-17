import SwiftUI

/// Shown on Today until a budget exists, so skipping setup is never a dead end.
struct GetStartedSection: View {
    @Environment(MoneyStore.self) private var store
    @State private var settingUp = false

    private var steps: [(title: LocalizedStringKey, done: Bool)] {
        [("Set your budget", false),
         ("Add a card", !store.activeCards.isEmpty),
         ("Log a payment", !store.payments.isEmpty)]
    }

    var body: some View {
        VStack(spacing: Space.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Get started").font(.medeo(17, weight: .bold))
                Spacer()
                Text(verbatim: "\(steps.count(where: \.done)) of 3")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    row(index, step.title, step.done)
                    if index < 2 { Hairline(color: Color(light: 0xDCDCE0, dark: 0x38383A)) }
                }
            }
            .padding(.horizontal, Space.l)
            .background(Color(light: 0xF8F8F9, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .sheet(isPresented: $settingUp) {
            SetupView { settingUp = false }
        }
    }

    private func row(_ index: Int, _ title: LocalizedStringKey, _ done: Bool) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(index + 1).circle")
                .font(.system(size: 22))
                .foregroundStyle(done || index == 0 ? KoppiColor.accent : KoppiColor.secondary)
            Text(title)
                .font(.medeo(15, weight: index == 0 && !done ? .semibold : .regular, relativeTo: .subheadline))
                .foregroundStyle(index == 0 && !done ? KoppiColor.ink : KoppiColor.secondary)
            Spacer()
            if index == 0 && !done {
                Button { settingUp = true } label: {
                    Text("Set")
                        .font(.medeo(13, weight: .semibold, relativeTo: .footnote))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Space.l)
                        .frame(minHeight: 32)
                        .background(KoppiColor.violet, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Set your budget")
            }
        }
        .frame(minHeight: 48)
    }
}
