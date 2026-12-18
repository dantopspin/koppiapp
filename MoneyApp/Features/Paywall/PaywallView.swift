import StoreKit
import SwiftUI

/// Koppi Pro, from the approved board: the third card rising, what Pro adds,
/// three plans, one button. Prices come from the App Store, never from here.
/// Buying, restoring and the entitlement check live in `PaywallFlowModel`.
struct PaywallView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flow: PaywallFlowModel
    @State private var risen = false
    @State private var offerHeight: CGFloat = 420
    @State private var legal: LegalDocument?

    private let ink = Color(hex: 0x111518)

    init(purchases: PurchaseManager) {
        _flow = State(initialValue: PaywallFlowModel(purchases: purchases))
    }

    private var purchases: PurchaseManager { flow.purchases }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    hero
                    Text("Less typing, more tracking")
                        .font(.medeo(28, weight: .semibold, relativeTo: .title))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    features
                    plans
                    purchaseArea
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.s)
                .padding(.bottom, Space.xxxl)
            }
            .scrollIndicators(.hidden)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle("Koppi Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") {
                        if flow.annualOfferAvailable { flow.openAnnualOffer() } else { dismiss() }
                    }
                        .tint(KoppiColor.accent)
                        .disabled(flow.busy)
                }
            }
        }
        .interactiveDismissDisabled(flow.busy)
        .task { await flow.prepare() }
        .onChange(of: purchases.entitlement) { flow.reconcileEntitlement() }
        .onChange(of: purchases.availableRegularProductIDs) { flow.reconcileCatalog() }
        .onChange(of: flow.didClose) { _, closed in if closed { dismiss() } }
        .haptic(.success, trigger: flow.didClose)
        .haptic(.selection, trigger: flow.effectiveSelectedID)
        .sheet(item: $legal) { LegalSheet(document: $0) }
        .sheet(isPresented: Binding(get: { flow.welcome }, set: { if !$0 { flow.dismissAnnualOffer() } })) { offer }
        .alert("Koppi Pro", isPresented: Binding(get: { flow.message != nil }, set: { if !$0 { flow.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let message = flow.message { Text(message) }
        }
        .onAppear { rise(after: 0.3) }
    }

    // MARK: Hero

    /// The same card stack as Today. The third card rises; tap to see it again.
    private var hero: some View {
        ZStack(alignment: .top) {
            heroCard(top: 0, height: 88, tint: 0x97C8F2, z: 1) {
                HStack {
                    Text("Main bank").font(.medeo(17, weight: .semibold, relativeTo: .headline))
                    Text(verbatim: "•• 4821").font(.medeo(13, relativeTo: .footnote))
                    Spacer(minLength: Space.s)
                    Text(verbatim: "$1,640.20").font(.medeo(17, weight: .medium, relativeTo: .headline))
                }
            }
            heroCard(top: 44, height: 88, tint: 0xF2D680, z: 2) {
                HStack {
                    Text("Cash").font(.medeo(17, weight: .semibold, relativeTo: .headline))
                    Spacer(minLength: Space.s)
                    Text(verbatim: "$85.00").font(.medeo(17, weight: .medium, relativeTo: .headline))
                }
            }
            heroCard(top: 88, height: 96, tint: 0xAAD6A6, z: 3) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Savings").font(.medeo(17, weight: .semibold, relativeTo: .headline))
                        Spacer(minLength: Space.s)
                        Text(verbatim: "$3,200.00").font(.medeo(17, weight: .medium, relativeTo: .headline))
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Text("Your third card").font(.medeo(13, relativeTo: .footnote))
                        Spacer(minLength: Space.s)
                        Text("Pro")
                            .font(.medeo(13, weight: .semibold, relativeTo: .footnote))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Space.m)
                            .padding(.vertical, Space.xs)
                            .background(ink, in: Capsule())
                    }
                }
            }
            .offset(y: risen ? 0 : 104)
            .opacity(risen ? 1 : 0)
        }
        .frame(height: 184, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(.rect)
        .onTapGesture {
            risen = false
            rise(after: 0.15)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Koppi Pro adds a third card and more")
    }

    private func heroCard<Content: View>(top: CGFloat, height: CGFloat, tint: UInt32, z: Double,
                                         @ViewBuilder content: () -> Content) -> some View {
        content()
            .foregroundStyle(ink)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .frame(height: height, alignment: .top)
            .frame(maxWidth: .infinity)
            .background(Color(hex: tint), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.10), radius: 6, y: -3)
            .offset(y: top)
            .zIndex(z)
    }

    private func rise(after delay: Double) {
        guard !reduceMotion else { risen = true; return }
        withAnimation(.easeOut(duration: 0.5).delay(delay)) { risen = true }
    }

    // MARK: What Pro adds

    private var features: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            feature("wallet.pass", "Apple Pay, caught for you")
            feature("text.bubble", "Bank texts turned into entries")
            feature("doc.viewfinder", "Snap receipts instead of typing")
            feature("creditcard", "All your cards, not just two")
        }
        .padding(.horizontal, Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func feature(_ symbol: String, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol)
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 24)
            Text(title).font(.medeo(17, relativeTo: .body))
        }
        .frame(minHeight: 28, alignment: .leading)
    }

    // MARK: Plans

    @ViewBuilder
    private var plans: some View {
        let ids = purchases.availableRegularProductIDs
        if ids.isEmpty {
            if purchases.loadState == .failed {
                VStack(spacing: Space.s) {
                    Text("Couldn't load prices. Check your connection.")
                        .font(.medeo(15, relativeTo: .subheadline))
                        .foregroundStyle(KoppiColor.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try again") { purchases.prepareCatalog(force: true) }
                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        .tint(KoppiColor.accent)
                }
                .frame(maxWidth: .infinity, minHeight: 184)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 184)
            }
        } else {
            VStack(spacing: Space.s) {
                ForEach(ids, id: \.self) { id in
                    if let product = purchases.product(id: id) { planRow(product) }
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private func planRow(_ product: Product) -> some View {
        let on = flow.effectiveSelectedID == product.id
        let badge: LocalizedStringResource? = product.id == PurchaseManager.lifetimeID ? nil : flow.badge(product)
        return Button { flow.selectPlan(product.id) } label: {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.s) {
                        Text(title(product)).font(.medeo(17, weight: .semibold, relativeTo: .headline))
                        if let badge {
                            Text(badge)
                                .font(.medeo(12, weight: .semibold, relativeTo: .caption))
                                .foregroundStyle(.white)
                                .padding(.horizontal, Space.s)
                                .background(KoppiColor.violet, in: Capsule())
                        }
                    }
                    Text(note(product))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                }
                Spacer(minLength: Space.s)
                Text(product.displayPrice)
                    .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(on ? KoppiColor.violet : Color(light: 0xC7C7CC, dark: 0x48484A))
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.xs)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(on ? KoppiColor.violet.opacity(0.14) : KoppiColor.tappable,
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                if on { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(KoppiColor.violet, lineWidth: 2) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(flow.busy)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The board says Yearly, where the engine's own title says Annual.
    private func title(_ product: Product) -> LocalizedStringResource {
        product.id == PurchaseManager.yearlyID ? "Yearly" : flow.title(id: product.id)
    }

    private func note(_ product: Product) -> LocalizedStringResource {
        switch product.id {
        case PurchaseManager.lifetimeID: "Pay once"
        case PurchaseManager.monthlyID: "Billed monthly"
        default:
            if let monthly = product.monthlyEquivalent { "\(monthly) a month, billed yearly" } else { "Billed yearly" }
        }
    }

    // MARK: One-time offer

    /// Shown once, when the paywall is closed without buying: the first year for less.
    /// Only appears when the App Store has both prices in the same group and currency.
    @ViewBuilder
    private var offer: some View {
        if let deal = flow.selected(offer: true) {
            VStack(spacing: Space.xxl) {
                VStack(spacing: Space.s) {
                    Text("Just once")
                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        .foregroundStyle(KoppiColor.accent)
                    Text("Your first year for \(deal.displayPrice)")
                        .font(.medeo(28, weight: .semibold, relativeTo: .title))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    if let regular = purchases.yearly {
                        HStack(spacing: Space.s) {
                            Text(regular.displayPrice).strikethrough()
                                .foregroundStyle(KoppiColor.secondary)
                            if let badge = flow.badge(deal) {
                                Text(badge)
                                    .font(.medeo(13, weight: .semibold, relativeTo: .caption))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, Space.s)
                                    .padding(.vertical, Space.xs)
                                    .background(KoppiColor.violet, in: Capsule())
                            }
                        }
                        .font(.medeo(17, relativeTo: .body))
                    }
                    Text("Everything in Koppi Pro. This offer won't be shown again.")
                        .font(.medeo(15, relativeTo: .subheadline))
                        .foregroundStyle(KoppiColor.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, Space.xs)
                }
                VStack(spacing: Space.s) {
                    Button {
                        Task { await flow.startPurchase(deal) { try await purchase($0) } }
                    } label: {
                        HStack(spacing: Space.s) {
                            if flow.busy { ProgressView().tint(.white) }
                            Text("Get it for \(deal.displayPrice)")
                                .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(KoppiColor.violet, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(flow.busy)
                    Text("Renews every year at \(deal.displayPrice) until cancelled.")
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                        .multilineTextAlignment(.center)
                    Button("No thanks") {
                        flow.dismissAnnualOffer()
                        dismiss()
                    }
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .tint(KoppiColor.accent)
                    .frame(minHeight: 44)
                    .disabled(flow.busy)
                }
            }
            .padding(.top, Space.xxl)
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.l)
            .foregroundStyle(KoppiColor.ink)
            .background(KoppiColor.background)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { offerHeight = $0 }
            .presentationDetents([.height(offerHeight + Space.xl), .large])
            .presentationBackground(KoppiColor.background)
            .interactiveDismissDisabled(flow.busy)
        }
    }

    // MARK: Button and small print

    private var purchaseArea: some View {
        let product = flow.selected(offer: false)
        return VStack(spacing: 0) {
            Button {
                guard let product else { return }
                Task { await flow.startPurchase(product) { try await purchase($0) } }
            } label: {
                HStack(spacing: Space.s) {
                    if flow.busy { ProgressView().tint(.white) }
                    Text(buttonTitle(product))
                        .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(KoppiColor.violet, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(product == nil || flow.busy)
            .opacity(product == nil ? 0.5 : 1)

            Text(terms(product))
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, Space.s)

            HStack(spacing: Space.xxl) {
                Button("Restore purchases") { Task { await flow.restore() } }
                    .disabled(flow.busy)
                Button("Terms") { legal = .terms }
                Button("Privacy") { legal = .privacy }
            }
            .font(.medeo(13, relativeTo: .footnote))
            .tint(KoppiColor.accent)
            .frame(minHeight: 44)
            .padding(.top, Space.xs)
        }
    }

    private func buttonTitle(_ product: Product?) -> LocalizedStringResource {
        guard let product else { return "Subscribe" }
        if flow.busy || purchases.entitlement == .unresolved { return flow.actionTitle(product) }
        switch product.id {
        case PurchaseManager.lifetimeID: return "Buy once for \(product.displayPrice)"
        case PurchaseManager.monthlyID: return "Subscribe for \(product.displayPrice) a month"
        default: return "Subscribe for \(product.displayPrice) a year"
        }
    }

    private func terms(_ product: Product?) -> LocalizedStringResource {
        switch product?.id {
        case PurchaseManager.lifetimeID: "One payment. Nothing renews."
        case PurchaseManager.monthlyID: "Renews every month until cancelled."
        default: "Renews every year until cancelled."
        }
    }
}
