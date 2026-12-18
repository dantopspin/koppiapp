import SwiftUI

/// The four approved screens shown before setup.
struct ShowcaseView: View {
    let done: () -> Void

    @Environment(MoneyStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var forward = true
    @State private var morning = true
    @State private var bills = true
    @State private var limits = false
    @State private var asking = false

    private static let titles: [(LocalizedStringResource, LocalizedStringResource)] = [
        ("Know what you can spend today", "One daily number, based on your money and upcoming bills"),
        ("How it’s worked out", "Your money, minus what’s already spoken for."),
        ("Log expenses in seconds", "Speak or type. Receipt scan and Apple Pay with Pro."),
        ("Stay on top of your money", "Get reminders once you set up a budget. Change them anytime in Settings."),
    ]

    private var anyReminder: Bool { morning || bills || limits }

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: Space.s) {
                Text(Self.titles[page].0)
                    .font(.medeo(26, weight: .semibold, relativeTo: .title))
                    .accessibilityAddTraits(.isHeader)
                Text(Self.titles[page].1)
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Space.xxl)
            .padding(.top, Space.m)
            .modifier(Entrance(blur: reduceMotion ? 0 : 14))
            .id(page)

            GeometryReader { space in
                let scale = min(1, space.size.width / 342, space.size.height / 400)
                art
                    .frame(width: 342, height: 400, alignment: .top)
                    .scaleEffect(scale, anchor: .top)
                    .frame(width: space.size.width, height: space.size.height, alignment: .top)
                    // The drawing is fitted as a whole, so its text doesn't grow on its own.
                    .dynamicTypeSize(.large)
            }
            .padding(.top, Space.xxl)
            .modifier(Entrance(x: reduceMotion ? 0 : forward ? 120 : -120))
            .id(page)

            dots
            buttons
        }
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
    }

    private var header: some View {
        ZStack {
            Text(verbatim: "Koppi").font(.medeo(17, weight: .bold))
            HStack {
                if page > 0 {
                    Button { go(page - 1) } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .medium))
                            .frame(width: 44, height: 44)
                            .background(KoppiColor.tappable, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                }
                Spacer()
            }
        }
        .frame(height: 44)
        .padding(.horizontal, Space.xl)
    }

    @ViewBuilder
    private var art: some View {
        switch page {
        case 0: ShowcaseNumber()
        case 1: ShowcaseSum()
        case 2: ShowcaseLogging()
        default: ShowcaseReminders(morning: $morning, bills: $bills, limits: $limits)
        }
    }

    private var dots: some View {
        HStack(spacing: 6) {
            ForEach(0..<4, id: \.self) { index in
                Capsule()
                    .fill(index == page ? KoppiColor.ink : Color(light: 0xD2D2D7, dark: 0x48484A))
                    .frame(width: index == page ? 25 : 6, height: 6)
            }
        }
        .frame(height: 16)
        .padding(.vertical, Space.s)
        .animation(.easeInOut(duration: 0.3), value: page)
        .accessibilityElement()
        .accessibilityLabel("Page \(page + 1) of 4")
    }

    private var buttons: some View {
        VStack(spacing: Space.xs) {
            Button {
                if page < 3 {
                    go(page + 1)
                } else if anyReminder {
                    turnOnReminders()
                } else {
                    saveChoices(morning: false, bills: false, limits: false)
                }
            } label: {
                Text(page == 3 && anyReminder ? "Enable notifications" : "Continue")
                    .font(.medeo(16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(KoppiColor.violet, in: Capsule())
            }
            Button {
                if page == 3 {
                    saveChoices(morning: false, bills: false, limits: false)
                } else {
                    done()
                }
            } label: {
                Text(page == 3 ? "Not now" : "Skip")
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .buttonStyle(.plain)
        .disabled(asking)
        .padding(.horizontal, Space.xxl)
        .padding(.bottom, Space.s)
    }

    private func go(_ next: Int) {
        forward = next > page
        page = next
    }

    private func turnOnReminders() {
        asking = true
        Task {
            _ = await Reminders.requestPermission()
            saveChoices(morning: morning, bills: bills, limits: limits)
            await Reminders.reschedule(for: store)
        }
    }

    private func saveChoices(morning: Bool, bills: Bool, limits: Bool) {
        UserDefaults.standard.set(morning, forKey: Reminders.morningKey)
        UserDefaults.standard.set(morning, forKey: Reminders.eveningKey)
        UserDefaults.standard.set(bills, forKey: Reminders.billsKey)
        UserDefaults.standard.set(limits, forKey: Reminders.limitsKey)
        done()
    }
}

/// Fades a page in, sliding or unblurring it, each time it is made anew.
private struct Entrance: ViewModifier {
    var x: CGFloat = 0
    var blur: CGFloat = 0
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(x: shown ? 0 : x)
            .blur(radius: shown ? 0 : blur)
            .onAppear {
                withAnimation(.smooth(duration: 0.65)) { shown = true }
            }
    }
}

#if DEBUG
#Preview {
    ShowcaseView {}
        .environment(MoneyStore.designDemo())
}
#endif
