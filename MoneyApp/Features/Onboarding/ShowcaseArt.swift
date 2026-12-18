import SwiftUI

/// The drawings on the four showcase screens. Each is laid out on a 342 × 400 board
/// with invented figures; none of it reads the person's records.

private let panelFill = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
private let raised = Color(light: 0xFFFFFF, dark: 0x2C2C2E)
private let hairline = Color(light: 0xD1D1D6, dark: 0x38383A)

/// Seconds since the drawing appeared, held still when Reduce Motion is on.
private struct Looping<Content: View>: View {
    let still: Double
    @ViewBuilder let content: (Double) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var began = Date.now

    var body: some View {
        if reduceMotion {
            content(still)
        } else {
            TimelineView(.animation) { context in
                content(context.date.timeIntervalSince(began))
            }
        }
    }
}

private func ramp(_ value: Double, _ from: Double, _ to: Double) -> Double {
    min(1, max(0, (value - from) / (to - from)))
}

// MARK: 1 · The number

struct ShowcaseNumber: View {
    private static let amounts = ["$62", "$57.50", "$55", "$48"]
    private static let cards: [(String, String, UInt32)] = [
        ("Main bank", "$1,640.20", 0x97C8F2), ("Cash", "$85.00", 0xF2D680), ("Savings", "$3,200.00", 0xAAD6A6),
    ]
    private static let chips = [("Coffee", "−$4.50"), ("Metro", "−$2.50"), ("Lunch", "−$7.00")]
    private static let starts = [0.0, 0.135, 0.27]

    var body: some View {
        Looping(still: 0) { time in
            let loop = time.truncatingRemainder(dividingBy: 12) / 12
            ZStack(alignment: .topLeading) {
                number(loop)
                stack(loop).offset(y: 184)
                ForEach(0..<3, id: \.self) { chip($0, loop) }
            }
            .frame(width: 342, height: 400, alignment: .topLeading)
        }
        .accessibilityElement()
        .accessibilityLabel("The daily number goes down as payments are logged.")
    }

    private func number(_ loop: Double) -> some View {
        let step = loop < 0.14 ? 0 : loop < 0.275 ? 1 : loop < 0.41 ? 2 : 3
        return VStack(alignment: .leading, spacing: Space.m) {
            Text("To spend").font(.medeo(15, weight: .semibold))
            Text(verbatim: Self.amounts[step])
                .font(.medeo(64, weight: .semibold))
                .tracking(-2)
                .frame(height: 80)
            Text("left today").font(.medeo(15))
        }
        .padding(28)
        .foregroundStyle(.white)
        .frame(width: 342, height: 208, alignment: .topLeading)
        .background { CaseBackground() }
    }

    /// Three cards that take turns at the front, halfway through the loop: the
    /// front card goes to the back and the other two step forward.
    private func stack(_ loop: Double) -> some View {
        let steps = ramp(loop, 0.50, 0.58) + ramp(loop, 0.64, 0.72) + ramp(loop, 0.78, 0.86)
        let turns = Int(steps)
        let part = steps - Double(turns)
        return ZStack(alignment: .top) {
            ForEach(0..<3, id: \.self) { index in
                // 0 is the front, 2 the back.
                let from = (index + 3 - turns % 3) % 3
                let place = from == 0 ? 2 * part : Double(from) - part
                // The leaving card drops behind the others halfway there.
                let depth = from == 0 ? (part < 0.5 ? 4 : 0) : 3 - place
                HStack(alignment: .top) {
                    Text(verbatim: Self.cards[index].0)
                    Spacer()
                    Text(verbatim: Self.cards[index].1)
                }
                .font(.medeo(17, weight: .semibold))
                .foregroundStyle(Color(hex: 0x111518))
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(height: 120, alignment: .top)
                .background(Color(hex: Self.cards[index].2), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 6, y: -4)
                .scaleEffect(1 - 0.04 * place, anchor: .top)
                .offset(y: 80 - 40 * place)
                .zIndex(depth)
            }
        }
        .padding(.horizontal, Space.s)
        .frame(width: 342, height: 216, alignment: .top)
    }

    /// A payment flies in from one side, pauses, then drops into the number.
    private func chip(_ index: Int, _ loop: Double) -> some View {
        let t = (loop - Self.starts[index]) / 0.14
        let side: Double = index == 1 ? 360 : -360
        let arrive = ramp(t, 0, 0.22)
        let leave = ramp(t, 0.5, 0.95)
        let x = t < 0.5 ? side + (-99 - side) * arrive : -99 * (1 - leave)
        let visible = t > 0 && t < 1 ? min(1, t / 0.2) * (1 - ramp(t, 0.92, 1)) : 0
        return VStack(spacing: 0) {
            Text(verbatim: Self.chips[index].0).font(.medeo(11)).foregroundStyle(KoppiColor.secondary)
            Text(verbatim: Self.chips[index].1).font(.medeo(15, weight: .bold)).foregroundStyle(KoppiColor.ink)
        }
        .frame(width: 96, height: 48)
        .background(raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 8)
        .scaleEffect(1 - 0.3 * leave)
        .opacity(visible)
        .offset(x: 222 + x, y: 140)
    }
}

// MARK: 2 · The sum

struct ShowcaseSum: View {
    private static let rows = [("Money to budget", "$1,725"), ("Bills and set-aside", "−$795"), ("Days until payday", "÷ 15")]

    var body: some View {
        Looping(still: 10) { time in
            VStack(spacing: Space.l) {
                VStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { index in
                        HStack {
                            Text(LocalizedStringKey(Self.rows[index].0))
                                .font(.medeo(17))
                                .foregroundStyle(KoppiColor.secondary)
                            Spacer()
                            Text(verbatim: Self.rows[index].1).font(.medeo(28, weight: .bold))
                        }
                        .frame(height: 72)
                        .overlay(alignment: .bottom) {
                            if index < 2 { hairline.frame(height: 0.5) }
                        }
                        .modifier(Rising(progress: ramp(time, 0.3 + 0.6 * Double(index), 0.8 + 0.6 * Double(index))))
                    }
                }
                .padding(.horizontal, 20)
                .background(panelFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(alignment: .leading, spacing: Space.m) {
                    Text("To spend").font(.medeo(15, weight: .semibold))
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text(verbatim: "$62").font(.medeo(64, weight: .semibold)).tracking(-2)
                        Text("today").font(.medeo(17))
                    }
                }
                .padding(28)
                .foregroundStyle(.white)
                .frame(width: 342, height: 168, alignment: .topLeading)
                .background { CaseBackground() }
                .modifier(Rising(progress: ramp(time, 2.1, 2.7)))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Money to budget, less bills and set-aside, divided by the days until payday.")
    }

    private struct Rising: ViewModifier {
        let progress: Double
        func body(content: Content) -> some View {
            content.opacity(progress).offset(y: 16 * (1 - progress))
        }
    }
}

// MARK: 3 · Logging

struct ShowcaseLogging: View {
    private static let modes = ["showcase.type", "showcase.speak", "showcase.scan", "Apple Pay"]
    private static let results = [("Coffee", "−$4.50"), ("Taxi", "−$12.00"), ("Groceries", "−$32.40"), ("Blue Bottle", "−$5.80")]

    var body: some View {
        Looping(still: 3.6) { time in
            let loop = time.truncatingRemainder(dividingBy: 16)
            let mode = min(3, Int(loop / 4))
            let within = loop - Double(mode) * 4
            VStack(spacing: Space.l) {
                HStack(spacing: 0) {
                    ForEach(0..<4, id: \.self) { index in
                        Text(LocalizedStringKey(Self.modes[index]))
                            .font(.medeo(13, weight: .bold))
                            .foregroundStyle(index == mode ? Color.white : KoppiColor.ink)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(index == mode ? KoppiColor.violet : .clear, in: Capsule())
                    }
                }
                .padding(Space.xs)
                .background(KoppiColor.tappable, in: Capsule())

                panel(mode, within)
                    .frame(width: 342, height: 264)
                    .background(panelFill, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if mode >= 2 { pro }
                    }

                HStack {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(LocalizedStringKey(Self.results[mode].0)).font(.medeo(17, weight: .bold))
                        Text("Saved").font(.medeo(13)).foregroundStyle(KoppiColor.secondary)
                    }
                    Spacer()
                    Text(verbatim: Self.results[mode].1).font(.medeo(22, weight: .bold))
                }
                .padding(.horizontal, 20)
                .frame(height: 64)
                .background(panelFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .opacity(within >= 2.24 ? 1 : 0)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Log by typing, speaking, scanning a receipt or with Apple Pay.")
    }

    private var pro: some View {
        Text(verbatim: "Pro")
            .font(.medeo(13, weight: .bold))
            .foregroundStyle(Color(light: 0xFFFFFF, dark: 0x000000))
            .padding(.horizontal, Space.m)
            .frame(height: 24)
            .background(KoppiColor.ink, in: Capsule())
            .padding(Space.l)
    }

    @ViewBuilder
    private func panel(_ mode: Int, _ within: Double) -> some View {
        switch mode {
        case 0: typing(within)
        case 1: speaking(within)
        case 2: scanning(within)
        default: confirming(within)
        }
    }

    private func typing(_ within: Double) -> some View {
        let text = "coffee 4.50"
        let count = Int(Double(text.count) * ramp(within, 0.16, 1.9))
        return HStack(spacing: 2) {
            Text(verbatim: String(text.prefix(count))).font(.system(size: 28, design: .monospaced))
            KoppiColor.violet.frame(width: 2, height: 32)
        }
        .frame(width: 280, height: 72)
        .background(raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func speaking(_ time: Double) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "mic")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(KoppiColor.violet, in: Circle())
            HStack(spacing: 6) {
                ForEach(0..<13, id: \.self) { index in
                    let speed = 0.35 + 0.08 * Double(index % 4)
                    let wave = abs(sin((time + Double(index) * 0.07) * .pi / (speed * 2)))
                    Capsule()
                        .fill(KoppiColor.violet)
                        .frame(width: 6, height: 48)
                        .scaleEffect(y: 0.25 + 0.75 * wave)
                }
            }
            Text("“taxi twelve”").font(.medeo(22))
        }
    }

    private func scanning(_ time: Double) -> some View {
        let sweep = 1 - abs((time / 1.4).truncatingRemainder(dividingBy: 2) - 1)
        return VStack(spacing: Space.m) {
            Text("MARKET").font(.medeo(15, weight: .bold))
            ForEach([("Milk", "2.10"), ("Eggs", "4.30"), ("Chicken", "18.00"), ("Fruit", "8.00")], id: \.0) { line in
                HStack {
                    Text(LocalizedStringKey(line.0))
                    Spacer()
                    Text(verbatim: line.1)
                }
                .foregroundStyle(KoppiColor.secondary)
            }
            HStack {
                Text("TOTAL")
                Spacer()
                Text(verbatim: "32.40")
            }
            .fontWeight(.bold)
        }
        .font(.medeo(15))
        .padding(20)
        .frame(width: 200, height: 216)
        .background(raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .top) {
            KoppiColor.violet
                .frame(height: 2)
                .shadow(color: KoppiColor.violet.opacity(0.6), radius: 6)
                .offset(y: 8 + 196 * sweep)
        }
        .shadow(color: .black.opacity(0.12), radius: 12, y: 8)
    }

    private func confirming(_ within: Double) -> some View {
        VStack(spacing: Space.xs) {
            Text(verbatim: "Apple Pay · Blue Bottle").font(.medeo(13)).foregroundStyle(KoppiColor.secondary)
            Text(verbatim: "$5.80").font(.medeo(40, weight: .bold))
            Text("Confirm")
                .font(.medeo(17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(KoppiColor.violet, in: Capsule())
                .scaleEffect(within > 1.9 && within < 2.2 ? 0.96 : 1)
                .padding(.top, Space.m)
        }
        .padding(20)
        .frame(width: 280)
        .background(raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 8)
    }
}

// MARK: 4 · Reminders

struct ShowcaseReminders: View {
    @Binding var morning: Bool
    @Binding var bills: Bool
    @Binding var limits: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var banners: [(String, String, String)] {
        var all: [(String, String, String)] = []
        if morning { all.append(("Good morning", "You can spend $62 today.", "8:00")) }
        if bills { all.append(("Phone is due tomorrow", "$35.00 is due tomorrow.", "now")) }
        if limits { all.append(("Spending limit update", "A category is approaching its spending limit.", "now")) }
        return all
    }

    var body: some View {
        VStack(spacing: Space.xxl) {
            VStack(spacing: Space.s) {
                if banners.isEmpty {
                    Text("No reminders. Koppi stays quiet.")
                        .font(.medeo(15))
                        .foregroundStyle(KoppiColor.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            RoundedRectangle(cornerRadius: 20)
                                .strokeBorder(Color(light: 0xC7C7CC, dark: 0x48484A), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        }
                } else {
                    ForEach(banners, id: \.0) { banner($0) }
                        .transition(reduceMotion ? .opacity : .offset(y: -24).combined(with: .opacity))
                }
            }
            .frame(height: 208, alignment: .bottom)

            VStack(spacing: 0) {
                toggle("Morning number", $morning, divided: true)
                toggle("Bill reminders", $bills, divided: true)
                toggle("Category limits", $limits, divided: false)
            }
            .padding(.horizontal, Space.l)
            .background(panelFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), value: [morning, bills, limits])
    }

    private func banner(_ content: (String, String, String)) -> some View {
        HStack(spacing: Space.m) {
            Text(verbatim: "K")
                .font(.medeo(19, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(KoppiColor.violet, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(LocalizedStringKey(content.0)).font(.medeo(13, weight: .bold))
                    Spacer()
                    Text(LocalizedStringKey(content.2)).font(.medeo(11)).foregroundStyle(KoppiColor.secondary)
                }
                Text(LocalizedStringKey(content.1))
                    .font(.medeo(13))
                    .foregroundStyle(KoppiColor.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, Space.m)
        .frame(height: 64)
        .background(raised, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.10), radius: 8, y: 6)
    }

    private func toggle(_ title: LocalizedStringKey, _ on: Binding<Bool>, divided: Bool) -> some View {
        Toggle(title, isOn: on)
            .font(.medeo(17))
            .tint(KoppiColor.violet)
            .frame(height: 56)
            .overlay(alignment: .bottom) {
                if divided { hairline.frame(height: 0.5) }
            }
    }
}
