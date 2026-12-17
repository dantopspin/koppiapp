import Speech
import SwiftUI

/// Say it: speak or type one payment or several, check them, then save.
/// Nothing is written until Save.
struct SayView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VoiceLanguage.storageKey) private var voiceIdentifier = ""

    @State private var capture = SpeechCapture()
    @State private var text = ""
    /// The sentence `items` came from. Save waits until the box matches it again.
    @State private var readText = ""
    @State private var items: [SpokenPayment] = []
    /// The currency `items` were read in.
    @State private var currency = ""
    @State private var cardID: Card.ID?
    @State private var reviewing = false
    /// Some of the sentence couldn't be read, so none of it may be saved.
    @State private var unclear = false
    @State private var cutOff = false
    @State private var editingText = false
    @State private var editing: SpokenPayment?
    @State private var generation: UUID?
    @State private var readSession = 0
    @State private var saved = 0
    @State private var saveFailed = false

    private var card: Card? {
        let chosen = cardID.flatMap { store.card(id: $0) } ?? store.defaultCard
        return chosen?.isActive == true ? chosen : nil
    }

    private var currencyCode: String { card?.currencyCode ?? store.currencyCode }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    if capture.isCapturePending {
                        listening
                    } else if reviewing {
                        review
                    } else {
                        ready
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.bottom, Space.xxl)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle("Say it")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if capture.isCapturePending {
                    EmptyView()
                } else if unchecked {
                    checkButton
                } else if reviewing && !items.isEmpty {
                    saveButton
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(!items.isEmpty)
        .sheet(item: $editing) { item in
            SpokenEditView(item: item, currencyCode: currency) { changed in
                guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
                if let changed { items[index] = changed } else { items.remove(at: index) }
                if items.isEmpty { reset() }
            }
        }
        .alert("Couldn't save", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the card and the amounts. A repeating bill in another currency also needs today's exchange rate.")
        }
        .haptic(.success, trigger: saved)
        .haptic(.impact(weight: .medium), trigger: capture.isListening)
        .onAppear {
            if generation == nil { generation = store.ledgerGeneration }
            if cardID == nil { cardID = store.defaultCard?.id }
        }
        .onDisappear { capture.cancel() }
        .onChange(of: capture.isCapturePending) { was, now in
            if was && !now { finishCapture() }
        }
        .onChange(of: currencyCode) { _, new in changeCurrency(to: new) }
        .onChange(of: scenePhase) { _, phase in
            // Permission prompts make the scene inactive before recording starts.
            if phase == .background || (phase == .inactive && capture.isListening) { capture.interrupt() }
        }
    }

    // MARK: Ready

    @ViewBuilder
    private var ready: some View {
        VStack(spacing: Space.s) {
            Button(action: record) {
                Image(systemName: "mic")
                    .font(.system(size: 32))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 96, height: 96)
                    .modifier(GlassCircle())
            }
            .buttonStyle(.plain)
            .disabled(card == nil)
            .accessibilityLabel(Text("Start recording"))
            .padding(.bottom, Space.s)
            Text("Tap to speak").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            caption(card == nil ? "Add a card first." : "One payment or several at once.")
        }
        .padding(.top, Space.xxl)
        .padding(.bottom, Space.s)

        problem

        VStack(spacing: 0) {
            accountRow
            Hairline(color: KoppiColor.rowLine).padding(.leading, 50)
            languageRow
        }
        .modifier(SayGroup())

        textBox("Or type it: coffee 5, taxi 12")

        VStack(alignment: .leading, spacing: Space.s) {
            Text("Try saying")
                .font(.medeo(13, weight: .semibold, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            Group {
                Text("“Coffee 4.50”")
                Text("“Taxi 12 and lunch 7”")
                Text("“Netflix 10.99 every month”")
            }
            .font(.medeo(17))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.l)
    }

    @ViewBuilder
    private var problem: some View {
        switch capture.status {
        case .denied:
            VStack(spacing: Space.xs) {
                caption("Koppi needs the microphone and speech recognition. You can still type.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .tint(KoppiColor.accent)
            }
        case .unavailable:
            caption("Speech recognition isn't available right now. You can still type.")
        case .unrecognized:
            caption("Speech wasn't recognised. Try again, or type it.")
            #if DEBUG
            if let failure = capture.failure {
                Text(verbatim: failure)
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .multilineTextAlignment(.center)
            }
            #endif
        case .interrupted:
            caption("Recording stopped. Try again.")
        case .failed(let message):
            caption(LocalizedStringKey(message))
        case .idle, .listening:
            EmptyView()
        }
    }

    // MARK: Listening

    @ViewBuilder
    private var listening: some View {
        VStack(spacing: Space.m) {
            HStack(spacing: Space.xs) {
                ForEach(Array([12, 24, 36, 20, 48, 32, 44, 24, 36, 16, 28, 12].enumerated()), id: \.offset) { _, height in
                    Capsule()
                        .fill(KoppiColor.violet)
                        .frame(width: 4, height: reduceMotion ? CGFloat(height) : CGFloat(height) * (0.35 + 0.65 * capture.level))
                }
            }
            .frame(height: 56)
            .animation(.linear(duration: 0.1), value: capture.level)
            .accessibilityHidden(true)
            Text(capture.isFinalizing ? "Finishing…" : capture.isListening ? "Listening…" : "Starting…")
                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.accent)
        }
        .padding(.top, Space.xxxl * 2)

        Text(verbatim: capture.transcript)
            .font(.medeo(28, weight: .semibold, relativeTo: .title))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 200)

        VStack(spacing: Space.m) {
            Button { capture.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)
                    .frame(width: 96, height: 96)
                    .background(KoppiColor.violet, in: Circle())
                    .shadow(color: KoppiColor.violet.opacity(0.45), radius: 14, y: 8)
            }
            .buttonStyle(.plain)
            .disabled(!capture.isListening || capture.isFinalizing)
            .accessibilityLabel(Text("Stop recording"))
            caption("Tap to finish")
            Text(verbatim: [VoiceLanguage.name(for: capture.recognitionLocale.identifier, in: locale),
                            card?.name, currencyCode].compactMap { $0 }.joined(separator: " · "))
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
    }

    // MARK: Review

    @ViewBuilder
    private var review: some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(items.count == 1 ? "1 payment" : "\(items.count) payments")
                    .font(.medeo(22, weight: .semibold, relativeTo: .title2))
                Text(verbatim: summary)
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
            }
            Spacer()
            Button(action: record) {
                Image(systemName: "mic")
                    .font(.system(size: 18))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 44, height: 44)
                    .modifier(GlassCircle())
            }
            .buttonStyle(.plain)
            .disabled(card == nil)
            .accessibilityLabel(Text("Record again"))
        }

        if unclear {
            caption("Part of that wasn't clear, so nothing can be saved yet. Fix the text, with commas between payments.")
        } else if cutOff {
            caption("The recording was cut off. Check every payment before saving.")
        }

        if !items.isEmpty {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    row(item)
                    if item.id != items.last?.id {
                        Hairline(color: KoppiColor.rowLine).padding(.leading, 50)
                    }
                }
            }
            .modifier(SayGroup())
        }

        accountRow.modifier(SayGroup())

        if editingText || unclear {
            textBox("Coffee 5, taxi 12")
        } else {
            Button("Edit text", systemImage: "pencil") { editingText = true }
                .font(.medeo(17))
                .tint(KoppiColor.accent)
                .frame(minHeight: 44)
        }
    }

    private func row(_ item: SpokenPayment) -> some View {
        Button { editing = item } label: {
            HStack(spacing: Space.m) {
                Image(systemName: store.categorySymbol(item.category))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.note.isEmpty ? store.categoryName(item.category) : item.note)
                        .font(.medeo(17, weight: .semibold))
                    Text(verbatim: detail(item))
                        .font(.medeo(13, relativeTo: .footnote))
                        .foregroundStyle(KoppiColor.secondary)
                }
                Spacer(minLength: Space.s)
                // Shown even with amounts hidden: this is what is about to be saved.
                Text(verbatim: (item.kind == .moneyIn ? "+" : "") + shown(item.minorUnits))
                    .font(.medeo(17, weight: .semibold))
                    .monospacedDigit()
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            .frame(minHeight: 60)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// Typed or changed words that haven't been read yet. Return works too, but
    /// nobody should have to guess that.
    private var unchecked: Bool {
        !text.trimmingCharacters(in: .whitespaces).isEmpty && (!reviewing || text != readText)
    }

    private var checkButton: some View {
        Button { read(text) } label: {
            Text("Check payments")
                .font(.medeo(17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(KoppiColor.violet, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
        .background(KoppiColor.background)
    }

    private var saveButton: some View {
        Button(action: save) {
            Text(items.count == 1 ? "Save payment" : "Save all \(items.count)")
                .font(.medeo(17, weight: .semibold))
                .foregroundStyle(canSave ? Color.white : KoppiColor.secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(canSave ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canSave)
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
        .background(KoppiColor.background)
    }

    // MARK: Shared pieces

    private var accountRow: some View {
        Menu {
            Picker("Account", selection: $cardID) {
                ForEach(store.activeCards) { card in
                    Text(verbatim: "\(card.name) · \(card.currencyCode)").tag(Optional(card.id))
                }
            }
        } label: {
            menuRow("Account", "creditcard", value: card.map { "\($0.name) · \($0.currencyCode)" } ?? "—")
        }
        .buttonStyle(.plain)
    }

    private var languageRow: some View {
        let current = capture.recognitionLocale.identifier
        let supported = SFSpeechRecognizer.supportedLocales().map(\.identifier)
        var choices = VoiceLanguage.prominentIdentifiers(
            from: supported, selected: current, systemIdentifier: Locale.current.identifier)
        // A region like en-CN takes English's one slot; US English must stay pickable.
        if let us = supported.first(where: { VoiceLanguage.equivalent($0, "en-US") }),
           !choices.contains(where: { VoiceLanguage.equivalent($0, us) }) {
            choices.insert(us, at: 0)
        }
        return Menu {
            Picker("Language", selection: Binding(
                get: { choices.first { VoiceLanguage.equivalent($0, current) } ?? current },
                set: { identifier in
                    voiceIdentifier = identifier
                    capture.selectLocale(Locale(identifier: identifier))
                })) {
                ForEach(choices, id: \.self) { Text(verbatim: VoiceLanguage.name(for: $0, in: locale)).tag($0) }
            }
        } label: {
            menuRow("Language", "globe", value: VoiceLanguage.name(for: current, in: locale))
        }
        .buttonStyle(.plain)
    }

    private func menuRow(_ title: LocalizedStringKey, _ symbol: String, value: String) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol)
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 22)
            Text(title).foregroundStyle(KoppiColor.ink)
            Spacer(minLength: Space.s)
            Text(verbatim: value)
                .foregroundStyle(KoppiColor.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 13))
                .foregroundStyle(KoppiColor.secondary)
        }
        .font(.medeo(17))
        .padding(.horizontal, Space.l)
        .frame(minHeight: 52)
        .contentShape(.rect)
    }

    private func textBox(_ prompt: LocalizedStringKey) -> some View {
        TextField(prompt, text: $text)
            .font(.medeo(17))
            .submitLabel(.done)
            .onSubmit { read(text) }
            .padding(.horizontal, Space.l)
            .frame(minHeight: 52)
            .background(KoppiColor.tappable, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func caption(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.medeo(15, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .multilineTextAlignment(.center)
    }

    // MARK: Words

    private func shown(_ minorUnits: Int) -> String {
        Money(minorUnits: minorUnits, currencyCode: currency).shown(main: store.currencyCode)
    }

    private var summary: String {
        let edit = String(localized: "tap one to edit")
        guard items.allSatisfy({ $0.kind == .moneyOut }), let total else { return edit }
        return "\(shown(total)) " + String(localized: "total") + " · " + edit
    }

    private var total: Int? {
        var sum = 0
        for item in items {
            let (next, overflow) = sum.addingReportingOverflow(item.minorUnits)
            if overflow { return nil }
            sum = next
        }
        return sum
    }

    private func detail(_ item: SpokenPayment) -> String {
        if let repeats = item.repeats, item.kind == .moneyOut {
            return String(localized: "Repeats") + " · " + String(localized: repeats.title).lowercased()
        }
        return store.categoryName(item.category) + " · " + String(localized: "Today")
    }

    // MARK: Actions

    private var canSave: Bool {
        !unclear && !items.isEmpty && card != nil && currency == currencyCode && text == readText
    }

    private func reset() {
        text = ""
        readText = ""
        items = []
        reviewing = false
        unclear = false
        cutOff = false
        editingText = false
    }

    private func record() {
        reset()
        Task { await capture.start() }
    }

    private func finishCapture() {
        // A start that failed leaves the previous session's words behind.
        guard capture.sessionRevision != readSession, !capture.transcript.isEmpty else { return }
        readSession = capture.sessionRevision
        cutOff = capture.needsTranscriptConfirmation
        text = capture.transcript
        read(text)
    }

    private func read(_ sentence: String) {
        guard !sentence.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        currency = currencyCode
        readText = sentence
        let digits = CurrencyInfo.fractionDigits(for: currency)
        let language = capture.recognitionLocale.language.languageCode?.identifier
        let parsed = SpokenPaymentParser.reviewCapture(sentence, fractionDigits: digits, language: language)
        unclear = parsed?.isEmpty != false
        // Show what could be read, but never save part of a sentence.
        let found = parsed ?? SpokenPaymentParser.chunks(of: sentence, trimmingPunctuation: false).flatMap {
            SpokenPaymentParser.reviewCapture($0, fractionDigits: digits, language: language) ?? []
        }
        items = SpokenPayment.preservingCategories(from: items, in: found)
        reviewing = true
        editingText = false
    }

    private func changeCurrency(to new: String) {
        guard reviewing, !currency.isEmpty, new != currency else { return }
        if let same = SpokenPayment.reinterpreting(items, from: CurrencyInfo.fractionDigits(for: currency),
                                                   to: CurrencyInfo.fractionDigits(for: new)) {
            items = same
            currency = new
        } else {
            read(text)
        }
    }

    private func save() {
        guard canSave, let id = card?.id, let generation else { return }
        let before = Set(store.payments.map(\.id))
        guard store.saveReviewedSpoken(items, cardID: id, reviewedCurrency: currency,
                                       ledgerGeneration: generation) else {
            saveFailed = true
            return
        }
        // One plain payment gets the same Undo as Type. A batch or a new bill doesn't.
        if items.count == 1, items[0].repeats == nil,
           let payment = store.payments.first(where: { !before.contains($0.id) }) {
            store.offerUndo(.saved(payment))
        }
        saved += 1
        dismiss()
    }
}

/// Fixes one heard payment before it is saved. `done(nil)` removes it.
private struct SpokenEditView: View {
    let currencyCode: String
    let done: (SpokenPayment?) -> Void

    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var item: SpokenPayment
    @State private var amount: String

    init(item: SpokenPayment, currencyCode: String, done: @escaping (SpokenPayment?) -> Void) {
        self.currencyCode = currencyCode
        self.done = done
        _item = State(initialValue: item)
        let value = Money(minorUnits: item.minorUnits, currencyCode: currencyCode).decimalValue
        _amount = State(initialValue: value.formatted(.number.grouping(.never)))
    }

    private var units: Int? {
        guard let value = Decimal(string: amount, locale: .current),
              let money = Money.checked(major: value, currencyCode: currencyCode),
              money.minorUnits > 0 else { return nil }
        return money.minorUnits
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("Name", text: $item.note).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Amount") {
                        TextField("Amount", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker("Category", selection: $item.category) {
                        ForEach(store.categories(isIncome: item.kind == .moneyIn)) {
                            Text(verbatim: store.categoryName($0)).tag($0)
                        }
                    }
                }
                .modifier(SettingsRowStyle())
                Section {
                    Button("Remove", role: .destructive) {
                        done(nil)
                        dismiss()
                    }
                }
                .modifier(SettingsRowStyle())
            }
            .font(.medeo(17))
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .tint(KoppiColor.accent)
            .navigationTitle("Edit payment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") {
                        guard let units else { return }
                        item.minorUnits = units
                        done(item)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(KoppiColor.violet)
                    .disabled(units == nil)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct SayGroup: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Color(light: 0xF8F8F9, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(KoppiColor.tappable, in: Circle())
        }
    }
}

#Preview {
    SayView()
        .environment(MoneyStore.designDemo())
}
