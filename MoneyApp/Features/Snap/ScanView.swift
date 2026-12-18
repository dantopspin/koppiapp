import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import VisionKit

/// Scan it: photograph or pick a receipt, check what was read, save.
/// Read on the phone. Nothing is written until Save.
struct ScanView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL

    private enum Phase { case start, reading, review }
    private enum Problem: Equatable {
        case cameraDenied, cameraFailed, multiplePages, saveFailed(String)
    }

    @State private var phase = Phase.start
    @State private var unreadable = false
    @State private var failure = ""
    @State private var reading: ReceiptReading?
    @State private var photo: Data?
    @State private var photoItem: PhotosPickerItem?
    @State private var cameraRequest: ReceiptCameraRequest?
    @State private var cameraOutcome: ReceiptCameraOutcome?
    @State private var scanTask: Task<Void, Never>?
    @State private var merchant = ""
    @State private var amount = ""
    @State private var date = Date.now
    @State private var category = SpendCategory.groceries
    @State private var cardID: Card.ID?
    @State private var generation: UUID?
    @State private var choosingPhoto = false
    @State private var typing = false
    @State private var problem: Problem?
    @State private var confirmingDuplicate = false
    @State private var saving = false
    @State private var saved = 0
    @State private var typingTotal = false
    @FocusState private var editingAmount: Bool

    private var card: Card? {
        let chosen = cardID.flatMap { store.card(id: $0) } ?? store.defaultCard
        return chosen?.isActive == true ? chosen : nil
    }

    private var currencyCode: String { card?.currencyCode ?? store.currencyCode }

    private var total: Money? {
        guard let value = Decimal(string: amount, locale: .current),
              let money = Money.checked(major: value, currencyCode: currencyCode),
              money.minorUnits > 0 else { return nil }
        return money
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.l) {
                    switch phase {
                    case .start: start
                    case .reading: progress
                    case .review: review
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.bottom, Space.xxl)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle(phase == .review ? "Review" : "Scan it")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
                if phase == .review {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Change receipt photo", systemImage: "doc.viewfinder") { reset() }
                            .tint(KoppiColor.accent)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        editingAmount = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if phase == .review { saveButton }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(phase == .review)
        .photosPicker(isPresented: $choosingPhoto, selection: $photoItem, matching: .images)
        .fullScreenCover(item: $cameraRequest, onDismiss: consumeCameraOutcome) { request in
            Group {
                switch request.mode {
                case .photo: ReceiptPhotoCamera { finishCamera(request, $0) }
                case .document: ReceiptDocumentCamera { finishCamera(request, $0) }
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $typing) { AddPaymentView(currencyCode: store.currencyCode) }
        .alert(problemTitle, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
               presenting: problem) { current in
            if current == .cameraDenied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { current in
            switch current {
            case .cameraDenied: Text("Turn on camera access in Settings, or choose a photo instead.")
            case .cameraFailed: Text("Try again, or choose a photo instead.")
            case .multiplePages: Text("Scan one receipt at a time. Nothing was saved.")
            case .saveFailed(let message): Text(verbatim: message)
            }
        }
        .confirmationDialog("This may already be saved", isPresented: $confirmingDuplicate, titleVisibility: .visible) {
            Button("Save anyway") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A payment with the same amount is already on this account that day.")
        }
        .haptic(.success, trigger: saved)
        .onChange(of: editingAmount) { _, focused in if !focused { typingTotal = false } }
        .onAppear { if cardID == nil { cardID = store.defaultCard?.id } }
        .onDisappear { scanTask?.cancel() }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            read { try await item.loadTransferable(type: Data.self) }
        }
        .onChange(of: currencyCode) { _, new in
            // A figure read in one currency must not be saved in another.
            guard phase == .review, let reading else { return }
            amount = prefill(reading, in: new)
        }
    }

    // MARK: Start

    @ViewBuilder
    private var start: some View {
        VStack(spacing: Space.s) {
            Button(action: capture) {
                Image(systemName: "doc.viewfinder")
                    .font(.system(size: 36))
                    .foregroundStyle(KoppiColor.accent)
                    .frame(width: 96, height: 96)
                    .modifier(GlassCircle())
            }
            .buttonStyle(.plain)
            .disabled(card == nil)
            .accessibilityLabel(Text("Open scanner"))
            .padding(.bottom, Space.s)
            Text("Tap to scan").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            caption(card == nil ? "Add a card first." : "We pick out the shop, total and date.")
        }
        .padding(.top, Space.xxxl + Space.l)
        .padding(.bottom, Space.l)

        if unreadable {
            VStack(spacing: Space.xs) {
                caption("I couldn't read that. Try a flatter, brighter photo, or type it.")
                Button("Type it instead") { typing = true }
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .tint(KoppiColor.accent)
                    .frame(minHeight: 44)
                #if DEBUG
                Text(verbatim: failure)
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)
                    .multilineTextAlignment(.center)
                #endif
            }
        }

        VStack(spacing: 0) {
            // The Simulator has no camera.
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                sourceRow("Take a photo", "camera") { openCamera(.photo) }
                Hairline(color: KoppiColor.rowLine).padding(.leading, 50)
            }
            sourceRow("Choose a photo or screenshot", "photo") { choosingPhoto = true }
        }
        .modifier(CaptureGroup())
        .disabled(card == nil)

        privacyNote
    }

    private func sourceRow(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            row(title, symbol) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KoppiColor.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var privacyNote: some View {
        Text("Read on your iPhone. Nothing is uploaded.")
            .font(.medeo(13, relativeTo: .footnote))
            .foregroundStyle(KoppiColor.secondary)
            .multilineTextAlignment(.center)
    }

    // MARK: Reading

    @ViewBuilder
    private var progress: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "doc.viewfinder")
                .font(.system(size: 36))
                .foregroundStyle(KoppiColor.accent)
                .frame(width: 96, height: 96)
                .modifier(GlassCircle())
                .accessibilityHidden(true)
                .padding(.bottom, Space.l)
            ProgressView()
            Text("Reading your receipt…").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            privacyNote
        }
        .padding(.top, Space.xxxl * 4)
    }

    // MARK: Review

    @ViewBuilder
    private var review: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Receipt total")
                .font(.medeo(15, relativeTo: .subheadline))
                .foregroundStyle(KoppiColor.secondary)
            HStack(spacing: Space.s) {
                if typingTotal || editingAmount || total == nil {
                    TextField("Total", text: $amount)
                        .keyboardType(.decimalPad)
                        .focused($editingAmount)
                        // The field has to exist before it can take focus.
                        .onAppear { if typingTotal { editingAmount = true } }
                        .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                } else if let total {
                    Text(verbatim: total.shown(main: store.currencyCode))
                        .font(.medeo(48, weight: .semibold, relativeTo: .largeTitle))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Edit total", systemImage: "pencil") {
                    typingTotal = true
                    editingAmount = true
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 20))
                .tint(KoppiColor.accent)
                .frame(width: 44, height: 44)
            }
            ForEach(warnings, id: \.self) { warning in
                Label(LocalizedStringKey(warning), systemImage: "exclamationmark.triangle")
                    .font(.medeo(13, relativeTo: .footnote))
            }
        }
        .padding(Space.l)
        .background(KoppiColor.violet.opacity(0.14), in: RoundedRectangle(cornerRadius: 24, style: .continuous))

        VStack(spacing: 0) {
            row("Shop", "storefront") {
                TextField("Shop", text: $merchant)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(KoppiColor.secondary)
            }
            divider
            Menu {
                Picker("Account", selection: $cardID) {
                    ForEach(store.activeCards) { card in
                        Text(verbatim: "\(card.name) · \(card.currencyCode)").tag(Optional(card.id))
                    }
                }
            } label: {
                row("Account", "creditcard") { menuValue(card.map { "\($0.name) · \($0.currencyCode)" } ?? "—") }
            }
            .buttonStyle(.plain)
            divider
            HStack(spacing: Space.m) {
                icon("calendar")
                DatePicker("Date", selection: $date, in: ...store.now, displayedComponents: .date)
                    .tint(KoppiColor.accent)
            }
            .font(.medeo(17))
            .padding(.horizontal, Space.l)
            .frame(minHeight: 52)
            divider
            Menu {
                Picker("What for", selection: $category) {
                    ForEach(store.categories(isIncome: false)) {
                        Label(store.categoryName($0), systemImage: store.categorySymbol($0)).tag($0)
                    }
                }
            } label: {
                row("What for", store.categorySymbol(category)) { menuValue(store.categoryName(category)) }
            }
            .buttonStyle(.plain)
        }
        .modifier(CaptureGroup())

        if let breakdown = reading?.breakdown, reading?.currencyCode == nil || reading?.currencyCode == currencyCode,
           total?.minorUnits == breakdown.total {
            DisclosureGroup("Receipt breakdown") {
                VStack(spacing: Space.s) {
                    line("Subtotal", breakdown.subtotal)
                    if breakdown.tax > 0 { line("Tax", breakdown.tax) }
                    if breakdown.discount > 0 { line("Discount", breakdown.discount) }
                    line("Total", breakdown.total)
                }
                .padding(.top, Space.m)
            }
            .font(.medeo(17))
            .tint(KoppiColor.accent)
            .padding(Space.l)
            .modifier(CaptureGroup())
        }
    }

    private var warnings: [String] {
        guard let reading else { return [] }
        var all: [String] = []
        if let code = reading.currencyCode, code != currencyCode {
            all.append("The receipt is in another currency. Enter what you were charged.")
        } else if !reading.isTotalConfident {
            all.append("Check the total before saving.")
        }
        if reading.dateIsAmbiguous { all.append("Check the date before saving.") }
        return all
    }

    private var saveButton: some View {
        let ready = total != nil && card != nil && !saving
        return Button {
            guard let total, let card else { return }
            if store.receiptMatches(amount: total, cardID: card.id, date: date).isEmpty {
                save()
            } else {
                confirmingDuplicate = true
            }
        } label: {
            Text("Save payment")
                .font(.medeo(17, weight: .semibold))
                .foregroundStyle(ready ? Color.white : KoppiColor.secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(ready ? KoppiColor.violet : KoppiColor.tappable, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
        .background(KoppiColor.background)
    }

    // MARK: Shared pieces

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(KoppiColor.accent)
            .frame(width: 22)
    }

    private func row(_ title: LocalizedStringKey, _ symbol: String,
                     @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: Space.m) {
            icon(symbol)
            Text(title)
            Spacer(minLength: Space.s)
            trailing()
        }
        .font(.medeo(17))
        .padding(.horizontal, Space.l)
        .frame(minHeight: 52)
        .contentShape(.rect)
    }

    private func menuValue(_ value: String) -> some View {
        HStack(spacing: Space.s) {
            Text(verbatim: value).lineLimit(1).minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 13))
        }
        .foregroundStyle(KoppiColor.secondary)
    }

    private var divider: some View {
        Hairline(color: KoppiColor.rowLine).padding(.leading, 50)
    }

    private func line(_ title: LocalizedStringKey, _ minorUnits: Int) -> some View {
        HStack {
            Text(title).foregroundStyle(KoppiColor.secondary)
            Spacer()
            Text(verbatim: Money(minorUnits: minorUnits, currencyCode: currencyCode).shown(main: store.currencyCode))
                .monospacedDigit()
        }
        .font(.medeo(15, relativeTo: .subheadline))
        .foregroundStyle(KoppiColor.ink)
    }

    private func caption(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.medeo(15, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .multilineTextAlignment(.center)
    }

    // MARK: Actions

    private func capture() {
        if VNDocumentCameraViewController.isSupported {
            openCamera(.document)
        } else if UIImagePickerController.isSourceTypeAvailable(.camera) {
            openCamera(.photo)
        } else {
            choosingPhoto = true
        }
    }

    private func openCamera(_ mode: ReceiptCameraRequest.Mode) {
        Task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: break
            case .notDetermined:
                guard await AVCaptureDevice.requestAccess(for: .video) else { problem = .cameraDenied; return }
            default:
                problem = .cameraDenied
                return
            }
            cameraRequest = ReceiptCameraRequest(mode: mode)
        }
    }

    private func finishCamera(_ request: ReceiptCameraRequest, _ outcome: ReceiptCameraOutcome) {
        guard request.matches(cameraRequest) else { return }
        cameraOutcome = outcome
        cameraRequest = nil
    }

    /// Runs after the camera has gone, so nothing is presented over it.
    private func consumeCameraOutcome() {
        guard let outcome = cameraOutcome else { return }
        cameraOutcome = nil
        switch outcome {
        case .image(let data): read { data }
        case .cancelled: break
        case .failed: problem = .cameraFailed
        case .multiplePages: problem = .multiplePages
        }
    }

    private func reset() {
        scanTask?.cancel()
        editingAmount = false
        typingTotal = false
        reading = nil
        photo = nil
        unreadable = false
        phase = .start
    }

    private func read(_ load: @escaping @MainActor () async throws -> Data?) {
        reset()
        phase = .reading
        let code = currencyCode
        scanTask = Task {
            do {
                guard let data = try await load() else { throw CocoaError(.fileReadCorruptFile) }
                let result = try await ReceiptReader.read(imageData: data, fractionDigits: CurrencyInfo.fractionDigits(for: code))
                guard !Task.isCancelled else { return }
                guard result.reading.total != nil || result.reading.merchant != nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                show(result.reading, photo: result.attachment)
            } catch {
                guard !Task.isCancelled else { return }
                failure = String(describing: error)
                unreadable = true
                phase = .start
            }
        }
    }

    private func show(_ result: ReceiptReading, photo data: Data) {
        reading = result
        photo = data
        merchant = result.merchant ?? ""
        amount = prefill(result, in: currencyCode)
        date = result.date ?? store.refreshTransactionClock()
        category = MerchantRule.match(note: merchant, kind: .moneyOut, rules: store.merchantRules)
            ?? ReceiptParser.suggestedCategory(merchant: merchant)
        generation = store.ledgerGeneration
        phase = .review
    }

    /// Empty when the receipt names a different currency: that figure isn't what
    /// left this account. A bare "$" names none, so it is kept and flagged.
    private func prefill(_ result: ReceiptReading, in code: String) -> String {
        guard let total = result.total, result.currencyCode.map({ $0 == code }) != false else { return "" }
        return Money(minorUnits: total, currencyCode: code).decimalValue.formatted(.number.grouping(.never))
    }

    private func save() {
        guard !saving, let total, let cardID = card?.id, let generation else { return }
        saving = true
        Task {
            defer { saving = false }
            var payment = Payment(amount: total, category: category, cardID: cardID,
                                  note: merchant.trimmingCharacters(in: .whitespaces), date: date)
            if let photo {
                do {
                    payment.attachmentFilename = try await AttachmentStore.saveImageDataAsync(photo, in: store.receiptDirectory)
                } catch {
                    problem = .saveFailed(AppLanguage.localized("Couldn't attach the receipt photo. Try saving again.", locale: locale))
                    return
                }
            }
            guard store.saveReviewedPayment(payment, original: nil, ledgerGeneration: generation) else {
                if let file = payment.attachmentFilename {
                    AttachmentStore.delete(filename: file, in: store.receiptDirectory)
                }
                problem = .saveFailed(AppLanguage.localized("Check the card and amount, then try again.", locale: locale))
                return
            }
            if let file = payment.attachmentFilename { AttachmentStore.releaseInFlight(file) }
            saved += 1
            dismiss()
        }
    }

    private var problemTitle: LocalizedStringKey {
        switch problem {
        case .cameraDenied: "Camera access is off"
        case .cameraFailed: "Couldn't scan"
        case .multiplePages: "One receipt at a time"
        case .saveFailed, nil: "Couldn't save"
        }
    }
}

#if DEBUG
#Preview {
    ScanView()
        .environment(MoneyStore.designDemo())
}
#endif
