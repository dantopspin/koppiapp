import ActivityKit
import StoreKit
import SwiftUI
import UIKit

/// Settings, from the approved board.
struct SettingsView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.requestReview) private var requestReview
    @Environment(\.openURL) private var openURL
    @AppStorage("profile.name") private var name = ""
    @AppStorage("profile.joined") private var joined = 0.0
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @AppStorage(Haptics.key) private var haptics = true
    @AppStorage(VoiceLanguage.storageKey) private var voiceIdentifier = ""
    @Environment(\.locale) private var locale
    @AppStorage(Reminders.billsKey) private var bills = true
    @AppStorage(Reminders.morningKey) private var morning = true
    @AppStorage(Reminders.eveningKey) private var evening = true
    @AppStorage(Reminders.limitsKey) private var limits = false
    @AppStorage("today.maskBalances") private var hidden = false
    @Environment(PurchaseManager.self) private var purchases
    @State private var showPaywall = false
    @State private var importing = false
    @State private var notificationsAllowed = false
    @State private var editing: Card?
    @State private var adding: Card?
    @State private var renaming = false
    @State private var nameDraft = ""
    @State private var confirmErase = false

    private var lock: AppLock { .shared }

    private var isPro: Bool { purchases.isPro }

    var body: some View {
        List {
            profile
            Section {
                NavigationLink {
                    CurrencyRates()
                } label: {
                    LabeledContent { Text(verbatim: store.currencyCode) } label: {
                        Text("Currency").font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    }
                }
                .modifier(SettingsRowStyle())
            }
            cards
            Section {
                page("Apple Pay capture", "wave.3.right.circle") { CaptureSetupView(source: .applePay) }
            }
            preferences
            reminders
            financial
            Section("Transaction capture") {
                page("Bank alerts", "building.columns") { CaptureSetupView(source: .bankAlerts) }
                page("Transaction rules", "wand.and.stars") { RulesView() }
            }
            privacy
            Section("Membership") {
                if isPro {
                    LabeledContent { Text("Active") } label: { row("Koppi Pro", "star") }
                        .modifier(SettingsRowStyle())
                } else {
                    Button { showPaywall = true } label: {
                        LabeledContent { Text("Free") } label: { row("Koppi Pro", "star") }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .modifier(SettingsRowStyle())
                }
            }
            data
            about
            #if DEBUG
            Section("Debug only") {
                IslandPreviewRows()
                Button(String("Send evening recap in 8 s")) { Task { await Reminders.debugEveningRecap(for: store) } }
                    .modifier(SettingsRowStyle())
                Button(String("Pretend 5 days within the number")) { Reminders.debugStreak(for: store) }
                    .modifier(SettingsRowStyle())
            }
            #endif
            Section("Danger zone") {
                Button("Delete all data", role: .destructive) { confirmErase = true }
                    .modifier(SettingsRowStyle())
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .font(.medeo(15, relativeTo: .subheadline))
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.large)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $confirmErase) { EraseSheet() }
        .sheet(item: $editing) { card in
            EditCardView(card: card, balance: store.availableBalance(of: card), defaultCurrency: store.currencyCode)
        }
        .sheet(item: $adding) { card in
            EditCardView(card: card, balance: nil, defaultCurrency: store.currencyCode, isNew: true)
        }
        .alert("Your name", isPresented: $renaming) {
            TextField("Name", text: $nameDraft)
            Button("Save") { name = nameDraft.trimmingCharacters(in: .whitespaces) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showPaywall) { PaywallView(purchases: purchases) }
        .sheet(isPresented: $importing) { ImportView() }
        .task {
            if joined == 0 { joined = Date.now.timeIntervalSinceReferenceDate }
            notificationsAllowed = await Reminders.isAllowed()
        }
    }

    // MARK: Sections

    private var profile: some View {
        Section {
            Button {
                nameDraft = name
                renaming = true
            } label: {
                HStack(spacing: Space.m) {
                    Text(verbatim: String(name.first ?? "K").uppercased())
                        .font(.medeo(28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(KoppiColor.violet, in: Circle())
                    VStack(alignment: .leading, spacing: Space.xs) {
                        (name.isEmpty ? Text("Add your name") : Text(verbatim: name))
                            .font(.medeo(22, weight: .semibold, relativeTo: .title2))
                        Text("Joined \(Date(timeIntervalSinceReferenceDate: joined), format: .dateTime.month(.abbreviated).year())")
                            .font(.medeo(13, relativeTo: .footnote))
                            .foregroundStyle(KoppiColor.secondary)
                    }
                    Spacer()
                    Text(isPro ? "Pro" : "Free")
                        .font(.medeo(11, weight: .bold, relativeTo: .caption2))
                        .padding(.horizontal, Space.s)
                        .frame(height: 24)
                        .background(KoppiColor.violet.opacity(0.22), in: Capsule())
                }
                .foregroundStyle(KoppiColor.ink)
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        }
    }

    private var cards: some View {
        Section {
            if store.activeCards.isEmpty {
                Text("No cards yet. Tap Add card.")
                    .foregroundStyle(KoppiColor.secondary)
                    .modifier(SettingsRowStyle())
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: Space.s) {
                        ForEach(CardStackOrder.shared.frontFirst(of: store.activeCards)) { card in
                            Button { editing = card } label: { SettingsCard(card: card) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Space.xl)
                    .padding(.vertical, Space.xs)
                }
                .scrollIndicators(.hidden)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: -Space.xl, bottom: 0, trailing: -Space.xl))
            }
            if !store.archivedCards.isEmpty {
                NavigationLink {
                    ArchivedCards()
                } label: {
                    LabeledContent { Text(verbatim: "\(store.archivedCards.count)") } label: { row("Archived cards", "archivebox") }
                }
                .modifier(SettingsRowStyle())
            }
        } header: {
            HStack {
                Text("Cards")
                Spacer()
                Button(isPro || store.cards.count < 2 ? "Add card" : "Card · Pro", systemImage: "plus") {
                    if isPro || store.cards.count < 2 {
                        adding = Card(name: "", currencyCode: store.currencyCode, tint: .ocean, openingBalance: 0)
                    } else {
                        showPaywall = true
                    }
                }
                .font(.subheadline.weight(.medium))
                .textCase(nil)
            }
        } footer: {
            if !store.activeCards.isEmpty {
                Text("Tap a card to rename it, change its colour or currency.")
            }
        }
    }

    private var preferences: some View {
        Section {
            Picker(selection: $appearance) {
                ForEach(Appearance.allCases) { Text($0.title).tag($0) }
            } label: {
                row("Appearance", "circle.lefthalf.filled")
            }
            .pickerStyle(.menu)
            .modifier(SettingsRowStyle())
            Toggle(isOn: $haptics) { row("Haptics", "iphone.radiowaves.left.and.right") }
                .modifier(SettingsRowStyle())
            // iOS owns the per-app language, so this opens Koppi's page in Settings.
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                LabeledContent {
                    Text(verbatim: languageName)
                } label: {
                    row("Language", "globe")
                }
            }
            .foregroundStyle(KoppiColor.ink)
            .modifier(SettingsRowStyle())
            voiceLanguage
        } header: {
            Text("Preferences")
        } footer: {
            Text("Changing language doesn't change your currency or number format.")
        }
    }

    /// Saved under the same key as the voice screen's picker, so both always agree.
    private var voiceLanguage: some View {
        let current = voiceIdentifier.isEmpty ? Locale.current.identifier : voiceIdentifier
        let choices = VoiceLanguage.menuChoices(selected: current)
        let selected = choices.first { VoiceLanguage.equivalent($0, current) } ?? choices.first ?? current
        // Label left, value right on one line, like Appearance. A system Picker would stack
        // a long label above its value, so the row is laid out by hand.
        return Menu {
            Picker("Voice language", selection: Binding(
                get: { selected },
                set: { voiceIdentifier = $0 }
            )) {
                ForEach(choices, id: \.self) {
                    Text(verbatim: VoiceLanguage.shortName(for: $0, in: locale)).tag($0)
                }
            }
        } label: {
            HStack(spacing: Space.s) {
                row("Voice language", "mic")
                    .foregroundStyle(KoppiColor.ink)
                    .multilineTextAlignment(.leading)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: Space.s)
                Text(verbatim: VoiceLanguage.shortName(for: selected, in: locale))
                    .foregroundStyle(KoppiColor.accent)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KoppiColor.accent)
            }
            .font(.medeo(15, relativeTo: .subheadline))
            .contentShape(.rect)
        }
        .modifier(SettingsRowStyle())
    }

    private var languageName: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
    }

    private var reminders: some View {
        Section {
            reminder("Bills due tomorrow", "calendar.badge.exclamationmark", $bills)
            reminder("Morning number", "sun.max", $morning)
            reminder("Evening recap", "moon", $evening)
            reminder("Spending limit alerts", "gauge.with.dots.needle.67percent", $limits)
        } header: {
            Text("Reminders")
        } footer: {
            Text("Limit alerts fire at 80% and 100% of a category limit. If a switch won't stay on, allow notifications for Koppi in iOS Settings.")
        }
    }

    /// Off until iOS allows notifications, whatever was saved.
    private func reminder(_ title: LocalizedStringKey, _ icon: String, _ saved: Binding<Bool>) -> some View {
        Toggle(isOn: Binding(
            get: { notificationsAllowed && saved.wrappedValue },
            set: { on in
                saved.wrappedValue = on
                Task {
                    if on { notificationsAllowed = await Reminders.requestPermission() }
                    await Reminders.reschedule(for: store)
                }
            }
        )) { row(title, icon) }
        .modifier(SettingsRowStyle())
    }

    private var financial: some View {
        Section("Financial settings") {
            page("Edit plan", "slider.horizontal.3") { YourPlanView() }
            page("Categories", "square.grid.2x2") { CategoriesView() }
        }
    }

    private var privacy: some View {
        Section {
            Toggle(isOn: Binding(
                get: { lock.isEnabled },
                set: { on in Task { await lock.setEnabled(on) } }
            )) { row("App lock", "faceid") }
            .disabled(lock.isBusy)
            .modifier(SettingsRowStyle())
            Toggle(isOn: $hidden) { row("Hide balances", "eye.slash") }
                .modifier(SettingsRowStyle())
        } header: {
            Text("Privacy & security")
        } footer: {
            Text("App lock asks for Face ID, Touch ID or your passcode when opening Koppi. Widgets and Shortcuts are not locked.")
        }
    }

    private var data: some View {
        Section("Data management") {
            Button { importing = true } label: { row("Import from bank", "square.and.arrow.down") }
                .foregroundStyle(KoppiColor.ink)
                .modifier(SettingsRowStyle())
            ShareLink(item: PaymentsCSVFile(payments: store.payments, cards: store.cards, customCategories: store.customCategories),
                      preview: SharePreview("Koppi payments")) {
                row("Export CSV", "square.and.arrow.up")
            }
            .foregroundStyle(KoppiColor.ink)
            .modifier(SettingsRowStyle())
            page("Local backup & restore", "externaldrive") { BackupView() }
        }
    }

    private var about: some View {
        Section("Help & about") {
            Button { requestReview() } label: { row("Rate Koppi", "heart") }
                .foregroundStyle(KoppiColor.ink)
                .modifier(SettingsRowStyle())
            page("Privacy Policy", "hand.raised") { LegalView(document: .privacy) }
            page("Terms of Use", "doc.text") { LegalView(document: .terms) }
            page("Help & support", "envelope") { LegalView(document: .support) }
        }
    }

    // MARK: Rows

    private func row(_ title: LocalizedStringKey, _ icon: String) -> some View {
        Label {
            Text(title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
        } icon: {
            Image(systemName: icon).foregroundStyle(KoppiColor.accent)
        }
    }

    private func page<Destination: View>(_ title: LocalizedStringKey, _ icon: String,
                                         @ViewBuilder to destination: @escaping () -> Destination) -> some View {
        NavigationLink(destination: destination) { row(title, icon) }
            .modifier(SettingsRowStyle())
    }
}

private struct SettingsCard: View {
    let card: Card
    @Environment(MoneyStore.self) private var store

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                CardSymbol(symbol: card.symbol)
                Text(verbatim: card.name).font(.medeo(17, weight: .semibold))
                if let lastFour = card.lastFour {
                    Text(verbatim: "•• \(lastFour)").font(.medeo(13, relativeTo: .footnote))
                }
            }
            Spacer(minLength: 0)
            Group {
                if let balance = store.availableBalance(of: card) {
                    Amount(balance)
                } else {
                    Text("Set balance")
                }
            }
            .font(.medeo(28, weight: .semibold, relativeTo: .title))
            .tracking(-0.5)
            Spacer(minLength: 0)
            Text(card.isSpendable ? "In your daily number" : "Not counted")
                .font(.medeo(13, relativeTo: .footnote))
        }
        .lineLimit(1)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(minWidth: 200, minHeight: 120, alignment: .leading)
        .foregroundStyle(card.tint.foreground)
        .background {
            shape.fill(card.tint.fill)
                .overlay(CardPattern(pattern: card.pattern, color: card.tint.foreground).clipShape(shape))
        }
    }
}

private struct ArchivedCards: View {
    @Environment(MoneyStore.self) private var store
    @State private var failed = false

    var body: some View {
        List(store.archivedCards) { card in
            HStack(spacing: Space.m) {
                RoundedRectangle(cornerRadius: 5).fill(card.tint.fill).frame(width: 32, height: 22)
                Text(verbatim: card.name)
                Spacer()
                Button("Restore") {
                    if !store.restoreCard(id: card.id) { failed = true }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(KoppiColor.accent)
            }
            .font(.medeo(17))
            .modifier(SettingsRowStyle())
        }
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .overlay {
            if store.archivedCards.isEmpty {
                ContentUnavailableView("No archived cards", systemImage: "archivebox")
            }
        }
        .navigationTitle("Archived cards")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn't restore", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }
}

private struct CurrencyRates: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.locale) private var locale
    @State private var updating = false
    @State private var failed = false
    @State private var target: MoneyStore.MainCurrencyPreview?
    /// The budget after a switch, so the page can say what happened to it.
    @State private var convertedBudget: Money?
    @State private var couldntSwitch = false

    private let shown = ["USD", "EUR", "CNY", "KZT", "RUB", "GBP", "TRY", "AED", "UZS", "JPY"]
    /// The rates listed below the choices stay the short list.
    private let ratesShown = ["USD", "EUR", "CNY", "KZT", "RUB"]

    /// The usual currencies, plus the current one and any a card uses.
    private var choices: [String] {
        var codes = shown
        for code in [store.currencyCode] + store.cards.map(\.currencyCode) where !codes.contains(code) {
            codes.append(code)
        }
        return codes
    }

    var body: some View {
        List {
            if let notice {
                Section { noticeRow(notice) }
                    .modifier(SettingsRowStyle())
            }
            Section("Main currency") {
                ForEach(choices, id: \.self) { code in
                    currencyRow(code)
                }
            }
            .modifier(SettingsRowStyle())
            Section {
                if let rates = store.rates {
                    ForEach(ratesShown.filter { $0 != store.currencyCode }, id: \.self) { code in
                        if let rate = rates.rate(from: store.currencyCode, to: code) {
                            LabeledContent("1 \(store.currencyCode) → \(code)",
                                           value: rate.formatted(.number.precision(.significantDigits(4))))
                        }
                    }
                    LabeledContent("Updated", value: rates.updatedAt.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("No rates yet")
                        .foregroundStyle(KoppiColor.secondary)
                }
                Button(updating ? "Updating…" : "Update rates now") {
                    updating = true
                    Task {
                        failed = !(await store.refreshRates(force: true))
                        updating = false
                    }
                }
                .disabled(updating)
                if failed {
                    Text("Couldn't update. Check your connection.").foregroundStyle(KoppiColor.secondary)
                }
                Link("Rates by Exchange Rate API", destination: URL(string: "https://www.exchangerate-api.com")!)
                    .font(.footnote)
                #if DEBUG
                if !store.historicalRecoveryLog.isEmpty {
                    Text(verbatim: "Debug: \(store.historicalRecoveryLog)")
                        .font(.footnote)
                        .foregroundStyle(KoppiColor.secondary)
                }
                #endif
            } header: {
                Text("Exchange rates")
            } footer: {
                Text("Totals are converted at these rates. Card balances stay in their own currency.")
            }
            .modifier(SettingsRowStyle())
        }
        .font(.medeo(15, relativeTo: .subheadline))
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .navigationTitle("Currency & exchange")
        .navigationBarTitleDisplayMode(.large)
        .sheet(item: $target) { preview in
            MainCurrencySheet(preview: preview) {
                target = nil
                switchCurrency(to: preview.to)
            } cancel: {
                target = nil
            }
        }
    }

    // MARK: Rows

    private func currencyRow(_ code: String) -> some View {
        let isCurrent = code == store.currencyCode
        let block = store.mainCurrencyBlock(for: code)
        let usable = isCurrent || block == nil
        return Button {
            guard !isCurrent, let preview = store.mainCurrencyPreview(to: code) else { return }
            target = preview
        } label: {
            HStack(spacing: Space.m) {
                Text(verbatim: symbol(code))
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
                    .frame(width: 32, height: 32)
                    .background(KoppiColor.tappable, in: Circle())
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: code)
                    Text(verbatim: locale.localizedString(forCurrencyCode: code) ?? code)
                        .font(.footnote)
                        .foregroundStyle(KoppiColor.secondary)
                }
                Spacer(minLength: Space.s)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(KoppiColor.accent)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(usable ? KoppiColor.ink : KoppiColor.secondary.opacity(0.6))
        .disabled(!usable)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func symbol(_ code: String) -> String {
        Locale(identifier: "en_US@currency=\(code)").currencySymbol ?? code
    }

    // MARK: Notice

    private enum Notice {
        case converted(Money)
        case noRates
        case shared
        case failed
    }

    private var notice: Notice? {
        if couldntSwitch { return .failed }
        if let convertedBudget { return .converted(convertedBudget) }
        if store.sharing.isActive { return .shared }
        let unusable = choices.contains { $0 != store.currencyCode && store.mainCurrencyBlock(for: $0) == .noRates }
        return unusable ? .noRates : nil
    }

    private func noticeRow(_ notice: Notice) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: icon(for: notice))
                .foregroundStyle(KoppiColor.accent)
            VStack(alignment: .leading, spacing: Space.xs) {
                switch notice {
                case .converted(let budget):
                    Text("Budget converted to \(budget.formatted(locale: locale))").fontWeight(.semibold)
                    Text("Converted at today's rate. Edit it if it's not what you want.")
                        .font(.footnote).foregroundStyle(KoppiColor.secondary)
                    NavigationLink("Edit budget") { YourPlanView() }
                        .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                        .foregroundStyle(KoppiColor.accent)
                case .noRates:
                    Text("Rates unavailable").fontWeight(.semibold)
                    Text("Connect to the internet to change your main currency.")
                        .font(.footnote).foregroundStyle(KoppiColor.secondary)
                case .shared:
                    Text("Shared plan").fontWeight(.semibold)
                    Text("A shared plan has one currency for everyone in it.")
                        .font(.footnote).foregroundStyle(KoppiColor.secondary)
                case .failed:
                    Text("Couldn't switch").fontWeight(.semibold)
                    Text("Nothing was changed. Try again in a moment.")
                        .font(.footnote).foregroundStyle(KoppiColor.secondary)
                }
            }
        }
    }

    private func icon(for notice: Notice) -> String {
        switch notice {
        case .converted: "info.circle"
        case .noRates, .shared, .failed: "exclamationmark.triangle"
        }
    }

    // MARK: Switching

    private func switchCurrency(to code: String) {
        couldntSwitch = false
        convertedBudget = nil
        guard let budget = store.changeMainCurrency(to: code) else {
            couldntSwitch = true
            return
        }
        convertedBudget = budget
        // Past days that had no saved rate fill in over time, a few at a time.
        Task { await store.recoverPendingHistory() }
    }
}

#if DEBUG
/// Starts the Check list reminder by hand, so the Dynamic Island and Lock Screen
/// versions can be looked at without catching a real payment. Not in release builds.
private struct IslandPreviewRows: View {
    @State private var count = 1

    var body: some View {
        Button("Start Island preview") {
            count = 1
            Task {
                await KoppiPulse.endAll()
                _ = try? Activity.request(attributes: KoppiPulseAttributes(),
                                          content: content(count), pushType: nil)
            }
        }
        Button("Add one more to check") {
            count += 1
            Task { for activity in Activity<KoppiPulseAttributes>.activities { await activity.update(content(count)) } }
        }
        Button("End Island preview", role: .destructive) {
            Task { await KoppiPulse.endAll() }
        }
    }

    private func content(_ pending: Int) -> ActivityContent<KoppiPulseAttributes.ContentState> {
        ActivityContent(state: .init(expiresAt: .now.addingTimeInterval(300), pendingCount: pending),
                        staleDate: nil)
    }
}
#endif
