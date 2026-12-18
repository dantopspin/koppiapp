import SafariServices
import SwiftUI

struct SoftScrollEdges: ViewModifier {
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
struct TopFade: View {
    var body: some View {
        GeometryReader { proxy in
            let inset = proxy.safeAreaInsets.top
            // Solid behind the title and buttons, then a short fade below them.
            let solid = max(0, inset - Space.xs) / max(1, inset + Space.s)
            LinearGradient(stops: [.init(color: KoppiColor.background.opacity(0.98), location: 0),
                                   .init(color: KoppiColor.background.opacity(0.98), location: solid),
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

struct SectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.medeo(17, weight: .bold, relativeTo: .headline))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

struct EmptyLine: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.medeo(15, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ListRow: View {
    let symbol: String
    let title: String
    let detail: String
    let amount: Money
    var prefix = ""
    let divided: Bool

    var body: some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 28)
            VStack(spacing: 0) {
                HStack(spacing: Space.m) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        Text(verbatim: detail)
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    Amount(amount, prefix: prefix)
                        .font(.medeo(17, weight: .medium))
                        .lineLimit(1)
                }
                .frame(minHeight: 52)
                if divided { Hairline(color: KoppiColor.rowLine) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The violet case: To spend on Today, the payday on Plan.
struct CaseBackground: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        shape.fill(KoppiColor.violet)
            .overlay {
                shape.fill(RadialGradient(colors: [.white.opacity(0.14), .clear],
                                          center: .init(x: 0.18, y: 0), startRadius: 0, endRadius: 320))
            }
            .overlay {
                // The stitched edge that makes it a case rather than a card:
                // a light thread one point below a dark one.
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder(.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
                    .padding(6)
                    .offset(y: 1)
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder(Color(hex: 0x2C2178).opacity(0.55), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [5, 4]))
                    .padding(6)
            }
            .shadow(color: KoppiColor.violet.opacity(0.28), radius: 14, y: 14)
    }
}

/// The large title sits on the same row as the buttons, as on the mockups.
struct ScreenTitle: ToolbarContent {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarLeading) { label }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { label }
        }
    }

    private var label: some View {
        Text(title)
            .font(.system(size: 34, weight: .bold))
            .foregroundStyle(KoppiColor.ink)
            .fixedSize()
            .accessibilityAddTraits(.isHeader)
    }
}

/// A form's section title or footnote: small and grey. Needed wherever a screen
/// sets its own font and ink, which would otherwise reach these too.
struct FormNote: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
            .textCase(nil)
    }
}

extension View {
    func formNote() -> some View { modifier(FormNote()) }
}

extension View {
    /// Commas appear while an amount is typed, not only once it is saved.
    func groupedAmount(_ text: Binding<String>, currencyCode: String, allowsNegative: Bool = false) -> some View {
        onChange(of: text.wrappedValue) { old, new in
            let shown = LiveAmountFormat.regrouped(new, previous: old, locale: .current,
                                                   fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode),
                                                   allowsNegative: allowsNegative)
            if shown != new { text.wrappedValue = shown }
        }
    }
}

// MARK: Links that open inside Koppi


/// Web links (Terms, Privacy, Support) open in Apple's own Safari sheet, so the person stays in Koppi.
/// Anything that is not an https link (mailto, settings) still goes to the system.
struct InAppLinks: ViewModifier {
    private struct Target: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    @State private var target: Target?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "https" else { return .systemAction }
                target = Target(url: url)
                return .handled
            })
            .sheet(item: $target) { target in
                SafariSheet(url: target.url).ignoresSafeArea()
            }
    }
}

private struct SafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = UIColor(KoppiColor.violet)
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
