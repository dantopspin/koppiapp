import SwiftUI

struct TodayView: View {
    let showHistory: () -> Void

    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var sheet: Placeholder?
    @State private var showSettings = false

    enum Placeholder: String, Identifiable {
        case type = "Type", say = "Say", scan = "Scan it", checkList = "Check list"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    TodayCards()
                    buttons.padding(.top, Space.m)
                    SectionDivider(height: Space.xxl)
                    QuickLogSection()
                    SectionDivider(height: Space.xxxl)
                    TodayPaymentsSection(showHistory: showHistory)
                    SectionDivider(height: Space.xxxl)
                    DueBillsSection()
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.l)
                .padding(.bottom, Space.xxl)
            }
            .scrollIndicators(.hidden)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .modifier(SoftScrollEdges())
            .overlay { TopFade() }
            .safeAreaInset(edge: .bottom) { UndoBanner() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .navigationDestination(isPresented: $showSettings) {
                NotBuiltYet(title: "Settings")
            }
            .sheet(item: $sheet) { item in
                NavigationStack {
                    NotBuiltYet(title: item.rawValue)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") { sheet = nil }
                            }
                        }
                }
                .presentationDetents([.medium])
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { showSettings = true }
                .tint(KoppiColor.accent)
        }
        // The eye has no background: tap only, never a long press.
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarTrailing) { eye }
                .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        } else {
            ToolbarItem(placement: .topBarTrailing) { eye }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { sheet = .checkList } label: {
                Image(systemName: "checklist.checked")
                    .overlay(alignment: .topTrailing) { badge }
            }
            .tint(KoppiColor.accent)
            .accessibilityLabel(Text("Check list, \(store.checkItems.count) to review"))
            Button("Scan a receipt", systemImage: "camera") { sheet = .scan }
                .tint(KoppiColor.accent)
        }
    }

    private var eye: some View {
        Button {
            hidden.toggle()
        } label: {
            Image(systemName: hidden ? "eye.slash" : "eye")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(hidden ? Color.white : KoppiColor.accent)
                .frame(width: 32, height: 32)
                .background(hidden ? KoppiColor.violet : .clear, in: Circle())
        }
        .accessibilityLabel(Text(hidden ? "Show amounts" : "Hide amounts"))
    }

    @ViewBuilder
    private var badge: some View {
        if !store.checkItems.isEmpty {
            Text(verbatim: "\(store.checkItems.count)")
                .font(.medeo(11, weight: .bold, relativeTo: .caption2))
                .foregroundStyle(.white)
                .padding(.horizontal, Space.xs)
                .frame(minWidth: 16, minHeight: 16)
                .background(KoppiColor.violet, in: Capsule())
                .offset(x: 10, y: -8)
                .accessibilityHidden(true)
        }
    }

    private var buttons: some View {
        HStack(spacing: Space.m) {
            pill("Type", systemImage: "pencil", fill: KoppiColor.violet, text: .white) { sheet = .type }
            pill("Say", systemImage: "mic", fill: Color(uiColor: UIColor { traits in
                UIColor(red: 118 / 255, green: 118 / 255, blue: 128 / 255,
                        alpha: traits.userInterfaceStyle == .dark ? 0.28 : 0.12)
            }), text: KoppiColor.ink) { sheet = .say }
        }
    }

    private func pill(_ title: String, systemImage: String, fill: Color, text: Color,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.medeo(16, weight: .medium))
                .foregroundStyle(text)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct SoftScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            content
        }
    }
}

struct Hairline: View {
    let color: Color
    @Environment(\.displayScale) private var scale

    var body: some View {
        // Half a point, as on the mockup, but never thinner than one pixel.
        Rectangle().fill(color).frame(height: max(0.5, 1 / scale))
    }
}

/// Keeps what scrolls under the top buttons from showing through them.
private struct TopFade: View {
    var body: some View {
        GeometryReader { proxy in
            let inset = proxy.safeAreaInsets.top
            LinearGradient(stops: [.init(color: KoppiColor.background.opacity(0.98), location: 0),
                                   .init(color: KoppiColor.background.opacity(0.98), location: 0.65),
                                   .init(color: KoppiColor.background.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: inset + Space.s)
                .offset(y: -inset)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A thin line centred in a gap.
struct SectionDivider: View {
    let height: CGFloat

    var body: some View {
        Hairline(color: KoppiColor.sectionLine)
            .frame(height: height)
    }
}
