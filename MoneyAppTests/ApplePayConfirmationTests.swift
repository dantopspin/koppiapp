import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct ApplePayConfirmationTests {
    private struct DiskFull: Error {}
    private struct UnexpectedError: Error {}

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "ApplePayConfirmationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeStore(
        cards: [Card]? = nil,
        failingWrites: Bool = false
    ) -> MoneyStore {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let main = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 200_000, isSpendable: true)
        let plan = SpendingPlan(
            limit: Money(minorUnits: 150_000, currencyCode: "USD"),
            start: now,
            end: cal.date(byAdding: .day, value: 14, to: now)!,
            cycleOpeningCash: 200_000
        )
        let snapshot = MoneySnapshot(cards: cards ?? [main], payments: [], bills: [], plan: plan, checkItems: [])
        let writer: SnapshotWriter = failingWrites
            ? SnapshotWriter(save: { _ in throw DiskFull() }, remove: {})
            : SnapshotWriter(save: { _ in }, remove: {})
        return MoneyStore(snapshot: snapshot, now: now, calendar: cal, writer: writer)
    }

    @Test func formattedAmountUsesExplicitCurrencyAndDecimalConvention() {
        let valid: [(String, String, String, Int)] = [
            ("1 250,50 ₸", "KZT", ",", 125_050),
            ("1\u{202F}250,50 ₽", "RUB", ",", 125_050),
            ("1\u{00A0}250,50 EUR", "EUR", ",", 125_050),
            ("1.250,50 €", "EUR", ",", 125_050),
            ("$1,250.50", "USD", ".", 125_050),
            ("$1,250.50", "CAD", ".", 125_050),
            ("¥1,250", "JPY", ".", 1_250),
            ("￥1,250.50", "CNY", ".", 125_050),
            ("KWD 12,500", "KWD", ",", 12_500),
            ("KWD 12,500", "KWD", ".", 12_500_000),
            ("999999999999.99", "USD", ".", 99_999_999_999_999)
        ]
        for (input, code, separator, units) in valid {
            #expect(FormattedCaptureAmount.parse(input, currencyCode: code, decimalSeparator: separator)
                == Money(minorUnits: units, currencyCode: code), "\(input), \(code), \(separator)")
        }
        let invalid: [(String, String, String)] = [
            ("$12.50", "EUR", "."), ("¥12", "USD", "."),
            ("12,500", "USD", ","), ("12.500", "USD", "."),
            ("1,25.50", "USD", "."), ("1 25,50", "KZT", ","),
            ("1,000 000.00", "USD", "."), ("1,,000", "USD", "."),
            ("12.50 USD USD", "USD", "."), ("USD $12.50", "USD", "."),
            ("-12.50", "USD", "."), ("+12.50", "USD", "."),
            ("0", "USD", "."), ("0.00", "USD", "."), ("12.", "USD", "."),
            (".50", "USD", "."), ("12e3", "USD", "."), ("12.5junk", "USD", "."),
            ("1.0", "JPY", "."), ("12", "XXX", "."), ("12", "BIF", "."),
            ("12", "USD", ""), ("12", "USD", ";"),
            ("1000000000000", "USD", "."), (String(repeating: "1", count: 129), "USD", ".")
        ]
        for (input, code, separator) in invalid {
            #expect(FormattedCaptureAmount.parse(input, currencyCode: code, decimalSeparator: separator) == nil,
                    "\(input), \(code), \(separator)")
        }
    }

    @Test func formattedCaptureNeverUsesImmediateConfirmationAndRejectsMissingContext() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore()
        var promptCalls = 0
        func capture(_ text: String, code: String?, separator: String?) async throws -> CatchApplePayIntent.ExecutionOutcome {
            try await CatchApplePayIntent.execute(
                amount: 0, formattedAmount: text, decimalSeparator: separator, merchant: "Cafe",
                currencyCode: code, store: store, defaults: defaults, captureDate: store.now,
                prototypeSupported: true, hasFinishedOnboarding: { true }, isPro: { true },
                isAppLocked: { false }, isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in promptCalls += 1; return .confirmed }
            )
        }
        #expect(try await capture("$1,250.50", code: "USD", separator: ".") == .queuedForCheckList)
        #expect(store.checkItems.first?.amount == Money(minorUnits: 125_050, currencyCode: "USD"))
        for (text, code, separator) in [
            ("12.50", Optional<String>.none, Optional(".")),
            ("12.50", Optional("USD"), Optional<String>.none),
            ("€12.50", Optional("USD"), Optional(".")),
            ("12.500", Optional("USD"), Optional("."))
        ] {
            do {
                _ = try await capture(text, code: code, separator: separator)
                Issue.record("Invalid formatted capture accepted")
            } catch {}
        }
        #expect(promptCalls == 0)
        #expect(store.checkItems.count == 1)
        #expect(store.payments.isEmpty)
    }

    @Test func applePayAccountHintIsConservativeAndRejectsFullNumber() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let usd = Card(name: "Main", currencyCode: "USD", tint: .violet, lastFour: "1234", openingBalance: 100_000)
        let eur = Card(name: "Travel", currencyCode: "EUR", tint: .mint, lastFour: "5678", openingBalance: 100_000)
        let store = makeStore(cards: [usd, eur])
        func capture(_ suffix: String, _ code: String?) async throws -> CatchApplePayIntent.ExecutionOutcome {
            try await CatchApplePayIntent.execute(
                amount: 12.50, merchant: "Cafe", currencyCode: code, cardLastFour: suffix,
                store: store, defaults: defaults, captureDate: store.now, prototypeSupported: true,
                hasFinishedOnboarding: { true }, isPro: { true }, isAppLocked: { false }, isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in
                    Issue.record("Account-hinted capture must use the Check list")
                    return .cancelled
                }
            )
        }
        #expect(try await capture("5678", nil) == .queuedForCheckList)
        let first = try #require(store.checkItems.first)
        #expect(first.suggestedCardID == eur.id)
        #expect(first.amount == Money(minorUnits: 1250, currencyCode: "EUR"))
        #expect(first.needsCardSelection != true)
        #expect(try await capture("9999", "USD") == .queuedForCheckList)
        let second = try #require(store.checkItems.last)
        #expect(second.needsCardSelection == true)
        #expect(!store.bulkConfirmableCheckItems.contains(second))
        for suffix in ["9999", "1234567890123456", "12a4"] {
            do {
                _ = try await capture(suffix, nil)
                Issue.record("Ambiguous or invalid card hint was accepted")
            } catch {}
        }
        #expect(store.checkItems.count == 2)
        #expect(store.payments.isEmpty)
    }

    @Test func preferenceDefaultsToReviewLaterAndRespectsGateAndPrivacy() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(ApplePayReviewMode.stored(defaults: defaults) == .reviewLater)
        #expect(ApplePayReviewMode.effectiveMode(defaults: defaults, isAppLocked: false, isBalanceMasked: false, prototypeSupported: true) == .reviewLater)

        // Invalid raw value migrates safely to .reviewLater
        defaults.set("unknownMode", forKey: ApplePayReviewMode.storageKey)
        #expect(ApplePayReviewMode.stored(defaults: defaults) == .reviewLater)

        // Stored immediate mode requires prototype gate AND unlocked + unmasked state
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        #expect(ApplePayReviewMode.effectiveMode(defaults: defaults, isAppLocked: false, isBalanceMasked: false, prototypeSupported: false) == .reviewLater)
        #expect(ApplePayReviewMode.effectiveMode(defaults: defaults, isAppLocked: true, isBalanceMasked: false, prototypeSupported: true) == .reviewLater)
        #expect(ApplePayReviewMode.effectiveMode(defaults: defaults, isAppLocked: false, isBalanceMasked: true, prototypeSupported: true) == .reviewLater)
        #expect(ApplePayReviewMode.effectiveMode(defaults: defaults, isAppLocked: false, isBalanceMasked: false, prototypeSupported: true) == .reviewImmediately)

        #if DEBUG
        ApplePayReviewMode.persistPrototypeLaunchArgumentIfPresent(
            arguments: ["MoneyApp", "-\(ApplePayReviewMode.prototypeGateKey)", "YES"],
            defaults: defaults
        )
        #expect(ApplePayReviewMode.isImmediateReviewSupported(defaults: defaults))
        ApplePayReviewMode.persistPrototypeLaunchArgumentIfPresent(
            arguments: ["MoneyApp", "-\(ApplePayReviewMode.prototypeGateKey)", "NO"],
            defaults: defaults
        )
        #expect(!ApplePayReviewMode.isImmediateReviewSupported(defaults: defaults))
        #endif
    }

    @Test func reviewLaterQueuesSilentlyWithoutPrompting() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore()
        var prompted = false

        let outcome = try await CatchApplePayIntent.execute(
            amount: 12.50,
            merchant: "Coffee Lab",
            currencyCode: "USD",
            store: store,
            defaults: defaults,
            captureDate: store.now,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, _ in
                prompted = true
                return .confirmed
            }
        )

        #expect(outcome == .queuedForCheckList)
        #expect(!prompted)
        #expect(store.payments.isEmpty)
        #expect(store.checkItems.count == 1)
        #expect(store.checkItems[0].amount.minorUnits == 1250)
    }

    @Test func immediateConfirmationLogsOnceWithNoDuplicateCheckItem() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore()
        let captureDate = store.now
        var observedProposal: MoneyStore.ApplePayProposal?

        let outcome = try await CatchApplePayIntent.execute(
            amount: 8.75,
            merchant: "Starbucks",
            currencyCode: "USD",
            store: store,
            defaults: defaults,
            captureDate: captureDate,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { proposal, _, _ in
                observedProposal = proposal
                // Zero mutations before confirmation completes
                #expect(store.payments.isEmpty)
                #expect(store.checkItems.isEmpty)
                return .confirmed
            }
        )

        #expect(observedProposal?.amount.minorUnits == 875)
        #expect(observedProposal?.captureDate == captureDate)
        if case .loggedImmediately(let id) = outcome {
            #expect(store.payments.count == 1)
            #expect(store.payments[0].id == id)
            #expect(store.payments[0].date == captureDate)
            #expect(store.checkItems.isEmpty)
        } else {
            Issue.record("Expected loggedImmediately, got \(outcome)")
        }

        // Duplicate invocation within dedup window does not record a second expense
        let second = try await CatchApplePayIntent.execute(
            amount: 8.75,
            merchant: "Starbucks",
            currencyCode: "USD",
            store: store,
            defaults: defaults,
            captureDate: captureDate.addingTimeInterval(2),
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, _ in .confirmed }
        )
        #expect(store.payments.count == 1)
        #expect(second == .queuedForCheckList || second == .deduplicatedImmediate)
    }

    @Test func invalidInputsFailBeforePromptIsShown() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore()
        var promptCalls = 0

        for (badAmount, badCurrency) in [(0.0, "USD"), (-5.0, "USD"), (Double.nan, "USD"), (10.0, "ZZZ")] {
            do {
                _ = try await CatchApplePayIntent.execute(
                    amount: badAmount,
                    merchant: "Shop",
                    currencyCode: badCurrency,
                    store: store,
                    defaults: defaults,
                    captureDate: store.now,
                    prototypeSupported: true,
                    hasFinishedOnboarding: { true },
                    isPro: { true },
                    isAppLocked: { false },
                    isBalanceMasked: { false },
                    confirmPrompt: { _, _, _ in
                        promptCalls += 1
                        return .confirmed
                    }
                )
                Issue.record("Expected validation error for (\(badAmount), \(badCurrency))")
            } catch {
                // Expected
            }
        }
        #expect(promptCalls == 0)
        #expect(store.payments.isEmpty)
        #expect(store.checkItems.isEmpty)
    }

    @Test func replacedLedgerDuringPromptCannotReceiveFallbackCapture() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        for confirmation: CatchApplePayIntent.ConfirmationOutcome in [.confirmed, .cancelled, .presentationUnavailable] {
            let store = makeStore()
            var replacementPayments: [Payment] = []
            var replacementInbox: [CheckItem] = []
            let outcome = try await CatchApplePayIntent.execute(
                amount: 15, merchant: "Old ledger fixture", currencyCode: "USD",
                store: store, defaults: defaults, captureDate: store.now, prototypeSupported: true,
                hasFinishedOnboarding: { true }, isPro: { true }, isAppLocked: { false },
                isBalanceMasked: { false }, confirmPrompt: { _, _, _ in
                    store.loadSample()
                    replacementPayments = store.payments
                    replacementInbox = store.checkItems
                    return confirmation
                }
            )
            #expect(outcome == .cancelled)
            #expect(store.payments == replacementPayments)
            #expect(store.checkItems == replacementInbox)
        }
    }

    @Test func cancellationKeepsThePaymentInTheCheckList() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore()

        let outcome = try await CatchApplePayIntent.execute(
            amount: 15.0,
            merchant: "Bakery",
            currencyCode: "USD",
            store: store,
            defaults: defaults,
            captureDate: store.now,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, _ in .cancelled }
        )

        #expect(outcome == .queuedForCheckList)
        #expect(store.payments.isEmpty)
        #expect(store.checkItems.count == 1)
    }

    @Test func entitlementLossDuringPromptAbortsWithoutSaving() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore()
        var proActive = true

        do {
            _ = try await CatchApplePayIntent.execute(
                amount: 20.0,
                merchant: "Pharmacy",
                currencyCode: "USD",
                store: store,
                defaults: defaults,
                captureDate: store.now,
                prototypeSupported: true,
                hasFinishedOnboarding: { true },
                isPro: { proActive },
                isAppLocked: { false },
                isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in
                    proActive = false
                    return .confirmed
                }
            )
            Issue.record("Expected entitlement error after Pro was revoked during prompt")
        } catch {
            #expect(store.payments.isEmpty)
            #expect(store.checkItems.isEmpty)
        }
    }

    @Test func lockMaskingOrArchivedAccountDuringPromptNeverCommitsUnsafely() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)

        // Case 1: App becomes locked during prompt -> falls back to Check list instead of immediate commit
        let store1 = makeStore()
        var locked = false
        let outcome1 = try await CatchApplePayIntent.execute(
            amount: 9.50,
            merchant: "Transit",
            currencyCode: "USD",
            store: store1,
            defaults: defaults,
            captureDate: store1.now,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { locked },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, _ in
                locked = true
                return .confirmed
            }
        )
        #expect(outcome1 == .queuedForCheckList)
        #expect(store1.payments.isEmpty)
        #expect(store1.checkItems.count == 1)

        // Case 2: Target account archived during prompt -> immediate commit rejects archived card
        let main = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 100_000, isSpendable: true)
        let backup = Card(name: "Backup", currencyCode: "USD", tint: .mint, openingBalance: 100_000, isSpendable: true)
        let store2 = makeStore(cards: [main, backup])
        let proposal = try #require(store2.proposeApplePayCapture(amount: Money(minorUnits: 500, currencyCode: "USD"), merchant: "Cafe", at: store2.now))
        #expect(store2.archiveCard(id: proposal.suggestedCardID))
        #expect(store2.commitImmediateApplePay(proposal: proposal) == .ineligible)
        #expect(store2.payments.isEmpty)
    }

    @Test func foreignCurrencyOrUnavailablePresentationAndArbitraryErrorsBehaveSafely() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        defaults.set(AppLanguage.russian.rawValue, forKey: AppLanguage.storageKey)

        // Foreign currency (EUR on USD-only store) skips immediate prompt and queues for Check list
        let store1 = makeStore()
        var prompted = false
        let foreignOutcome = try await CatchApplePayIntent.execute(
            amount: 14.0,
            merchant: "Bistro",
            currencyCode: "EUR",
            store: store1,
            defaults: defaults,
            captureDate: store1.now,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, _ in
                prompted = true
                return .confirmed
            }
        )
        #expect(!prompted)
        #expect(foreignOutcome == .queuedForCheckList)
        #expect(store1.checkItems.count == 1)

        // Presentation unavailable falls back to Check list with stable capture date & active locale passed
        let store2 = makeStore()
        let fixedDate = store2.now.addingTimeInterval(-30)
        var receivedLocale: Locale?
        let unavailableOutcome = try await CatchApplePayIntent.execute(
            amount: 6.0,
            merchant: "Kiosk",
            currencyCode: "USD",
            store: store2,
            defaults: defaults,
            captureDate: fixedDate,
            prototypeSupported: true,
            hasFinishedOnboarding: { true },
            isPro: { true },
            isAppLocked: { false },
            isBalanceMasked: { false },
            confirmPrompt: { _, _, locale in
                receivedLocale = locale
                return .presentationUnavailable
            }
        )
        #expect(receivedLocale?.language.languageCode?.identifier == "ru")
        #expect(unavailableOutcome == .queuedForCheckList)
        #expect(store2.checkItems.first?.date == fixedDate)

        // Arbitrary thrown error is never treated as consent or silent fallback
        let store3 = makeStore()
        do {
            _ = try await CatchApplePayIntent.execute(
                amount: 6.0,
                merchant: "Kiosk",
                currencyCode: "USD",
                store: store3,
                defaults: defaults,
                captureDate: store3.now,
                prototypeSupported: true,
                hasFinishedOnboarding: { true },
                isPro: { true },
                isAppLocked: { false },
                isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in .failed(UnexpectedError()) }
            )
            Issue.record("Expected arbitrary error to be rethrown")
        } catch {
            #expect(store3.payments.isEmpty)
            #expect(store3.checkItems.isEmpty)
        }
    }

    @Test func persistenceFailureOnImmediateCommitThrowsAndPreservesEmptyLedger() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ApplePayReviewMode.reviewImmediately.rawValue, forKey: ApplePayReviewMode.storageKey)
        let store = makeStore(failingWrites: true)

        do {
            _ = try await CatchApplePayIntent.execute(
                amount: 25.0,
                merchant: "Market",
                currencyCode: "USD",
                store: store,
                defaults: defaults,
                captureDate: store.now,
                prototypeSupported: true,
                hasFinishedOnboarding: { true },
                isPro: { true },
                isAppLocked: { false },
                isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in .confirmed }
            )
            Issue.record("Expected write failure to throw")
        } catch {
            #expect(store.payments.isEmpty)
            #expect(store.checkItems.isEmpty)
        }
    }

    @Test func silentCaptureWriteFailurePreservesPriorLedger() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(failingWrites: true)
        let priorAmount = Money(minorUnits: 700, currencyCode: "USD")
        #expect(store.catchPayment(amount: priorAmount, merchant: "Existing", at: store.now, persistImmediately: false))
        let priorIDs = store.checkItems.map(\.id)
        let priorPayments = store.payments.map(\.id)
        do {
            _ = try await CatchApplePayIntent.execute(
                amount: 12.50,
                merchant: "New purchase",
                currencyCode: "USD",
                store: store,
                defaults: defaults,
                captureDate: store.now,
                prototypeSupported: false,
                hasFinishedOnboarding: { true },
                isPro: { true },
                isAppLocked: { false },
                isBalanceMasked: { false },
                confirmPrompt: { _, _, _ in .confirmed }
            )
            Issue.record("Expected silent capture write failure")
        } catch {
            #expect(store.checkItems.map(\.id) == priorIDs)
            #expect(store.payments.map(\.id) == priorPayments)
        }
    }

}


extension ApplePayConfirmationTests {
    @Test func pulseRequiresExplicitOptInAndRespectsPrivacyAndEntitlements() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasFinishedOnboarding")
        func eligible(pro: Bool = true, pending: Bool = true, blocked: Bool = false, allowed: Bool = true) -> Bool {
            KoppiPulse.isEligible(defaults: defaults, isPro: pro, hasPending: pending,
                                  isWriteBlocked: blocked, activitiesAllowed: allowed)
        }
        #expect(!eligible())
        defaults.set(true, forKey: KoppiPulse.storageKey)
        #expect(eligible())
        #expect(!eligible(pro: false))
        #expect(!eligible(pending: false))
        #expect(!eligible(blocked: true))
        #expect(!eligible(allowed: false))
        defaults.set(true, forKey: "today.maskBalances")
        #expect(!eligible())
        defaults.set(false, forKey: "today.maskBalances")
        defaults.set(true, forKey: AppLock.storageKey)
        #expect(!eligible())
        defaults.set(false, forKey: AppLock.storageKey)
        defaults.set(false, forKey: "hasFinishedOnboarding")
        #expect(!eligible())
    }
}
