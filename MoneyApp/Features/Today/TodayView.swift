import SwiftUI

struct TodayView: View {
    let showHistory: () -> Void

    @Environment(MoneyStore.self) private var store
    @AppStorage("today.maskBalances") private var hidden = false
    @AppStorage(MoneyStore.paydayPendingKey) private var paydayPending = false
    @State private var sheet: Placeholder?
    @State private var showSettings = false
    @State private var adding = false
    @State private var settingUp = false
    @State private var streak = 0
    @AppStorage("review.asked") private var reviewAsked = false
    @Environment(\.requestReview) private var requestReview
    @Environment(PurchaseManager.self) private var purchases

    enum Placeholder: String, Identifiable {
        case say = "Say", scan = "Scan it", checkList = "Check list", importOffer = "Import offer", importStatement = "Import"
        var id: String { rawValue }
    }

    /// Once, at a good moment: a week in a row within the daily number, nothing else on screen.
    /// iOS also limits how often it really shows, so this only decides *when* to ask.
    private func askForReviewIfDeserved() async {
        guard !reviewAsked, streak >= 7 else { return }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, !adding, !settingUp, sheet == nil, !showSettings else { return }
        reviewAsked = true
        requestReview()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    TodayCards()
                    if streak >= 2, !hidden { DaysUnderLine(days: streak) }
                    buttons.padding(.top, Space.m)
                    SectionDivider(height: Space.xxl)
                    if paydayPending {
                        GetStartedSection { settingUp = true }
                        SectionDivider(height: Space.xxxl)
                    }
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
            .task(id: ImportOfferTrigger(setupPending: paydayPending, settingUp: settingUp)) {
                await offerImport()
            }
            .task(id: store.payments.count) {
                Reminders.advanceDaysUnder(for: store)
                streak = store.daysUnderStreak
                await askForReviewIfDeserved()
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
                SettingsView()
            }
            .onChange(of: AppRouter.shared.sheet) { _, requested in
                // A widget or Island link asked for a screen: open it here, then clear it.
                guard let requested else { return }
                switch requested {
                case .add: adding = true
                case .checkList: sheet = .checkList
                case .voice: sheet = .say
                case .snap: sheet = .scan
                case .importFile: sheet = .importStatement
                }
                AppRouter.shared.sheet = nil
            }
            .sheet(isPresented: $adding) { AddPaymentView(currencyCode: store.currencyCode) }
            .sheet(isPresented: $settingUp) { SetupView { settingUp = false } }
            .sheet(item: $sheet) { item in
                if item == .checkList {
                    CheckListView()
                } else if item == .importOffer {
                    ImportOfferSheet(importNow: { sheet = .importStatement }, later: { sheet = nil })
                } else if item == .importStatement {
                    ImportView(seeHistory: showHistory)
                } else if item == .say {
                    SayView()
                } else if item == .scan {
                    // Scan is Pro: free users get the paywall in the same sheet.
                    if purchases.isPro { ScanView() } else { PaywallView(purchases: purchases) }
                } else {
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
    }

    private static let importOfferKey = "importOfferShown"

    private struct ImportOfferTrigger: Hashable {
        let setupPending: Bool
        let settingUp: Bool
    }

    /// Once, after setup, while the app is still empty: offer to bring in history.
    private func offerImport() async {
        let defaults = UserDefaults.standard
        guard !paydayPending, !settingUp, !defaults.bool(forKey: Self.importOfferKey),
              !store.activeCards.isEmpty, store.payments.count < 3 else { return }
        do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
        guard sheet == nil, !adding, !settingUp, !showSettings else { return }
        defaults.set(true, forKey: Self.importOfferKey)
        sheet = .importOffer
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
            pill("today.type", systemImage: "pencil", fill: KoppiColor.violet, text: .white) { adding = true }
            pill("today.say", systemImage: "mic", fill: Color(uiColor: UIColor { traits in
                UIColor(red: 118 / 255, green: 118 / 255, blue: 128 / 255,
                        alpha: traits.userInterfaceStyle == .dark ? 0.28 : 0.12)
            }), text: KoppiColor.ink) { sheet = .say }
        }
    }

    private func pill(_ title: String, systemImage: String, fill: Color, text: Color,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(LocalizedStringKey(title), systemImage: systemImage)
                .font(.medeo(16, weight: .medium))
                .foregroundStyle(text)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// "5 days within your number", under the card stack. Plain, not tappable.
private struct DaysUnderLine: View {
    let days: Int

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "calendar.badge.checkmark")
                .font(.system(size: 14))
                .foregroundStyle(KoppiColor.accent)
                .accessibilityHidden(true)
            Text("\(days) days within your number")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: Space.xxxl)
        .accessibilityElement(children: .combine)
    }
}
