import AppIntents
import ActivityKit
import Foundation

/// For the Shortcuts "Transaction" automation (Wallet → When I tap any card):
/// pass the Amount and Merchant, and the payment slides into the Check list
/// (or asks for native system confirmation when the opt-in immediate review
/// prototype is enabled and privacy/eligibility rules allow it).
struct CatchApplePayIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Catch an Apple Pay payment"
    static let description = IntentDescription("Koppi Pro: puts a card payment in the Check list to confirm later. Set up a Wallet transaction automation.")
    static let isDiscoverable = true

    /// Text, not a number: Wallet sends the amount formatted with its currency,
    /// and sometimes empty. Optional so an empty value still reaches `perform()`.
    @Parameter(title: "Amount")
    var amountText: String?

    @Parameter(title: "Merchant")
    var merchant: String?

    /// Only needed when the amount text does not say which currency it is.
    @Parameter(title: "Currency code", description: "For example EUR. Usually read from the amount.")
    var currencyCode: String?

    @Parameter(title: "Card name", description: "Pass Card or Pass from the transaction. Name the card the same in Koppi.")
    var cardName: String?

    /// Optional user-configured account hint, not a Wallet data availability claim.
    @Parameter(title: "Card last four", description: "Optional: enter only the last four digits of the card selected in your automation.")
    var cardLastFour: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Catch \(\.$amountText) at \(\.$merchant)") {
            \.$currencyCode
            \.$cardName
            \.$cardLastFour
        }
    }

    enum ConfirmationOutcome: Sendable {
        case confirmed
        case cancelled
        case presentationUnavailable
        case failed(Error)
    }

    enum ExecutionOutcome: Equatable, Sendable {
        case loggedImmediately(Payment.ID)
        case deduplicatedImmediate
        case queuedForCheckList
        case cancelled
    }

    @MainActor
    static func authorizeCapture(lookup: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() }) async throws {
        try await PurchaseManager.requireActivePro(lookup: lookup)
    }

    @MainActor
    static func isReady(
        in store: MoneyStore,
        hasFinishedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasFinishedOnboarding")
    ) -> Bool {
        hasFinishedOnboarding && !store.isWriteBlocked && !store.cards.isEmpty
    }

    /// Classifies errors thrown by `AppIntent.requestConfirmation` so explicit
    /// user cancellation never falls back to silent logging and arbitrary errors
    /// are never treated as consent.
    static func classifyConfirmationError(_ error: Error) -> ConfirmationOutcome {
        if error is CancellationError { return .cancelled }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return .cancelled
        }
        let lowerDesc = String(describing: error).lowercased()
        if lowerDesc.contains("usercancelled") || lowerDesc.contains("user cancelled") || lowerDesc.contains("cancel") {
            return .cancelled
        }
        if lowerDesc.contains("unsupported") || lowerDesc.contains("notavailable") || lowerDesc.contains("no interface") || lowerDesc.contains("cannot present") {
            return .presentationUnavailable
        }
        return .failed(error)
    }

    // The old visual confirmation snippet is intentionally not migrated.
    // Until the destination provides its own confirmation UI, fall back to
    // the reviewed queue rather than committing without explicit consent.
    nonisolated private func presentConfirmation(
        proposal: MoneyStore.ApplePayProposal,
        categoryName: String,
        locale: Locale
    ) async -> ConfirmationOutcome {
        .presentationUnavailable
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = MoneyStore.shared
        let generation = store.ledgerGeneration
        do {
            let outcome = try await Self.captureWallet(
                amountText: amountText,
                merchant: merchant,
                currencyCode: currencyCode,
                cardName: cardName,
                cardLastFour: cardLastFour,
                store: store,
                confirmPrompt: { proposal, categoryName, locale in
                    await self.presentConfirmation(proposal: proposal, categoryName: categoryName, locale: locale)
                }
            )
            if outcome != .cancelled { ApplePayCaptureLog.record(succeeded: true) }
            if outcome == .queuedForCheckList {
                await KoppiPulse.afterCapture(store: store, generation: generation)
            }
        } catch {
            // Data erased or replaced mid-run: nothing to report.
            guard generation == store.ledgerGeneration else { throw error }
            ApplePayCaptureLog.record(succeeded: false)
            guard await ApplePayCaptureLog.notifyFailure() else { throw error }
        }
        return .result()
    }

    /// Reads the Wallet text values, then runs the shared capture path.
    @MainActor
    static func captureWallet(
        amountText: String?,
        merchant: String?,
        currencyCode: String?,
        cardName: String?,
        cardLastFour: String?,
        store: MoneyStore,
        defaults: UserDefaults = .standard,
        captureDate: Date = .now,
        locale: Locale = .current,
        hasFinishedOnboarding: @MainActor () -> Bool = { UserDefaults.standard.bool(forKey: "hasFinishedOnboarding") },
        isPro: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() },
        confirmPrompt: @MainActor (MoneyStore.ApplePayProposal, String, Locale) async -> ConfirmationOutcome
    ) async throws -> ExecutionOutcome {
        func clean(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let name = clean(cardName)
        let lastFour = clean(cardLastFour)
        let explicit = clean(currencyCode)?.uppercased()

        let byLastFour = lastFour.map { hint in store.activeCards.filter { $0.lastFour == hint } } ?? []
        let byName = name.map { wanted in
            store.activeCards.filter {
                $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
        } ?? []
        let card = byLastFour.count == 1 ? byLastFour.first : byName.count == 1 ? byName.first : store.defaultCard

        guard let amountText, let money = WalletAmount.parse(
            amountText,
            explicitCurrency: explicit,
            cardCurrency: card?.currencyCode ?? store.currencyCode,
            regionCurrency: locale.currency?.identifier,
            locale: locale
        ) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }

        return try await execute(
            amount: 0,
            walletMoney: money,
            merchant: clean(merchant) ?? "Apple Pay",
            currencyCode: money.currencyCode,
            cardName: name,
            cardLastFour: lastFour,
            store: store,
            defaults: defaults,
            captureDate: captureDate,
            hasFinishedOnboarding: hasFinishedOnboarding,
            isPro: isPro,
            isAppLocked: { AppLock.shared.isLocked },
            isBalanceMasked: { defaults.bool(forKey: "today.maskBalances") },
            confirmPrompt: confirmPrompt
        )
    }

    /// Testable end-to-end execution boundary shared by live `perform()` and unit tests.
    @MainActor
    static func execute(
        amount: Double,
        formattedAmount: String? = nil,
        decimalSeparator: String? = nil,
        walletMoney: Money? = nil,
        merchant: String,
        currencyCode: String?,
        cardName: String? = nil,
        cardLastFour: String? = nil,
        store: MoneyStore,
        defaults: UserDefaults = .standard,
        captureDate: Date = .now,
        prototypeSupported: Bool? = nil,
        hasFinishedOnboarding: @MainActor () -> Bool = { UserDefaults.standard.bool(forKey: "hasFinishedOnboarding") },
        isPro: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() },
        isAppLocked: @MainActor () -> Bool = { AppLock.shared.isLocked },
        isBalanceMasked: @MainActor () -> Bool = { UserDefaults.standard.bool(forKey: "today.maskBalances") },
        confirmPrompt: @MainActor (MoneyStore.ApplePayProposal, String, Locale) async -> ConfirmationOutcome
    ) async throws -> ExecutionOutcome {
        let generation = store.ledgerGeneration
        try await Self.authorizeCapture(lookup: isPro)
        guard generation == store.ledgerGeneration else { throw CocoaError(.userCancelled) }
        guard !store.isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
        guard Self.isReady(in: store, hasFinishedOnboarding: hasFinishedOnboarding()) else {
            throw CocoaError(.featureUnsupported)
        }
        guard captureDate.timeIntervalSinceReferenceDate.isFinite else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let typed = currencyCode?.trimmingCharacters(in: .whitespaces).uppercased()
        if let typed, !typed.isEmpty, !Locale.commonISOCurrencyCodes.contains(typed) {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let suffix = cardLastFour?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let suffix, !suffix.isEmpty,
           (suffix.utf8.count != 4 || !suffix.utf8.allSatisfy({ (48...57).contains($0) })) {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let hint = suffix?.isEmpty == false ? suffix : nil
        let explicitCode = typed?.isEmpty == false ? typed : nil
        let code: String
        if let explicitCode {
            code = explicitCode
        } else if let hint {
            // Never use the default account's currency for an unmatched card hint.
            let matches = store.activeCards.filter { $0.lastFour == hint }
            guard matches.count == 1, let match = matches.first else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            code = match.currencyCode
        } else {
            code = store.defaultCard?.currencyCode ?? store.currencyCode
        }
        let money: Money
        if let walletMoney {
            guard walletMoney.minorUnits > 0 else { throw CocoaError(.validationMissingMandatoryProperty) }
            money = walletMoney
        } else if let formattedAmount {
            // Text capture always requires an explicit currency and number convention.
            guard explicitCode != nil, let decimalSeparator,
                  let parsed = FormattedCaptureAmount.parse(formattedAmount, currencyCode: code, decimalSeparator: decimalSeparator) else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            money = parsed
        } else {
            // Retain the existing numeric Wallet automation contract.
            guard amount.isFinite, amount > 0,
                  let decimal = Decimal(string: String(amount), locale: Locale(identifier: "en_US_POSIX")),
                  let parsed = Money.checked(major: decimal, currencyCode: code), parsed.minorUnits > 0 else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            money = parsed
        }
        let cleanedMerchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        // Validate before refreshing or rolling the financial clock.
        store.refreshTransactionClock()
        store.now = captureDate
        store.rollCyclesIfNeeded()

        let mode = ApplePayReviewMode.effectiveMode(
            defaults: defaults,
            isAppLocked: isAppLocked(),
            isBalanceMasked: isBalanceMasked(),
            prototypeSupported: prototypeSupported
        )

        // Account-hinted captures use the normal reviewed queue. The immediate
        // prototype does not yet bind and revalidate the hint across its await.
        if formattedAmount == nil, cardName == nil, hint == nil, mode == .reviewImmediately,
           let proposal = store.proposeApplePayCapture(amount: money, merchant: cleanedMerchant, at: captureDate),
           proposal.canConfirmImmediately {
            let locale = AppLanguage.activeEffectiveLocale(defaults: defaults)
            let categoryName = store.categoryName(proposal.suggestedCategory, locale: locale)
            let confirmation = await confirmPrompt(proposal, categoryName, locale)

            switch confirmation {
            case .failed(let error):
                throw error
            case .cancelled, .presentationUnavailable:
                // The money is already spent, so Cancel only declines adding it now.
                // It stays in the Check list, where it can still be deleted.
                // Revalidate authorization & readiness before queueing.
                try await Self.authorizeCapture(lookup: isPro)
                guard generation == store.ledgerGeneration else { return .cancelled }
                guard !store.isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
                guard Self.isReady(in: store, hasFinishedOnboarding: hasFinishedOnboarding()) else {
                    throw CocoaError(.featureUnsupported)
                }
                return try queueSilently(money: money, merchant: cleanedMerchant, cardName: cardName, cardLastFour: hint, captureDate: captureDate, store: store)
            case .confirmed:
                // Revalidate Pro, readiness, lock/masking, account eligibility, and duplicate status after await.
                try await Self.authorizeCapture(lookup: isPro)
                guard generation == store.ledgerGeneration else { return .cancelled }
                guard !store.isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
                guard Self.isReady(in: store, hasFinishedOnboarding: hasFinishedOnboarding()) else {
                    throw CocoaError(.featureUnsupported)
                }
                if isAppLocked() || isBalanceMasked() {
                    return try queueSilently(money: money, merchant: cleanedMerchant, cardName: cardName, cardLastFour: hint, captureDate: captureDate, store: store)
                }
                switch store.commitImmediateApplePay(proposal: proposal) {
                case .committed(let paymentID):
                    return .loggedImmediately(paymentID)
                case .alreadyRecorded:
                    return .deduplicatedImmediate
                case .ineligible:
                    return try queueSilently(money: money, merchant: cleanedMerchant, cardName: cardName, cardLastFour: hint, captureDate: captureDate, store: store)
                case .writeFailed:
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }

        return try queueSilently(money: money, merchant: cleanedMerchant, cardName: cardName, cardLastFour: hint, captureDate: captureDate, store: store)
    }

    @MainActor
    private static func queueSilently(
        money: Money,
        merchant: String,
        cardName: String?,
        cardLastFour: String?,
        captureDate: Date,
        store: MoneyStore
    ) throws -> ExecutionOutcome {
        let priorCheckItems = store.checkItems
        let priorPlan = store.plan
        let priorBills = store.bills
        guard store.catchPayment(
            amount: money,
            merchant: merchant,
            cardLastFour: cardLastFour,
            cardName: cardName,
            at: captureDate,
            persistImmediately: false
        ) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        do {
            // Keep mutation, durable write and rollback in one actor turn.
            try store.commitDurably()
        } catch {
            store.checkItems = priorCheckItems
            store.plan = priorPlan
            store.bills = priorBills
            throw error
        }
        return .queuedForCheckList
    }
}


/// Strict, bounded text entry for explicitly configured Shortcuts automations.
/// Deliberately limited to established storage precisions until the ISO migration.
/// The supplied currency and decimal convention are never inferred from a symbol.
enum FormattedCaptureAmount {
    private static let supportedCodes: Set<String> = [
        "USD", "CAD", "AUD", "NZD", "SGD", "HKD", "EUR", "GBP", "CHF",
        "KZT", "RUB", "CNY", "JPY", "KRW", "VND", "INR", "AED", "SAR",
        "KWD", "BHD", "OMR", "JOD", "TND", "IQD", "LYD"
    ]

    private static func symbol(for code: String) -> String? {
        switch code {
        case "USD", "CAD", "AUD", "NZD", "SGD", "HKD": "$"
        case "EUR": "€"
        case "GBP": "£"
        case "KZT": "₸"
        case "RUB": "₽"
        case "CNY", "JPY": "¥"
        case "KRW": "₩"
        case "VND": "₫"
        case "INR": "₹"
        default: nil
        }
    }

    static func parse(_ text: String, currencyCode: String, decimalSeparator: String) -> Money? {
        guard text.utf8.count <= 128, supportedCodes.contains(currencyCode),
              decimalSeparator == "." || decimalSeparator == "," else { return nil }
        var body = text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{FFE5}", with: "¥")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = [currencyCode] + (symbol(for: currencyCode).map { [$0] } ?? [])
        // Accept at most one matching currency affix; mismatched/repeated ones fail the digit grammar.
        for token in tokens {
            if body.hasPrefix(token) {
                body = String(body.dropFirst(token.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            if body.hasSuffix(token) {
                body = String(body.dropLast(token.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let pieces = body.components(separatedBy: decimalSeparator)
        let digits = CurrencyInfo.fractionDigits(for: currencyCode)
        guard pieces.count == 1 || (pieces.count == 2 && digits > 0) else { return nil }

        func asciiDigits(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }

        let punctuation = decimalSeparator == "." ? "," : "."
        let whole = pieces[0]
        let grouping = whole.contains(punctuation) ? punctuation : " "
        let groups = whole.components(separatedBy: grouping)
        guard groups.allSatisfy(asciiDigits) else { return nil }
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let wholeDigits = groups.joined()
        guard wholeDigits.count <= AmountInput.maxWholeDigits else { return nil }
        let fraction = pieces.count == 2 ? pieces[1] : ""
        if pieces.count == 2 {
            guard asciiDigits(fraction), fraction.count <= digits else { return nil }
        }
        // Build the exact integer directly. No floating-point conversion or rounding.
        let minorText = wholeDigits + fraction + String(repeating: "0", count: digits - fraction.count)
        guard let units = Int(minorText), units > 0 else { return nil }
        return Money(minorUnits: units, currencyCode: currencyCode)
    }
}

/// Optional separate action. Existing numeric Wallet automations remain unchanged.
/// The text path always queues for explicit review, even when immediate review is enabled.
struct CatchFormattedApplePayIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Catch a formatted card payment"
    static let description = IntentDescription("Koppi Pro: enter the formatted amount, currency code and decimal separator for review in the Check list.")
    static let isDiscoverable = false

    @Parameter(title: "Amount")
    var amountText: String

    @Parameter(title: "Currency code")
    var currencyCode: String

    @Parameter(title: "Decimal separator", description: "Enter a dot or comma used for decimals in the input.")
    var decimalSeparator: String

    @Parameter(title: "Merchant")
    var merchant: String

    @Parameter(title: "Card last four")
    var cardLastFour: String?

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = MoneyStore.shared
        let generation = store.ledgerGeneration
        let result = try await CatchApplePayIntent.execute(
            amount: 0, formattedAmount: amountText, decimalSeparator: decimalSeparator,
            merchant: merchant, currencyCode: currencyCode, cardLastFour: cardLastFour,
            store: store, confirmPrompt: { _, _, _ in .cancelled }
        )
        if result == .queuedForCheckList {
            await KoppiPulse.afterCapture(store: store, generation: generation)
        }
        return .result()
    }
}
