import Foundation
import Observation
import OSLog

/// Inputs shared by the allowance, its drag preview, forecast and anomaly model.
struct FinancialReadCacheKey: Equatable {
    let payments: Int
    let bills: Int
    let cards: Int
    let plan: Int
    let rates: Int
    let clock: Int
}

struct TodaySummaryCacheKey: Equatable {
    let cards: Int
    let payments: Int
    let plan: Int
    let rates: Int
    let cutoff: Date
    let locale: Locale
}

/// Non-observable diagnostics, consistent with the existing cache counters.
struct ReadModelBuildCounts: Equatable {
    var allowance = 0
    var forecast = 0
    var anomalies = 0
    var preview = 0
    var reserveCap = 0
    var quickLog = 0
    var recent = 0
    var summaries = 0
    var pendingConversions = 0
}

/// The single source of truth for money data. Views read it from the environment.
@MainActor
@Observable
final class MoneyStore {
    // Static interval names only: never include financial data in traces.
    static let performanceSignposter = OSSignposter(subsystem: "com.koppiapp.koppi", category: "Performance")
    private(set) var widgetLedgerID: UUID?
    private(set) var tripBudgets: [TripBudget] { didSet { persistenceRevision &+= 1 } }
    private(set) var merchantRules: [MerchantRule] { didSet { persistenceRevision &+= 1 } }
    private(set) var favoritePayments: [FavoritePayment] { didSet { revision &+= 1; persistenceRevision &+= 1 } }
    var recurringIncomes: [RecurringIncome] { didSet { incomesRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    private(set) var customCategories: [CustomCategory] { didSet { categoriesRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    private(set) var savingsGoals: [SavingsGoal] { didSet { goalsRevision &+= 1; persistenceRevision &+= 1 } }
    var cards: [Card] { didSet { cardsRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    var deletedStatementIdentities: [StatementIdentity] { didSet { revision &+= 1; persistenceRevision &+= 1 } }
    var deletedPaymentIDs: [UUID] { didSet { revision &+= 1; persistenceRevision &+= 1 } }
    var payments: [Payment] { didSet { paymentsRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    var bills: [Bill] { didSet { billsRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    var plan: SpendingPlan { didSet { planRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    var checkItems: [CheckItem] { didSet { persistenceRevision &+= 1; KoppiPulse.checkListChanged(in: self) } }
    var debts: [Debt] { didSet { debtsRevision &+= 1; persistenceRevision &+= 1 } }
    var things: [OwnedThing] { didSet { thingsRevision &+= 1; persistenceRevision &+= 1 } }
    var netWorthHistory: [NetWorthObservation] { didSet { persistenceRevision &+= 1; revision &+= 1 } }
    /// Pay cycles that have closed, oldest first.
    var archivedCycles: [CycleSummary] { didSet { archivedCyclesRevision &+= 1; revision &+= 1; persistenceRevision &+= 1 } }
    /// A cycle closed and nobody has seen how it went yet. Today shows it once.
    var unseenCycleSummary: CycleSummary? { didSet { persistenceRevision &+= 1 } }
    /// The card bills and caught payments come out of.
    var defaultCardID: Card.ID? { didSet { revision &+= 1; persistenceRevision &+= 1 } }
    /// Today's exchange rates (cached on disk; refreshed when the app opens).
    var rates: RateTable? { didSet { ratesRevision &+= 1; revision &+= 1 } }
    /// Changes when the entire ledger is replaced, not on ordinary edits.
    private(set) var ledgerGeneration = UUID()
    var isRefreshingExchangeRates = false
    @ObservationIgnored var currentRateRefreshFlight: CurrentRateRefreshFlight?
    @ObservationIgnored var historicalRecoveryCursor: (day: Date, currency: String, calendar: Calendar)?
    @ObservationIgnored var historicalRecoveryOperation: UUID?
    /// What the last attempt to fill in waiting past days did. Shown in Debug builds only.
    var historicalRecoveryLog = ""
    var exchangeRateRefreshFailed = false

    /// Set when saved data was there and could not be read. The unreadable file is
    /// kept, never overwritten, and the app starts empty rather than pretending.
    private(set) var loadFailure: LoadFailure?

    struct LoadFailure: Equatable, Sendable {
        var reason: String
        /// The name the unreadable file was kept under, when it could be kept.
        var keptAs: String?
        /// The file is newer than this build rather than broken: updating opens it.
        var needsNewerApp = false
    }

    /// Shared by every store: they can share one writer, which skips anything that
    /// isn't newer than the last it wrote.
    private static var nextWriteSequence = 0
    /// Counts changes so a queued write can tell whether it is still the newest.
    @ObservationIgnored private var writeSequence = 0
    @ObservationIgnored private(set) var persistenceRevision = 0
    @ObservationIgnored private var lastPersistedRevision: Int?
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    @ObservationIgnored let writer: SnapshotWriter?
    let receiptDirectory: URL
    private let recoverySnapshotDirectory: URL?
    /// Set when the saved file was written by a newer version of the app. Nothing
    /// is written while it is on, so a downgrade can't truncate newer records.
    private(set) var isWriteBlocked = false

    /// A review token for the latest eligible insertion-only statement import.
    /// Review tokens are process-local even when the receipt survives restart.
    struct StatementImportRollbackReview: Equatable, Sendable {
        let id: UUID
        let paymentIDs: [UUID]
        let documentDigest: String?
    }

    private struct StatementImportRollbackLease {
        let review: StatementImportRollbackReview
        let generation: UUID
        let persistenceRevision: Int
        let receipt: StatementImportReceipt
    }

    private var statementImportRollbackLease: StatementImportRollbackLease?

    /// The last save or delete, while its Undo is still offered.
    private(set) var lastChange: UndoableChange?
    /// Presentation lease: identical successive changes are still different offers.
    private(set) var undoRevision: UInt64 = 0
    /// Set when saving to disk fails, so the UI can say so.
    var saveError: String?

    /// Injected so previews and tests can pin "today".
    var now: Date { didSet { clockRevision &+= 1; revision &+= 1 } }
    var calendar: Calendar { didSet { clockRevision &+= 1; revision &+= 1 } }

    /// Only the process-wide store follows wall time; fixtures retain their injected clock.
    @ObservationIgnored var liveClock: (() -> Date)?

    /// Refresh calendar-dependent state without invalidating every cache on a timer tick.
    @discardableResult
    func refreshLiveClock(force: Bool = false) -> Date {
        guard let liveClock else { return now }
        let instant = liveClock()
        let currentCalendar = Calendar.current
        let changedCalendar = calendar != currentCalendar
        let changedDay = !currentCalendar.isDate(now, inSameDayAs: instant)
        let crossedCycle = now < plan.end && instant >= plan.end
        if changedCalendar { calendar = currentCalendar }
        if force || changedCalendar || changedDay || crossedCycle {
            if now != instant { now = instant }
            if !rollCyclesIfNeeded(), !isWriteBlocked {
                let priorLimit = plan.limit
                syncDerivedLimit()
                if priorLimit != plan.limit { persist() }
            }
        }
        return instant
    }

    /// Called at a mutation boundary, not during a view's body. Existing edits/imports
    /// keep their own dates; now is refreshed for validations and cycle calculations.
    @discardableResult
    func refreshTransactionClock() -> Date {
        let instant = refreshLiveClock()
        if now != instant { now = instant }
        return instant
    }

    /// Bumped when anything the derived numbers read changes. Views re-read
    /// `allowance`, `forecast` and balances many times per change (every key press
    /// in Add); with this they're worked out once per change instead.
    @ObservationIgnored private var tripIndex: (revision: Int, payments: [UUID: Payment])?
    @ObservationIgnored var revision = 0
    /// Fine-grained domain revision counters so unrelated mutations (e.g. FX rate
    /// refreshes) never invalidate independent caches (search index, raw balances, etc.).
    @ObservationIgnored private(set) var paymentsRevision = 0
    @ObservationIgnored private(set) var cardsRevision = 0
    @ObservationIgnored private(set) var billsRevision = 0
    @ObservationIgnored private(set) var planRevision = 0
    @ObservationIgnored private(set) var ratesRevision = 0
    @ObservationIgnored private(set) var categoriesRevision = 0
    @ObservationIgnored private(set) var goalsRevision = 0
    @ObservationIgnored private(set) var debtsRevision = 0
    @ObservationIgnored private(set) var thingsRevision = 0
    @ObservationIgnored private(set) var incomesRevision = 0
    @ObservationIgnored private(set) var archivedCyclesRevision = 0
    @ObservationIgnored private(set) var clockRevision = 0
    @ObservationIgnored private var orphanPruneTask: Task<Void, Never>?
    @ObservationIgnored private var orphanPruneGeneration: UInt64 = 0
    @ObservationIgnored private var orphanPruneLease: AttachmentStore.PruneLease?

    /// Diagnostic counters incremented only on actual cache rebuilds (used by cache-coherence tests).
    @ObservationIgnored var searchIndexBuildCount = 0
    @ObservationIgnored var balancesBuildCount = 0
    @ObservationIgnored var nlSearchParseCount = 0
    @ObservationIgnored var planDraftBasisBuildCount = 0
    @ObservationIgnored var readModelBuildCounts = ReadModelBuildCounts()

    var financialReadCacheKey: FinancialReadCacheKey {
        FinancialReadCacheKey(payments: paymentsRevision, bills: billsRevision,
                              cards: cardsRevision, plan: planRevision, rates: ratesRevision, clock: clockRevision)
    }

    @ObservationIgnored var cardsByIDCache: (cardsRevision: Int, value: [Card.ID: Card])?
    @ObservationIgnored var planHubCache: (key: PlanHubCacheKey, value: PlanHubSummary)?
    @ObservationIgnored var chartsCache: (key: ChartsCacheKey, value: ChartsModel)?
    @ObservationIgnored var todaySummariesCache: (key: TodaySummaryCacheKey, value: [CardSummary], ids: [CardFilter])?
    @ObservationIgnored var quickLogCache: (paymentsRevision: Int, clockRevision: Int, values: [String: [Int: [QuickLogItem]]])?
    @ObservationIgnored var recentPaymentsCache: (paymentsRevision: Int, cutoff: Date, values: [CardFilter: [Payment]])?
    @ObservationIgnored var todaysPaymentsCache: (paymentsRevision: Int, clockRevision: Int, values: [CardFilter: [Payment]])?
    @ObservationIgnored var recordedSpendingCache: (paymentsRevision: Int, clockRevision: Int, currency: String, value: Money?)?
    @ObservationIgnored var billsThisPeriodCache: (billsRevision: Int, planRevision: Int, value: [Bill])?
    @ObservationIgnored var pendingConversionCountCache: (paymentsRevision: Int, currency: String, value: Int)?
    @ObservationIgnored var allowanceCache: (key: FinancialReadCacheKey, value: DailyAllowance)?
    @ObservationIgnored var allowancePreviewBasisCache: (key: FinancialReadCacheKey, value: AllowancePreviewBasis?)?
    @ObservationIgnored var paySourceCache: (payments: Int, cards: Int, plan: Int, archive: Int, id: Card.ID?)?
    @ObservationIgnored var checkActivityCache: (paymentsRevision: Int, from: Date, until: Date?, dates: [Card.ID: Date])?
    @ObservationIgnored var delayedBillsCache: (revision: Int, delay: Int, value: Int?)?
    @ObservationIgnored var forecastCache: (key: FinancialReadCacheKey, value: PaydayForecast)?
    @ObservationIgnored var cardCycleFlowsCache: (cardsRevision: Int, paymentsRevision: Int, planRevision: Int, cutoff: Date, value: [UUID: CardCycleFlow])?
    @ObservationIgnored var dateCutoffCache: (clockRevision: Int, value: Date)?
    @ObservationIgnored var balancesCache: (paymentsRevision: Int, cutoff: Date, value: [Card.ID: Int], overflowed: Set<Card.ID>)?
    @ObservationIgnored var searchIndexCache: (key: SearchIndexCacheKey, value: SearchIndex)?
    @ObservationIgnored var nlSearchCache: (key: NLSearchCacheKey, value: NaturalLanguageSearchParser.ParsedQuery)?
    @ObservationIgnored var daySectionsCache: (key: DaySectionsKey, value: [DaySection])?
    @ObservationIgnored var suggestionsCache: (paymentsRevision: Int, planRevision: Int, cardsRevision: Int, chosen: [HistoryToken], value: [HistoryToken])?
    @ObservationIgnored var dayTotalsCache: (paymentsRevision: Int, planRevision: Int, clockRevision: Int, value: [Date: Money])?
    @ObservationIgnored var earliestPaymentCache: (paymentsRevision: Int, value: Date?)?
    @ObservationIgnored var maxSetAsideCache: (key: FinancialReadCacheKey, value: Int)?
    @ObservationIgnored var categorySpentCache: (paymentsRevision: Int, planRevision: Int, cutoff: Date, value: [SpendCategory: Int])?
    @ObservationIgnored var spendingAnomaliesCache: (key: FinancialReadCacheKey, value: [SpendingAnomalyDetector.Insight])?
    @ObservationIgnored var planDraftBasisCache: (key: PlanDraftBasisKey, value: PlanDraftBasis)?
    @ObservationIgnored var financialRecapCache: (key: FinancialRecapCacheKey, value: FinancialRecapTotalsModel)?
    @ObservationIgnored var subscriptionsModelCache: (key: SubscriptionsCacheKey, value: SubscriptionsReadModel)?
    @ObservationIgnored var savingsGoalsModelCache: (key: SavingsGoalsCacheKey, value: SavingsGoalsReadModel)?
    @ObservationIgnored var upcomingBillsMonthCache: (key: UpcomingBillsMonthCacheKey, value: UpcomingBillsMonthReadModel)?
    /// Drop reproducible, potentially large presentation data on system memory
    /// pressure. Do not mutate the ledger, revisions, undo, sync or write leases.
    func evictDerivedReadCaches() {
        searchIndexCache = nil
        daySectionsCache = nil
        dayTotalsCache = nil
        nlSearchCache = nil
        suggestionsCache = nil
        chartsCache = nil
        planHubCache = nil
        todaySummariesCache = nil
        recentPaymentsCache = nil
        todaysPaymentsCache = nil
        recordedSpendingCache = nil
        quickLogCache = nil
        financialRecapCache = nil
        subscriptionsModelCache = nil
        savingsGoalsModelCache = nil
        upcomingBillsMonthCache = nil
    }

    /// The widget's last published data, so saving doesn't read the widget file back each time.
    @ObservationIgnored var lastWidgetSnapshot: WidgetSnapshot?

    @ObservationIgnored private var undoTask: Task<Void, Never>?
    /// Something the person asked for failed. Shown under Undo's place, then clears itself.
    private(set) var notice: StatusNotice?
    /// Every offer/clear invalidates older timeouts, actions and retry completions.
    private(set) var noticeRevision: UInt64 = 0
    /// Set after joining someone's plan; RootView shows the welcome sheet once.
    var sharedWelcome: SharedPlanWelcome?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The shared plan, when there is one. Observable on its own.
    @ObservationIgnored let sharing: SharedPlanService
    /// Private personal iCloud sync, completely isolated from `SharedPlanService`.
    @ObservationIgnored let personalSync: PersonalSyncService

    /// Why the last `save` refused, so the sheet that asked can say so: a notice
    /// would show behind it.
    @ObservationIgnored var saveProblem: PaymentProblem?
    /// A queued change was replaced by a durable write before it could ask for a sync.
    @ObservationIgnored var hasUnsyncedWrite = false

    init(snapshot: MoneySnapshot, now: Date = .now, calendar: Calendar = .current, writer: SnapshotWriter? = nil, sharing: SharedPlanService? = nil, personalSync: PersonalSyncService? = nil, snapshotIsPersisted: Bool = false, loadFailure: LoadFailure? = nil,
         receiptDirectory: URL = AttachmentStore.directory, recoverySnapshotDirectory: URL? = nil) {
        self.writer = writer
        self.receiptDirectory = receiptDirectory
        self.recoverySnapshotDirectory = recoverySnapshotDirectory ?? (writer === SnapshotWriter.shared ? MoneySnapshot.directory : nil)
        self.loadFailure = loadFailure
        self.isWriteBlocked = loadFailure != nil
        widgetLedgerID = snapshot.widgetLedgerID
        tripBudgets = snapshot.tripBudgets
        merchantRules = snapshot.merchantRules
        favoritePayments = snapshot.favoritePayments
        recurringIncomes = snapshot.recurringIncomes
        customCategories = snapshot.customCategories
        savingsGoals = snapshot.savingsGoals
        cards = snapshot.cards
        payments = snapshot.payments
        deletedStatementIdentities = snapshot.deletedStatementIdentities
        deletedPaymentIDs = snapshot.deletedPaymentIDs
        bills = CycleRoller.materialize(snapshot.bills, before: snapshot.plan.end, calendar: calendar)
        plan = snapshot.plan
        checkItems = snapshot.checkItems
        debts = snapshot.debts
        things = snapshot.things
        netWorthHistory = snapshot.netWorthHistory
        archivedCycles = snapshot.archivedCycles
        unseenCycleSummary = snapshot.unseenCycleSummary
        defaultCardID = snapshot.defaultCardID
        rates = ExchangeRateService.cached()
        self.sharing = sharing ?? SharedPlanService()
        self.personalSync = personalSync ?? PersonalSyncService()
        self.now = now
        self.calendar = calendar
        valueBills()
        restoreLocalStatementImportReceipt(snapshot.statementImportReceipt)
        if snapshotIsPersisted, bills == snapshot.bills { lastPersistedRevision = persistenceRevision }
    }

    /// The app's one store. Siri and Shortcuts intents run in the app process
    /// and use the same instance, so the screen updates as they save.
    static let shared: MoneyStore = {
        let store = MoneyStore.launch()
        if let rates = store.rates, !rates.isStale(at: store.now), store.repairPendingPayments() {
            store.syncDerivedLimit()
            Task { @MainActor in store.persist() }
        }
        store.liveClock = { .now }
        return store
    }()

    /// Saved data if there is any; otherwise an empty real ledger.
    /// Sample data is reserved for explicitly requested debug fixtures.
    ///
    /// A file that fails to open is never treated as a first run. Doing that
    /// replaces someone's records with invented ones and then saves over the
    /// original. The unreadable file is kept aside and onboarding starts again.
    static func launch(now: Date = .now, calendar: Calendar = .current) -> MoneyStore {
        let interval = performanceSignposter.beginInterval("LedgerLaunch", id: performanceSignposter.makeSignpostID())
        defer { performanceSignposter.endInterval("LedgerLaunch", interval) }
        let loadInterval = performanceSignposter.beginInterval("SnapshotDiskLoad", id: performanceSignposter.makeSignpostID())
        let loadResult = MoneySnapshot.load()
        performanceSignposter.endInterval("SnapshotDiskLoad", loadInterval)
        switch loadResult {
        case .loaded(let saved):
            let initInterval = performanceSignposter.beginInterval("StoreInitFromSnapshot", id: performanceSignposter.makeSignpostID())
            let store = MoneyStore(snapshot: saved, now: now, calendar: calendar, writer: .shared, snapshotIsPersisted: true)
            performanceSignposter.endInterval("StoreInitFromSnapshot", initInterval)
            return store
        case .empty:
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            let debugSample = arguments.contains("-screenshotScreen") ||
                arguments.contains("-screenshotOnboardingStep") ||
                (arguments.contains("-hasFinishedOnboarding") && UserDefaults.standard.bool(forKey: "hasFinishedOnboarding"))
            #else
            let debugSample = false
            #endif
            let initial = initialEmptyLedger(now: now, calendar: calendar, debugSample: debugSample)
            return MoneyStore(snapshot: initial, now: now, calendar: calendar, writer: .shared)
        case .erased:
            let empty = MoneySnapshot.empty(currencyCode: Locale.current.currency?.identifier ?? "USD", now: now, calendar: calendar)
            let store = MoneyStore(snapshot: empty, now: now, calendar: calendar, writer: .shared)
            store.finishRecoveredErase()
            return store
        case .tooNew(let version):
            // Their records are fine; this build is too old to read them. Start
            // empty, say so, and write nothing until they decide.
            let currency = Locale.current.currency?.identifier ?? "USD"
            let store = MoneyStore(
                snapshot: .empty(currencyCode: currency, now: now, calendar: calendar),
                now: now,
                calendar: calendar,
                writer: .shared
            )
            store.loadFailure = LoadFailure(
                reason: AppLanguage.localized("It was saved by a newer version of Koppi (file version \(version))."),
                keptAs: nil,
                needsNewerApp: true
            )
            store.isWriteBlocked = true
            return store
        case .damaged(let reason, let keptAs):
            let currency = Locale.current.currency?.identifier ?? "USD"
            let store = MoneyStore(
                snapshot: .empty(currencyCode: currency, now: now, calendar: calendar),
                now: now,
                calendar: calendar,
                writer: .shared
            )
            store.loadFailure = LoadFailure(reason: reason, keptAs: keptAs)
            store.isWriteBlocked = true
            return store
        }
    }

    func clearLoadFailure() {
        guard !isWriteBlocked else { return }
        loadFailure = nil
    }

    /// Re-read after protected storage becomes available. Never accept a missing
    /// file as recovery if we already knew that records existed.
    /// `load` is injectable so tests don't depend on the files left in the test host.
    func retryLoad(load: () -> MoneySnapshot.LoadOutcome = { MoneySnapshot.load() }) {
        guard isWriteBlocked else { return }
        switch load() {
        case .loaded(let saved):
            apply(saved)
            lastPersistedRevision = bills == saved.bills ? persistenceRevision : nil
            hasUnsyncedWrite = false
            loadFailure = nil
            isWriteBlocked = false
            saveError = nil
            if repairPendingPayments() { persist() }
        case .erased:
            apply(.empty(currencyCode: currencyCode, now: now, calendar: calendar))
            finishRecoveredErase()
        default: break
        }
    }

    static func clearRememberedAmounts(in defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("today.lastSeenAmount.") {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(forKey: "today.arrivesKnown")
    }

    private func clearDashboardPreferences() {
        Self.clearRememberedAmounts()
        for key in ["today.balanceCheckDate", "today.checkedAccounts", "today.setupDate", "today.noBillsUntil", "recap.pauseProUntil"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func finishRecoveredErase() {
        clearDashboardPreferences()
        isWriteBlocked = false
        loadFailure = nil
        saveError = nil
        UserDefaults.standard.set(false, forKey: "hasFinishedOnboarding")
        AppLock.shared.resetAfterErase()
        AppLock.shared.updateOnboarding(false)
        publishWidgetSnapshot()
        PaymentsCSVFile.cleanupTemporaryExports()
        LocalBackupService.cleanupTemporaryBackups()
        Task {
            await personalSync.handleDeleteAll(clearCloud: false)
            await Reminders.forgetFinancialReminders(for: self)
        }
    }

    /// Gives up on a file this build can't read and starts again. The only way
    /// past a blocked write, and it is the person's call, not the app's.
    func startFresh() throws {
        try deleteAll(leavingShare: true)
        isWriteBlocked = false
    }

    func post(_ notice: StatusNotice) {
        noticeTask?.cancel()
        noticeRevision &+= 1
        let revision = noticeRevision
        self.notice = notice
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard !Task.isCancelled, let self, self.noticeRevision == revision else { return }
            self.clearNotice()
        }
    }

    func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        noticeRevision &+= 1
        notice = nil
    }

    /// A user-requested retry may finish after a different notice or ledger
    /// replaced its presentation. Never let its old result overwrite the new one.
    func isNoticeRetryCurrent(revision: UInt64, generation: UUID) -> Bool {
        noticeRevision == revision && notice == nil && ledgerGeneration == generation && !isWriteBlocked
    }

    @discardableResult
    func publishNoticeRetryFailure(_ failure: StatusNotice, revision: UInt64, generation: UUID) -> Bool {
        guard isNoticeRetryCurrent(revision: revision, generation: generation) else { return false }
        post(failure)
        return true
    }

    // MARK: Setup

    /// Replaces everything with the plan built in onboarding.
    @discardableResult
    func start(with plan: SpendingPlan, bills: [Bill], card: Card, additional: [Card] = []) -> Bool {
        // Tracking-first records belong to an existing ledger. Only the
        // dedicated activation transaction may configure its budget.
        guard !isWriteBlocked, self.plan.activation != .trackingOnly else { return false }
        let prior = snapshot
        clearTransientState(pruneOrphans: false)
        var plan = plan
        // The cycle opens with the cash that is on the card, and the rhythm is
        // what makes the next cycle open by itself.
        if plan.cycleOpeningCash == nil {
            plan.cycleOpeningCash = card.isSpendable ? max(0, plan.limit.minorUnits) : 0
        }
        if plan.rhythm == nil {
            plan.rhythm = PayRhythm.inferred(fromDays: plan.days(calendar: calendar))
        }
        if plan.rhythm == .monthly {
            plan.monthlyAnchorDay = plan.resolvedMonthlyAnchor(calendar: calendar)
        }
        self.plan = plan
        self.bills = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        savingsGoals = []
        cards = [card] + additional
        defaultCardID = cards.first(where: \.isSpendable)?.id ?? card.id
        payments = []
        deletedStatementIdentities = []
        deletedPaymentIDs = []
        tripBudgets = []
        merchantRules = []
        favoritePayments = []
        recurringIncomes = []
        customCategories = []
        checkItems = []
        debts = []
        things = []
        netWorthHistory = []
        archivedCycles = []
        unseenCycleSummary = nil
        loadFailure = nil
        guard writer != nil else { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            apply(prior)
            return false
        }
    }

    /// First-run transaction, currently reached only by explicitly opted-in
    /// QA builds. Never call as recovery or for a configured ledger.
    @discardableResult
    func beginTrackingLedger(currencyCode: String, accountName: String) -> Bool {
        refreshTransactionClock()
        let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isWriteBlocked, loadFailure == nil, let writer,
              (writer !== SnapshotWriter.shared || !AppLock.shared.isLocked),
              !sharing.isActive, !personalSync.isEnabled, lastChange == nil,
              plan.activation == nil, plan.limit.minorUnits == 0,
              (plan.cycleOpeningCash ?? 0) == 0, (plan.setAside ?? 0) == 0,
              plan.categoryLimits.isEmpty, plan.pendingPaydayIncome == nil,
              cards.isEmpty, defaultCardID == nil, payments.isEmpty, bills.isEmpty,
              deletedPaymentIDs.isEmpty, deletedStatementIdentities.isEmpty,
              checkItems.isEmpty, debts.isEmpty, things.isEmpty, netWorthHistory.isEmpty,
              savingsGoals.isEmpty, tripBudgets.isEmpty, merchantRules.isEmpty,
              favoritePayments.isEmpty, recurringIncomes.isEmpty, customCategories.isEmpty,
              archivedCycles.isEmpty, unseenCycleSummary == nil,
              currentStatementImportReceipt == nil,
              Locale.commonISOCurrencyCodes.contains(currencyCode), !name.isEmpty,
              name.count <= TextLimit.name else { return false }

        let account = Card.trackingAccount(name: name, currencyCode: currencyCode, tint: .violet)
        var candidate = snapshot
        candidate.plan = .trackingPlaceholder(currencyCode: currencyCode, now: now, calendar: calendar)
        candidate.cards = [account]
        candidate.defaultCardID = account.id
        candidate.widgetLedgerID = widgetLedgerID ?? UUID()
        guard candidate.hasConsistentStatementDeletions else { return false }

        let sequence = allocateWriteSequence()
        pendingWrite?.cancel()
        do {
            try writer.write(candidate, sequence: sequence)
        } catch {
            saveError = error.localizedDescription
            return false
        }
        clearTransientState(pruneOrphans: false)
        widgetLedgerID = candidate.widgetLedgerID
        plan = candidate.plan
        cards = candidate.cards
        defaultCardID = candidate.defaultCardID
        lastPersistedRevision = persistenceRevision
        saveError = nil
        didPersist(scheduleSharing: false)
        return true
    }

    // MARK: Ledger-preserving budget activation

    struct BudgetActivationReview: Equatable, Sendable {
        let openingCash: Money
        let payday: Date
        let rhythm: PayRhythm
        let reserve: Int
        let cycleLimit: Money
        fileprivate let generation: UUID
        fileprivate let persistenceRevision: Int
        fileprivate let start: Date
        fileprivate let calendar: Calendar
    }

    enum BudgetActivationResult: Equatable, Sendable {
        case saved, unavailable, staleReview, invalid, writeFailed
    }

    /// Require a completely durable source ledger, no outstanding undo, and
    /// no other sync authority. No pending write may be discarded on failure.
    private var canReviewBudgetActivation: Bool {
        !isWriteBlocked && plan.activation == .trackingOnly && writer != nil &&
            lastPersistedRevision == persistenceRevision &&
            lastChange == nil && !sharing.isActive && !personalSync.isEnabled &&
            (writer !== SnapshotWriter.shared || !AppLock.shared.isLocked)
    }

    private func activationCandidate(openingCash: Money, payday: Date,
                                     rhythm: PayRhythm, reserve: Int) -> MoneySnapshot? {
        guard var candidate = snapshot.preparingBudgetActivation(
            openingCash: openingCash, payday: payday, rhythm: rhythm,
            reserve: reserve, now: now, calendar: calendar
        ) else { return nil }

        // Materialize the same obligations as ordinary durable plan writes.
        // These remain local candidate values until the write succeeds.
        guard candidate.bills.allSatisfy({
            $0.amount.minorUnits > 0 && $0.dueDate.timeIntervalSinceReferenceDate.isFinite &&
                ($0.paidOn?.timeIntervalSinceReferenceDate.isFinite ?? true)
        }) else { return nil }
        candidate.bills = CycleRoller.materialize(candidate.bills, before: candidate.plan.end, calendar: calendar)
        guard reserve <= reserveCap(plan: candidate.plan, payments: candidate.payments,
                                    bills: candidate.bills, rates: rates),
              candidate.hasConsistentStatementDeletions else { return nil }
        return candidate
    }

    /// Review is process-local. Balance input is the confirmed amount just
    /// before today's transactions, not a current balance or a guessed amount.
    func reviewBudgetActivation(openingCash: Money, payday: Date, rhythm: PayRhythm,
                                reserve: Int = 0) -> BudgetActivationReview? {
        refreshTransactionClock()
        guard canReviewBudgetActivation,
              let candidate = activationCandidate(openingCash: openingCash, payday: payday,
                                                  rhythm: rhythm, reserve: reserve) else { return nil }
        return BudgetActivationReview(openingCash: openingCash, payday: candidate.plan.end,
            rhythm: rhythm, reserve: reserve, cycleLimit: candidate.plan.limit,
            generation: ledgerGeneration, persistenceRevision: persistenceRevision,
            start: startOfToday, calendar: calendar)
    }

    /// One synchronous write, then publication. Do not mutate the live ledger,
    /// clear Undo, invalidate its generation or publish widgets on failure.
    /// The optional Plan sheet uses this transaction for explicit tracking
    /// ledgers. Root onboarding entry remains disabled pending native QA.
    @discardableResult
    func commitBudgetActivation(_ review: BudgetActivationReview) -> BudgetActivationResult {
        refreshTransactionClock()
        guard plan.activation == .trackingOnly else { return .unavailable }
        guard review.generation == ledgerGeneration,
              review.persistenceRevision == persistenceRevision,
              review.start == startOfToday, review.calendar == calendar else { return .staleReview }
        guard canReviewBudgetActivation, let writer else { return .unavailable }
        guard let candidate = activationCandidate(openingCash: review.openingCash,
            payday: review.payday, rhythm: review.rhythm, reserve: review.reserve),
              candidate.plan.limit == review.cycleLimit else { return .invalid }

        let sequence = allocateWriteSequence()
        pendingWrite?.cancel()
        do {
            try writer.write(candidate, sequence: sequence)
        } catch {
            saveError = error.localizedDescription
            return .writeFailed
        }
        // Only these fields change. Preserve transaction and attachment IDs,
        // capture items, tombstones, preferences and the widget ledger ID.
        clearTransientState(pruneOrphans: false)
        cards = candidate.cards
        plan = candidate.plan
        bills = candidate.bills
        defaultCardID = candidate.defaultCardID
        lastPersistedRevision = persistenceRevision
        saveError = nil
        didPersist()
        return .saved
    }

    func loadSample() {
        guard !isWriteBlocked else { return }
        let sample = MoneyStore.sampleSnapshot(now: now, calendar: calendar)
        apply(sample)
        persist()
    }

    /// Removes the saved file first; if that fails nothing in memory changes, so the
    /// caller can say so honestly instead of showing "Deleted".
    ///
    /// What is left is empty. Loading the sample month here means someone who asked
    /// to erase their records is handed invented ones that look like theirs.
    ///
    /// `leavingShare` is for a file that can't be opened: Settings is out of reach
    /// then, so this phone also forgets the shared plan, once the files are gone.
    func deleteAll(leavingShare: Bool = false, resetOnboarding: Bool = true, appLock: AppLock? = nil) throws {
        guard leavingShare || !sharing.isActive else { throw SharedPlanService.SharingError.leaveBeforeDeleting }
        pendingWrite?.cancel()
        do {
            try writer?.delete(sequence: allocateWriteSequence())
        } catch {
            if writer === SnapshotWriter.shared,
               FileManager.default.fileExists(atPath: MoneySnapshot.directory.appending(path: MoneySnapshot.erasingName).path()) {
                isWriteBlocked = true
                loadFailure = LoadFailure(reason: error.localizedDescription, keptAs: nil)
            }
            throw error
        }
        if writer === SnapshotWriter.shared { clearDashboardPreferences() }
        if leavingShare { sharing.forget() }
        apply(.empty(currencyCode: currencyCode, now: now, calendar: calendar))
        loadFailure = nil
        isWriteBlocked = false
        lastPersistedRevision = persistenceRevision
        hasUnsyncedWrite = false
        // The erase is durable at this point (ancillary stores were removed under the erase marker).
        // Never clear authentication on failure.
        if let appLock { appLock.resetAfterErase() }
        else if writer === SnapshotWriter.shared { AppLock.shared.resetAfterErase() }
        PaymentsCSVFile.cleanupTemporaryExports()
        LocalBackupService.cleanupTemporaryBackups()
        Task { await personalSync.handleDeleteAll(clearCloud: false) }
        if writer != nil {
            if resetOnboarding {
                UserDefaults.standard.set(false, forKey: "hasFinishedOnboarding")
                if writer === SnapshotWriter.shared {
                    AppLock.shared.updateOnboarding(false)
                    AppRouter.shared.resetForOnboarding()
                }
            }
            publishWidgetSnapshot()
            Task { await Reminders.forgetFinancialReminders(for: self) }
        }
    }

    // MARK: Savings goals

    func goalAccount(_ goal: SavingsGoal) -> Card? {
        guard goal.target.minorUnits > 0,
              !goal.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              savingsGoals.filter({ $0.id == goal.id }).count <= 1,
              savingsGoals.filter({ $0.cardID == goal.cardID && $0.id != goal.id }).isEmpty,
              let card = cards.first(where: { $0.id == goal.cardID }),
              card.isActive, !card.isSpendable, card.currencyCode == goal.target.currencyCode else { return nil }
        return card
    }

    func availableGoalAccounts(excluding goalID: UUID? = nil) -> [Card] {
        cards.filter { card in
            card.isActive && !card.isSpendable && (availableBalance(of: card)?.minorUnits ?? -1) >= 0 &&
                !savingsGoals.contains { $0.cardID == card.id && $0.id != goalID }
        }
    }

    @discardableResult
    func saveGoal(_ goal: SavingsGoal) -> Bool {
        guard !isWriteBlocked, !sharing.isActive,
              !goal.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              goal.target.minorUnits > 0,
              let card = cards.first(where: { $0.id == goal.cardID && $0.isActive && !$0.isSpendable && $0.currencyCode == goal.target.currencyCode }),
              let knownBalance = availableBalance(of: card),
              savingsGoals.filter({ $0.id == goal.id }).count <= 1,
              !savingsGoals.contains(where: { $0.cardID == card.id && $0.id != goal.id })
        else { return false }
        let previous = savingsGoals
        if let index = savingsGoals.firstIndex(where: { $0.id == goal.id }) {
            guard savingsGoals[index].cardID == card.id || knownBalance.minorUnits >= 0 else { return false }
            savingsGoals[index] = goal
        } else {
            guard knownBalance.minorUnits >= 0 else { return false }
            savingsGoals.append(goal)
        }
        return persistGoals(rollback: previous)
    }

    @discardableResult
    func deleteGoal(id: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, savingsGoals.contains(where: { $0.id == id }) else { return false }
        let previous = savingsGoals
        savingsGoals.removeAll { $0.id == id }
        return persistGoals(rollback: previous)
    }

    enum GoalMoveProblem: Equatable {
        case invalid, needsRate, disk
    }
    private(set) var goalMoveProblem: GoalMoveProblem?

    /// Goal movements are ordinary two-leg transfers; no second balance is stored.
    /// Refresh and validate against the live ledger, not a stale editor selection.
    @discardableResult
    func moveGoalMoney(goalID: UUID, otherCardID: Card.ID, amount: Money, withdrawing: Bool) -> Bool {
        goalMoveProblem = .invalid
        guard !Task.isCancelled else { return false }
        refreshTransactionClock()
        guard !isWriteBlocked, !sharing.isActive,
              let goal = savingsGoals.first(where: { $0.id == goalID }),
              let account = goalAccount(goal),
              let other = cards.first(where: { $0.id == otherCardID }),
              other.isActive, other.isSpendable, other.id != account.id,
              amount.minorUnits > 0,
              account.currencyCode == amount.currencyCode,
              other.currencyCode == amount.currencyCode else { return false }
        let source = withdrawing ? account : other
        let destination = withdrawing ? other : account
        guard let sourceBalance = availableBalance(of: source),
              let destinationBalance = availableBalance(of: destination),
              sourceBalance.minorUnits >= amount.minorUnits,
              !destinationBalance.minorUnits.addingReportingOverflow(amount.minorUnits).overflow else { return false }
        var sourceMovement = 0
        var destinationMovement = 0
        let cutoff = effectiveDateCutoff
        for payment in payments where payment.date < cutoff {
            let s = sourceMovement.addingReportingOverflow(payment.movement(on: source.id))
            let d = destinationMovement.addingReportingOverflow(payment.movement(on: destination.id))
            guard !s.overflow, !d.overflow else { return false }
            sourceMovement = s.partialValue
            destinationMovement = d.partialValue
        }
        guard !sourceMovement.subtractingReportingOverflow(amount.minorUnits).overflow,
              !destinationMovement.addingReportingOverflow(amount.minorUnits).overflow else { return false }
        guard let value = toPlanCurrency(amount), value.minorUnits > 0 else {
            goalMoveProblem = .needsRate
            return false
        }
        var payment = Payment(kind: .move, amount: amount, category: .other,
                              cardID: source.id, note: goal.name, date: now,
                              destinationCardID: destination.id, destinationAmount: amount)
        payment.planAmount = value
        payment.destinationPlanAmount = value
        payment.planRate = amount.currencyCode == currencyCode ? nil : value.decimalValue / amount.decimalValue
        payment.destinationPlanRate = payment.planRate
        guard !Task.isCancelled, allowsAnchoredPaymentChange(from: nil, to: payment) else { return false }
        let prior = snapshot
        payments.append(payment)
        syncDerivedLimit()
        clampSetAsideToAvailable()
        do {
            try commitPaymentChanges(restoring: prior)
            offerUndo(.saved(payment))
            goalMoveProblem = nil
            return true
        } catch {
            goalMoveProblem = .disk
            return false
        }
    }

    func removeSavingsGoals(forCardID id: Card.ID) {
        savingsGoals.removeAll { $0.cardID == id }
    }

    func restoreSavingsGoals(_ prior: [SavingsGoal]) {
        savingsGoals = prior
    }

    func pruneTripBudgetPayments(_ removedPaymentIDs: Set<Payment.ID>) {
        guard !removedPaymentIDs.isEmpty else { return }
        for index in tripBudgets.indices {
            tripBudgets[index].paymentIDs.subtract(removedPaymentIDs)
        }
    }

    func restoreTripMembership(_ paymentID: UUID, in tripIDs: Set<UUID>) {
        for index in tripBudgets.indices where tripIDs.contains(tripBudgets[index].id) {
            tripBudgets[index].paymentIDs.insert(paymentID)
        }
    }

    func restoreTripBudgets(_ prior: [TripBudget]) {
        tripBudgets = prior
    }

    private func persistGoals(rollback: [SavingsGoal]) -> Bool {
        guard writer != nil else { return true }
        let priorPlan = plan
        let priorBills = bills
        do {
            try commitDurably()
            return true
        } catch {
            savingsGoals = rollback
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    // MARK: Persistence

    var snapshot: MoneySnapshot {
        MoneySnapshot(
            cards: cards,
            payments: payments,
            bills: bills,
            plan: plan,
            checkItems: checkItems,
            debts: debts,
            things: things,
            archivedCycles: archivedCycles,
            unseenCycleSummary: unseenCycleSummary,
            defaultCardID: defaultCardID,
            customCategories: customCategories,
            savingsGoals: savingsGoals,
            favoritePayments: favoritePayments,
            recurringIncomes: recurringIncomes,
            merchantRules: merchantRules,
            tripBudgets: tripBudgets,
            widgetLedgerID: widgetLedgerID,
            deletedStatementIdentities: deletedStatementIdentities,
            deletedPaymentIDs: deletedPaymentIDs,
            netWorthHistory: netWorthHistory,
            statementImportReceipt: currentStatementImportReceipt
        )
    }

    /// Writes now, on this actor, and waits for it.
    ///
    /// For the moment the app is put in the background: a queued write may not
    /// get a chance to run before the process is suspended, and the point of
    /// writing at all is that it survives that.
    func save() {
        guard !isWriteBlocked else { return }
        if writer == nil {
            // In-memory stores still maintain the same derived financial state.
            persist()
            return
        }
        guard lastPersistedRevision != persistenceRevision else { return }
        do { try commitDurably() } catch { saveError = error.localizedDescription }
    }

    /// `syncShared` is false for a change that came from the shared plan itself.
    func persist(syncShared: Bool = true) {
        guard !isWriteBlocked else { return }
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        guard !isWriteBlocked, writer != nil else { return }
        enqueueWrite(syncShared: syncShared)
    }

    private func didPersist(scheduleSharing: Bool = true) {
        if scheduleSharing { hasUnsyncedWrite = false }
        publishWidgetSnapshot()
        if self === MoneyStore.shared, UserDefaults.standard.bool(forKey: "hasFinishedOnboarding") {
            // A paid bill or a new payment changes tomorrow's reminders.
            Task { await Reminders.reschedule(for: self) }
        }
        if scheduleSharing, SharedPlanService.isFeatureEnabled, sharing.isActive {
            Task { await syncSharedPlan() }
        }
        if scheduleSharing, PersonalSyncService.isFeatureEnabled, personalSync.isEnabled {
            personalSync.scheduleSync(store: self)
        }
    }

    /// Stages new attachment files without replacing anything used by the prior ledger.
    /// A crash before atomic ledger replacement can leave only unreferenced new files,
    /// never a prior payment pointing to different receipt bytes.
    func restoreFromBackup(
        _ preview: LocalBackupPreview,
        attachmentFolder overrideFolder: URL? = nil
    ) throws {
        let attachmentFolder = overrideFolder ?? receiptDirectory
        guard !isWriteBlocked else { throw LocalBackupError.writeBlocked }
        guard !sharing.isActive else { throw LocalBackupError.activeSharedPlan }
        cancelPendingAttachmentOrphanPrune()

        let prior = snapshot
        var restored = preview.snapshot
        var remapped: [String: String] = [:]
        var newlyWritten: [String] = []
        var protectedNames: [String] = []
        defer {
            for name in protectedNames { AttachmentStore.releaseInFlight(name) }
        }

        do {
            for entry in preview.attachments {
                let originalURL = attachmentFolder.appending(path: entry.filename)
                let exists = FileManager.default.fileExists(atPath: originalURL.path(percentEncoded: false))
                let inFlight = AttachmentStore.isProtectedInFlight(entry.filename)
                if exists, !inFlight,
                   AttachmentStore.loadData(filename: entry.filename, in: attachmentFolder) == entry.data {
                    continue // Identical immutable bytes can be reused.
                }
                // Never overwrite a live or staged receipt, even if the new archive
                // contains a different image with the same historical filename.
                let name = (exists || inFlight) ? "\(UUID().uuidString).jpg" : entry.filename
                AttachmentStore.protectInFlight(name)
                protectedNames.append(name)
                try AttachmentStore.saveRawSyncedData(entry.data, filename: name, in: attachmentFolder, replacingExisting: false)
                newlyWritten.append(name)
                if name != entry.filename { remapped[entry.filename] = name }
            }

            for index in restored.payments.indices {
                if let old = restored.payments[index].attachmentFilename, let new = remapped[old] {
                    restored.payments[index].attachmentFilename = new
                }
            }
            apply(restored)
            widgetLedgerID = UUID()
            if let liveClock { now = liveClock() }
            repairPendingPayments()
            rollCyclesIfNeeded(persistImmediately: false)
            syncDerivedLimit()
            if writer != nil {
                try commitDurably()
            } else {
                publishWidgetSnapshot()
            }

            pruneOrphanedAttachments(in: attachmentFolder)
        } catch {
            // Roll back memory and remove only files this restore successfully created.
            cancelPendingAttachmentOrphanPrune()
            apply(prior)
            syncDerivedLimit()
            for filename in newlyWritten {
                AttachmentStore.delete(filename: filename, in: attachmentFolder)
            }
            throw error
        }
    }

    /// Existing cloud merge and shared-plan formats do not yet define an
    /// activation/anchor conflict policy. Keep explicit ledgers local until
    /// that protocol is upgraded, without restricting legacy ledgers.
    var supportsLegacySync: Bool {
        plan.activation == nil && cards.allSatisfy { $0.balanceConfidence == nil }
    }

    /// Applies a validated snapshot merged from private iCloud sync without scheduling a feedback push.
    @discardableResult
    func applySyncedSnapshot(_ synced: MoneySnapshot) -> Bool {
        // Until explicit cross-device restoration is supported, never let a merged
        // snapshot silently discard a local deletion decision or resurrect its ID.
        guard !isWriteBlocked, supportsLegacySync, synced.plan.activation == nil,
              synced.cards.allSatisfy({ $0.balanceConfidence == nil }), synced.hasConsistentStatementDeletions,
              Set(deletedStatementIdentities).isSubset(of: Set(synced.deletedStatementIdentities)),
              Set(deletedPaymentIDs).isSubset(of: Set(synced.deletedPaymentIDs)) else { return false }
        let prior = snapshot
        apply(synced)
        syncDerivedLimit()
        guard writer != nil else {
            publishWidgetSnapshot()
            return true
        }
        do {
            let sequence = allocateWriteSequence()
            pendingWrite?.cancel()
            try writer?.write(snapshot, sequence: sequence)
            lastPersistedRevision = persistenceRevision
            saveError = nil
            didPersist(scheduleSharing: false)
            return true
        } catch {
            apply(prior)
            syncDerivedLimit()
            saveError = error.localizedDescription
            return false
        }
    }

    private func allocateWriteSequence() -> Int {
        Self.nextWriteSequence += 1
        writeSequence = Self.nextWriteSequence
        return writeSequence
    }

    /// Hands the file to `SnapshotWriter` and lets the main actor carry on.
    private func enqueueWrite(syncShared: Bool) {
        guard let writer else { return }
        // Never cleared here: this write may replace one still waiting to be synced.
        if syncShared { hasUnsyncedWrite = true }
        let sequence = allocateWriteSequence()
        pendingWrite?.cancel()
        let value = snapshot
        let savedRevision = persistenceRevision
        pendingWrite = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, sequence == self.writeSequence else { return }
            let result = await Task.detached(priority: .utility) {
                Result { try writer.write(value, sequence: sequence) }
            }.value
            guard sequence == self.writeSequence else { return }
            switch result {
            case .success:
                self.lastPersistedRevision = savedRevision
                self.saveError = nil
                self.didPersist(scheduleSharing: self.hasUnsyncedWrite && savedRevision == self.persistenceRevision)
            case .failure(let error): self.saveError = error.localizedDescription
            }
        }
    }

    /// A sync checkpoint must not advance until the applied records are durable.
    /// Waits for the write, but encodes and writes away from the main actor.
    func commitInBackground(scheduleSharing: Bool = false) async throws {
        guard !isWriteBlocked, let writer else { throw CocoaError(.fileWriteUnknown) }
        // An intent's sync request survives a newer queued write replacing this one.
        if scheduleSharing { hasUnsyncedWrite = true }
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        let sequence = allocateWriteSequence()
        pendingWrite?.cancel()
        let value = snapshot
        let savedRevision = persistenceRevision
        let result = await Task.detached(priority: .utility) {
            Result { try writer.write(value, sequence: sequence) }
        }.value
        // A newer change landed meanwhile; its own write reports for itself.
        let isNewest = sequence == writeSequence
        switch result {
        case .success:
            guard isNewest else { return }
            lastPersistedRevision = savedRevision
            saveError = nil
            didPersist(scheduleSharing: scheduleSharing && savedRevision == persistenceRevision)
        case .failure(let error):
            if isNewest { saveError = error.localizedDescription }
            throw error
        }
    }

    /// All callers mutate and commit without suspending on the store actor.
    /// Receipt cleanup and Undo publication happen only after this succeeds.
    func commitPaymentChanges(restoring prior: MoneySnapshot) throws {
        guard writer != nil else { persist(); return }
        do {
            try commitDurably()
        } catch {
            payments = prior.payments
            deletedStatementIdentities = prior.deletedStatementIdentities
            deletedPaymentIDs = prior.deletedPaymentIDs
            bills = prior.bills
            plan = prior.plan
            tripBudgets = prior.tripBudgets
            checkItems = prior.checkItems
            throw error
        }
    }

    /// Retain local UUIDs and authoritative source IDs, never weak matching signatures.
    /// Call only after removing the target payments from the live ledger.
    func recordPaymentDeletions(_ removed: [Payment]) {
        var seen = Set(deletedStatementIdentities)
        var seenIDs = Set(deletedPaymentIDs)
        let live = Set(payments.flatMap(\.statementIdentities))
        let liveIDs = Set(payments.map(\.id))
        for payment in removed where payment.addedBy == nil {
            if !liveIDs.contains(payment.id), seenIDs.insert(payment.id).inserted {
                deletedPaymentIDs.append(payment.id)
            }
            for evidence in payment.allStatementProvenance {
                if let identity = evidence.identity, evidence.source == identity.source,
                   !live.contains(identity), seen.insert(identity).inserted {
                    deletedStatementIdentities.append(identity)
                }
            }
        }
    }

    func commitImportedPayments(_ additions: [Payment], preservingBalanceOf cardID: Card.ID? = nil,
                                revisedAdjustments: [BalanceAdjustment]? = nil,
                                linkedPayments: [Payment] = [],
                                restoringDeletedIdentities: Set<StatementIdentity> = []) throws {
        let interval = Self.performanceSignposter.beginInterval("StatementCommit", id: Self.performanceSignposter.makeSignpostID())
        defer { Self.performanceSignposter.endInterval("StatementCommit", interval) }
        // These modes are mutually exclusive. Reject before changing any
        // account state, including the opening balance, on a direct/internal call.
        guard !isWriteBlocked, cardID == nil || revisedAdjustments == nil,
              restoringDeletedIdentities.isSubset(of: Set(deletedStatementIdentities)),
              restoringDeletedIdentities.isEmpty || !sharing.isActive else {
            throw CocoaError(.fileWriteUnknown)
        }
        let prior = snapshot
        // Validate every provenance-only replacement before any mutation.
        // Defend the durable boundary even when called without the import
        // preview/classifier. A replay cannot append the same UUID or source ID.
        var paymentIDs = Set(payments.map(\.id))
        paymentIDs.formUnion(deletedPaymentIDs)
        var claimed = Set(payments.flatMap(\.statementIdentities))
        claimed.formUnion(Set(deletedStatementIdentities).subtracting(restoringDeletedIdentities))
        for addition in additions {
            guard paymentIDs.insert(addition.id).inserted,
                  addition.addedBy == nil, addition.amount.minorUnits > 0,
                  addition.date.timeIntervalSinceReferenceDate.isFinite,
                  card(id: addition.cardID)?.isActive == true,
                  card(id: addition.cardID)?.currencyCode == addition.amount.currencyCode,
                  allowsAnchoredPaymentChange(from: nil, to: addition),
                  addition.kind != .move, addition.billID == nil,
                  addition.destinationCardID == nil, addition.destinationAmount == nil,
                  addition.destinationPlanAmount == nil, addition.destinationPlanRate == nil,
                  cardID == nil || addition.cardID == cardID else { throw CocoaError(.fileWriteUnknown) }
            guard addition.receiptEvidence == nil, addition.categoryAllocations == nil,
                  addition.linkedTransferID == nil, addition.refundedPurchaseID == nil,
                  addition.hasConsistentStatementEvidence, addition.hasValidHistoricalFX,
                  addition.statementProvenance?.booking?.matches(
                    amount: addition.amount, incoming: addition.kind == .moneyIn) ?? true,
                  (addition.additionalStatementProvenance ?? []).isEmpty else { throw CocoaError(.fileWriteUnknown) }
            for identity in addition.statementIdentities {
                guard claimed.insert(identity).inserted else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        var linkIndices: [UUID: Int] = [:]
        if !linkedPayments.isEmpty {
            guard !sharing.isActive else { throw CocoaError(.fileWriteUnknown) }
            let grouped = Dictionary(grouping: payments.indices, by: { payments[$0].id })
            let counts = Dictionary(grouping: payments.flatMap(\.statementIdentities), by: { $0 }).mapValues(\.count)
            for linked in linkedPayments {
                guard linkIndices[linked.id] == nil, let indices = grouped[linked.id], indices.count == 1,
                      let index = indices.first,
                      payments[index].addedBy == nil, payments[index].kind != .move,
                      !deletedPaymentIDs.contains(linked.id),
                      linked.amount.minorUnits > 0, linked.date.timeIntervalSinceReferenceDate.isFinite,
                      card(id: linked.cardID)?.isActive == true,
                      card(id: linked.cardID)?.currencyCode == linked.amount.currencyCode,
                      cardID == nil || linked.cardID == cardID,
                      payments[index].statementIdentities.allSatisfy({ counts[$0] == 1 }),
                      linked.hasConsistentStatementEvidence else { throw CocoaError(.fileWriteUnknown) }
                var expected = payments[index]
                let originalEvidence = expected.allStatementProvenance
                let newEvidence = linked.allStatementProvenance
                guard newEvidence.count == originalEvidence.count + 1,
                      newEvidence.starts(with: originalEvidence),
                      let evidence = newEvidence.last, let identity = evidence.identity,
                      expected.attachStatementEvidence(evidence),
                      expected == linked,
                      claimed.insert(identity).inserted else { throw CocoaError(.fileWriteUnknown) }
                linkIndices[linked.id] = index
            }
        }
        let incomingIdentities = Set((additions + linkedPayments).flatMap(\.statementIdentities))
        guard restoringDeletedIdentities.isSubset(of: incomingIdentities) else { throw CocoaError(.fileWriteUnknown) }
        // Setup asks for today's balance, which already includes this history.
        var migrationBalance: Money?
        if let cardID {
            guard !sharing.isActive, let index = cards.firstIndex(where: { $0.id == cardID }),
                  cards[index].isActive, cards[index].balanceConfidence == nil,
                  (cards[index].balanceAdjustments ?? []).isEmpty,
                  additions.allSatisfy({ $0.date < effectiveDateCutoff }) else { throw CocoaError(.fileWriteUnknown) }
            let before = balanceValuation(of: cards[index])
            guard !before.hasOverflowed else { throw CocoaError(.fileWriteUnknown) }
            migrationBalance = before.balance
            var opening = cards[index].openingBalance
            for payment in additions {
                let (adjusted, overflow) = opening.subtractingReportingOverflow(payment.movement(on: cardID))
                guard !overflow else { throw CocoaError(.fileWriteUnknown) }
                opening = adjusted
            }
            cards[index].openingBalance = opening
        }
        if let revisedAdjustments {
            guard cardID == nil, let target = additions.first?.cardID,
                  additions.allSatisfy({ $0.cardID == target }),
                  let index = cards.firstIndex(where: { $0.id == target }),
                  cards[index].balanceConfidence == nil else { throw CocoaError(.fileWriteUnknown) }
            cards[index].balanceAdjustments = revisedAdjustments
        }
        for linked in linkedPayments {
            if let index = linkIndices[linked.id] { payments[index] = linked }
        }
        payments.append(contentsOf: additions)
        if let migrationBalance, let cardID {
            guard let account = card(id: cardID) else {
                cards = prior.cards
                payments = prior.payments
                throw CocoaError(.fileWriteUnknown)
            }
            let after = balanceValuation(of: account)
            guard !after.hasOverflowed, after.balance == migrationBalance else {
                cards = prior.cards
                payments = prior.payments
                throw CocoaError(.fileWriteUnknown)
            }
        }
        if !restoringDeletedIdentities.isEmpty {
            deletedStatementIdentities.removeAll { restoringDeletedIdentities.contains($0) }
        }
        if cardID != nil || revisedAdjustments != nil || additions.contains(where: { $0.date < plan.start }) {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        // Prepare the exact post-import state before sealing the receipt.
        // commitDurably/persist repeat these idempotent derived-state steps.
        // The receipt and added payments are written in the SAME snapshot.
        statementImportRollbackLease = nil
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        if cardID == nil, revisedAdjustments == nil, linkedPayments.isEmpty,
           restoringDeletedIdentities.isEmpty, !sharing.isActive, !personalSync.isEnabled,
           prior.bills == bills, prior.plan.start == plan.start, prior.plan.end == plan.end,
           let review = makeStatementImportRollbackReview(additions),
           let digest = snapshot.statementReversalDigest() {
            let receipt = StatementImportReceipt(version: 1, batchID: UUID(),
                paymentIDs: review.paymentIDs, documentDigest: review.documentDigest,
                priorPlan: prior.plan, afterPlan: plan, cutoff: effectiveDateCutoff,
                ledgerDigest: digest)
            statementImportRollbackLease = StatementImportRollbackLease(
                review: review, generation: ledgerGeneration,
                persistenceRevision: persistenceRevision, receipt: receipt)
        }
        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            statementImportRollbackLease = nil
            if cardID != nil || revisedAdjustments != nil { cards = prior.cards }
            throw error
        }
        // An earlier edit/add undo may restore or delete pre-link state.
        // Expire only the affected undo, and only after a successful commit.
        if let previous = lastChange?.payment {
            let reimportedIdentity = !Set(previous.statementIdentities).isDisjoint(
                with: (additions + linkedPayments).flatMap(\.statementIdentities))
            if linkIndices[previous.id] != nil || additions.contains(where: { $0.id == previous.id }) || reimportedIdentity {
                clearUndo()
            }
        }
    }

    /// First slice: one bounded, authoritative, current-cycle import on a
    /// single unreconciled account. Never infer batch membership from dates or
    /// matching amounts. Weak CSV rows and balance-preserving imports require
    /// their own durable reversal policy before they can be offered for review.
    private func makeStatementImportRollbackReview(_ additions: [Payment]) -> StatementImportRollbackReview? {
        guard !additions.isEmpty, additions.count <= 500,
              let accountID = additions.first?.cardID, let account = card(id: accountID),
              account.isActive, (account.balanceAdjustments ?? []).isEmpty,
              (account.statementBalances ?? []).isEmpty,
              now >= plan.start, now < plan.end,
              additions.allSatisfy({ payment in
                  payment.cardID == accountID && payment.date >= plan.start &&
                  payment.date < plan.end && payment.date < effectiveDateCutoff &&
                  payment.statementIdentities.count == 1 && payment.attachmentFilename == nil &&
                  payment.bankAlertEvidence == nil
              }) else { return nil }
        let digests = Set(additions.map { $0.statementProvenance?.documentDigest })
        guard digests.count == 1 else { return nil }
        return StatementImportRollbackReview(id: UUID(), paymentIDs: additions.map(\.id),
            documentDigest: additions.first?.statementProvenance?.documentDigest)
    }

    /// Never serialize a stale receipt after a financial mutation. Day
    /// boundaries matter because the plan includes income through that day.
    private var currentStatementImportReceipt: StatementImportReceipt? {
        guard !isWriteBlocked, !sharing.isActive, !personalSync.isEnabled,
              let lease = statementImportRollbackLease,
              lease.generation == ledgerGeneration, lease.persistenceRevision == persistenceRevision,
              now >= plan.start, now < plan.end,
              lease.receipt.cutoff == effectiveDateCutoff, lease.receipt.afterPlan == plan else { return nil }
        return lease.receipt
    }

    /// Only ordinary local initialization rehydrates a receipt. Backup restore
    /// and sync use apply(), which intentionally discards review capabilities.
    private func restoreLocalStatementImportReceipt(_ receipt: StatementImportReceipt?) {
        guard let receipt, receipt.isWellFormed, !isWriteBlocked,
              !sharing.isActive, !personalSync.isEnabled,
              receipt.cutoff == effectiveDateCutoff, receipt.afterPlan == plan,
              snapshot.statementReversalDigest() == receipt.ledgerDigest else { return }
        let ids = Set(receipt.paymentIDs)
        let rows = payments.filter { ids.contains($0.id) }
        guard rows.count == ids.count, Set(rows.map(\.id)) == ids,
              let review = makeStatementImportRollbackReview(rows),
              review.documentDigest == receipt.documentDigest else { return }
        let fresh = StatementImportRollbackReview(id: UUID(), paymentIDs: receipt.paymentIDs,
            documentDigest: receipt.documentDigest)
        statementImportRollbackLease = StatementImportRollbackLease(
            review: fresh, generation: ledgerGeneration,
            persistenceRevision: persistenceRevision, receipt: receipt)
    }

    func reviewLatestStatementImportRollback() -> StatementImportRollbackReview? {
        guard currentStatementImportReceipt != nil else { return nil }
        return statementImportRollbackLease?.review
    }

    /// Explicit reviewed reversal only; not wired to a user-facing action yet.
    /// Use the existing atomic payment commit and deletion markers, so a stale
    /// draft or authoritative statement replay cannot silently resurrect a row.
    @discardableResult
    func reverseStatementImport(_ review: StatementImportRollbackReview) throws -> Int {
        refreshLiveClock()
        guard let current = reviewLatestStatementImportRollback(), current == review,
              let lease = statementImportRollbackLease,
              snapshot.statementReversalDigest() == lease.receipt.ledgerDigest else { throw CocoaError(.fileWriteUnknown) }
        let ids = Set(review.paymentIDs)
        let removed = payments.filter { ids.contains($0.id) }
        guard !ids.isEmpty, ids.count == review.paymentIDs.count, removed.count == ids.count,
              Set(removed.map(\.id)) == ids,
              Set(deletedPaymentIDs).isDisjoint(with: ids),
              !tripBudgets.contains(where: { !$0.paymentIDs.isDisjoint(with: ids) }),
              !checkItems.contains(where: { ids.contains($0.id) }),
              !payments.contains(where: { payment in
                  payment.refundedPurchaseID.map { ids.contains($0) } == true ||
                  payment.linkedTransferID.map { ids.contains($0) } == true
              }),
              removed.allSatisfy({ canDeletePayment($0) && $0.billID == nil && $0.kind != .move &&
                  $0.receiptEvidence == nil && $0.attachmentFilename == nil &&
                  $0.categoryAllocations == nil && $0.refundedPurchaseID == nil &&
                  $0.linkedTransferID == nil }) else { throw CocoaError(.fileWriteUnknown) }
        let prior = snapshot
        payments.removeAll { ids.contains($0.id) }
        recordPaymentDeletions(removed)
        plan = lease.receipt.priorPlan
        // The reversal and its receipt consumption share the same atomic write.
        statementImportRollbackLease = nil
        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            // Rollback restores the ledger; require a new import review rather
            // than reusing a token whose revision has changed.
            statementImportRollbackLease = nil
            throw error
        }
        statementImportRollbackLease = nil
        if let previous = lastChange?.payment, ids.contains(previous.id) { clearUndo() }
        return removed.count
    }

    func commitBillMutation(prior: [Bill], priorPlan: SpendingPlan) -> Bool {
        guard !isWriteBlocked else { return false }
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            bills = prior
            plan = priorPlan
            return false
        }
    }

    func commitDurably() throws {
        guard !isWriteBlocked, let writer else { throw CocoaError(.fileWriteUnknown) }
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        let sequence = allocateWriteSequence()
        pendingWrite?.cancel()
        do {
            try writer.write(snapshot, sequence: sequence)
            lastPersistedRevision = persistenceRevision
            saveError = nil
            didPersist()
        } catch {
            saveError = error.localizedDescription
            throw error
        }
    }

    /// Puts the check list and what answering it touched back to `before`.
    /// Refuses if either side has changed again since `after`.
    func undoCheckAnswer(_ before: MoneySnapshot, ifStill after: MoneySnapshot) -> Bool {
        guard !isWriteBlocked, payments == after.payments, checkItems == after.checkItems,
              deletedPaymentIDs == after.deletedPaymentIDs else { return false }
        let current = snapshot
        payments = before.payments
        deletedPaymentIDs = before.deletedPaymentIDs
        bills = before.bills
        plan = before.plan
        savingsGoals = before.savingsGoals
        checkItems = before.checkItems
        do {
            try commitPaymentChanges(restoring: current)
            return true
        } catch {
            savingsGoals = current.savingsGoals
            return false
        }
    }

    private func apply(_ snapshot: MoneySnapshot) {
        clearTransientState(pruneOrphans: false)
        widgetLedgerID = snapshot.widgetLedgerID
        tripBudgets = snapshot.tripBudgets
        merchantRules = snapshot.merchantRules
        favoritePayments = snapshot.favoritePayments
        recurringIncomes = snapshot.recurringIncomes
        customCategories = snapshot.customCategories
        savingsGoals = snapshot.savingsGoals
        cards = snapshot.cards
        payments = snapshot.payments
        deletedStatementIdentities = snapshot.deletedStatementIdentities
        deletedPaymentIDs = snapshot.deletedPaymentIDs
        bills = CycleRoller.materialize(snapshot.bills, before: snapshot.plan.end, calendar: calendar)
        plan = snapshot.plan
        checkItems = snapshot.checkItems
        debts = snapshot.debts
        things = snapshot.things
        netWorthHistory = snapshot.netWorthHistory
        archivedCycles = snapshot.archivedCycles
        unseenCycleSummary = snapshot.unseenCycleSummary
        defaultCardID = snapshot.defaultCardID
        valueBills()
    }

    func clearUndo(pruneOrphans: Bool = true) {
        let clearedAttachment = lastChange.flatMap { change -> String? in
            if case .deleted(let payment, _, _) = change { return payment.attachmentFilename }
            return nil
        }
        undoTask?.cancel()
        undoTask = nil
        undoRevision &+= 1
        lastChange = nil
        if pruneOrphans, clearedAttachment != nil {
            scheduleAttachmentOrphanPrune()
        }
    }

    func cancelPendingAttachmentOrphanPrune() {
        orphanPruneLease?.cancel()
        orphanPruneLease = nil
        orphanPruneGeneration &+= 1
        orphanPruneTask?.cancel()
        orphanPruneTask = nil
    }

    private func currentReferencedAttachments() -> Set<String> {
        var referenced = Set(payments.compactMap(\.attachmentFilename))
        if let undoFilename = lastChange?.payment.attachmentFilename {
            referenced.insert(undoFilename)
        }
        return referenced
    }

    /// Read the actual retained recovery generation, not the current in-memory
    /// ledger. If it is inaccessible or damaged, keep files for a later retry.
    private func recoveryAttachmentReferences() -> Set<String>? {
        guard let directory = recoverySnapshotDirectory else { return [] }
        return MoneySnapshot.recoveryAttachmentReferences(in: directory)
    }

    /// Ordinary payment/account deletion may release a live reference, but
    /// the last known-good ledger must still be able to open its receipts.
    /// Full data erasure bypasses this retention through the existing erase marker.
    func deleteAttachmentsPreservingRecovery(_ filenames: Set<String>) {
        guard !filenames.isEmpty, let retained = recoveryAttachmentReferences() else { return }
        let live = Set(payments.compactMap(\.attachmentFilename))
        let removable = filenames.subtracting(retained).subtracting(live)
        AttachmentStore.removeUnprotectedFiles(Array(removable), in: receiptDirectory)
    }

    /// Removes attachment files no longer referenced by any payment, active undo
    /// window, recovery generation or in-flight staging operation.
    func pruneOrphanedAttachments(in folder: URL? = nil) {
        guard !isWriteBlocked else { return }
        cancelPendingAttachmentOrphanPrune()
        guard let recovery = recoveryAttachmentReferences() else { return }
        AttachmentStore.pruneOrphans(keeping: currentReferencedAttachments().union(recovery), in: folder ?? receiptDirectory)
    }

    /// Coordinates directory inspection and deletion off `@MainActor` while computing
    /// referenced filenames freshly on `@MainActor` after listing, cancelling superseded
    /// runs, and re-checking in-flight protection under lock immediately before removal.
    @discardableResult
    func runAttachmentOrphanPrune(
        in overrideFolder: URL? = nil,
        beforeDelete: (@MainActor () async -> Void)? = nil
    ) async -> Int {
        guard !isWriteBlocked, writer != nil else { return 0 }
        let folder = overrideFolder ?? receiptDirectory
        cancelPendingAttachmentOrphanPrune()
        let generation = orphanPruneGeneration
        let lease = AttachmentStore.PruneLease()
        orphanPruneLease = lease
        defer {
            if orphanPruneLease === lease { orphanPruneLease = nil }
        }

        let recoveryDirectory = recoverySnapshotDirectory
        let (onDisk, retained) = await Task.detached(priority: .utility) {
            let files = AttachmentStore.listFilenames(in: folder)
            let recovery: Set<String>?
            if let recoveryDirectory {
                recovery = MoneySnapshot.recoveryAttachmentReferences(in: recoveryDirectory)
            } else {
                recovery = []
            }
            return (files, recovery)
        }.value

        if let beforeDelete {
            await beforeDelete()
        }

        guard !Task.isCancelled, generation == orphanPruneGeneration, !isWriteBlocked, let retained else { return 0 }
        let referenced = currentReferencedAttachments().union(retained).union(AttachmentStore.protectedInFlightFilenames())
        let candidates = onDisk.filter { !referenced.contains($0) }
        guard !candidates.isEmpty else { return 0 }

        return await Task.detached(priority: .utility) {
            AttachmentStore.removeUnprotectedFiles(candidates, in: folder, lease: lease)
        }.value
    }

    func scheduleAttachmentOrphanPrune(in folder: URL? = nil) {
        guard !isWriteBlocked, writer != nil else { return }
        cancelPendingAttachmentOrphanPrune()
        orphanPruneTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            // The run establishes its own lease. Do not cancel this task when
            // superseding a previous run at the beginning of that operation.
            self.orphanPruneTask = nil
            _ = await self.runAttachmentOrphanPrune(in: folder)
        }
    }

    /// Undo and notices belong to the data they were about.
    private func clearTransientState(pruneOrphans: Bool = true) {
        cancelPendingAttachmentOrphanPrune()
        ledgerGeneration = UUID()
        statementImportRollbackLease = nil
        historicalRecoveryCursor = nil
        historicalRecoveryOperation = nil
        // A bounded old transport may finish; generation checks reject it.
        // Do not cancel from here: the replacement ledger can refresh independently.
        currentRateRefreshFlight = nil
        isRefreshingExchangeRates = false
        exchangeRateRefreshFailed = false
        clearUndo(pruneOrphans: pruneOrphans)
        clearNotice()
    }

    func offerUndo(_ change: UndoableChange, window: Duration = FinancialInteractionTiming.undoWindow) {
        // Expiring a previous deletion also releases its attachment reference.
        clearUndo()
        lastChange = change
        let revision = undoRevision
        undoTask = Task { [weak self] in
            do { try await Task.sleep(for: window) } catch { return }
            guard !Task.isCancelled, let self, self.undoRevision == revision else { return }
            self.clearUndo()
        }
    }
}

// MARK: Custom category metadata and atomic reassignment

extension MoneyStore {
    enum CategoryProblem: Error, Equatable {
        case writeBlocked, invalidNameOrSymbol, duplicateName, notFound, invalidReplacement, limitOverflow
    }

    func categoryDetails(_ category: SpendCategory) -> CustomCategory? {
        guard case .custom(let id) = category else { return nil }
        return customCategories.first { $0.id == id }
    }

    func categories(isIncome: Bool) -> [SpendCategory] {
        (isIncome ? SpendCategory.incoming : SpendCategory.spending)
            + customCategories.filter { $0.isIncome == isIncome }.map(\.category)
    }

    func categoryName(_ category: SpendCategory, locale: Locale = AppLanguage.activeEffectiveLocale()) -> String {
        categoryDetails(category)?.name ?? AppLanguage.localized(category.title, locale: locale)
    }

    func categorySymbol(_ category: SpendCategory) -> String {
        categoryDetails(category)?.systemImage ?? category.systemImage
    }

    private func validatedCategory(id: UUID, name: String, symbol: String, tint: CustomCategory.Tint, isIncome: Bool) throws -> CustomCategory {
        guard !isWriteBlocked else { throw CategoryProblem.writeBlocked }
        guard let candidate = CustomCategory(id: id, name: name, systemImage: symbol, tint: tint, isIncome: isIncome) else {
            throw CategoryProblem.invalidNameOrSymbol
        }
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        let key = normalized(candidate.name)
        guard !customCategories.contains(where: { $0.id != id && normalized($0.name) == key }),
              !SpendCategory.allCases.contains(where: { normalized(String(localized: $0.title)) == key || normalized($0.rawValue) == key }) else {
            throw CategoryProblem.duplicateName
        }
        return candidate
    }

    @discardableResult
    func addCategory(name: String, symbol: String, tint: CustomCategory.Tint, isIncome: Bool = false) throws -> CustomCategory {
        let value = try validatedCategory(id: UUID(), name: name, symbol: symbol, tint: tint, isIncome: isIncome)
        customCategories.append(value)
        persist()
        return value
    }

    @discardableResult
    func updateCategory(id: UUID, name: String, symbol: String, tint: CustomCategory.Tint) throws -> CustomCategory {
        guard let index = customCategories.firstIndex(where: { $0.id == id }) else { throw CategoryProblem.notFound }
        let value = try validatedCategory(id: id, name: name, symbol: symbol, tint: tint, isIncome: customCategories[index].isIncome)
        customCategories[index] = value
        persist()
        return value
    }

    /// Validate everything before changing any record; one snapshot contains every reassignment.
    func deleteCategory(id: UUID, replacement: SpendCategory = .other) throws {
        guard !isWriteBlocked else { throw CategoryProblem.writeBlocked }
        guard let old = customCategories.first(where: { $0.id == id }) else { throw CategoryProblem.notFound }
        let category = old.category
        guard replacement != category, categories(isIncome: old.isIncome).contains(replacement) else {
            throw CategoryProblem.invalidReplacement
        }
        // Bills and category limits are spending records even if malformed data
        // previously associated them with an income category.
        let expenseReplacement = categories(isIncome: false).contains(replacement) ? replacement : .other
        var nextPlan = plan
        if let limit = nextPlan.categoryLimits.removeValue(forKey: category) {
            let (sum, overflow) = (nextPlan.categoryLimits[expenseReplacement] ?? 0).addingReportingOverflow(limit)
            guard !overflow else { throw CategoryProblem.limitOverflow }
            nextPlan.categoryLimits[expenseReplacement] = sum
        }
        let nextPayments = payments.map { payment -> Payment in
            guard payment.allocatedCategories.contains(category) else { return payment }
            var value = payment
            value.replaceAllocatedCategory(category, with: categories(isIncome: payment.kind == .moneyIn).contains(replacement) ? replacement : .other)
            return value
        }
        let nextBills = bills.map { bill -> Bill in
            guard bill.category == category else { return bill }
            var value = bill
            value.category = expenseReplacement
            value.systemImage = categorySymbol(expenseReplacement)
            return value
        }
        let nextCheckItems = checkItems.map { item -> CheckItem in
            guard item.suggestedCategory == category else { return item }
            var value = item
            value.suggestedCategory = expenseReplacement
            return value
        }
        clearUndo()
        payments = nextPayments
        bills = nextBills
        plan = nextPlan
        checkItems = nextCheckItems
        favoritePayments = favoritePayments.map { favorite in
            var updated = favorite
            if updated.category == category { updated.category = expenseReplacement }
            return updated
        }
        let incomeReplacement = categories(isIncome: true).contains(replacement) ? replacement : .income
        recurringIncomes = recurringIncomes.map { income in
            var updated = income
            if updated.category == category { updated.category = incomeReplacement }
            return updated
        }
        merchantRules.removeAll { $0.category == category }
        customCategories.removeAll { $0.id == id }
        persist()
    }
}


// MARK: Favorites (personal metadata, never shared-plan transactions)
extension MoneyStore {
    func favorite(for payment: Payment) -> FavoritePayment? {
        favoritePayments.first { $0.matches(payment) }
    }

    @discardableResult
    func saveFavorite(_ favorite: FavoritePayment) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, favorite.amount.minorUnits > 0,
              categories(isIncome: false).contains(favorite.category),
              cards.contains(where: { $0.currencyCode == favorite.amount.currencyCode }),
              !favoritePayments.contains(where: { other in
                  other.id != favorite.id && other.matches(favorite.payment(cardID: other.id, date: now))
              }) else { return false }
        let previous = favoritePayments
        if let index = favoritePayments.firstIndex(where: { $0.id == favorite.id }) {
            favoritePayments[index] = favorite
        } else {
            guard favoritePayments.count < 30 else { return false }
            favoritePayments.append(favorite)
        }
        return commitFavorites(previous: previous)
    }

    @discardableResult
    func removeFavorite(id: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, favoritePayments.contains(where: { $0.id == id }) else { return false }
        let previous = favoritePayments
        favoritePayments.removeAll { $0.id == id }
        return commitFavorites(previous: previous)
    }

    private func commitFavorites(previous: [FavoritePayment]) -> Bool {
        guard writer != nil else { persist(syncShared: false); return true }
        let priorPlan = plan
        let priorBills = bills
        do {
            try commitDurably()
            return true
        } catch {
            favoritePayments = previous
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    func favoriteQuickLogItems(for card: Card) -> [QuickLogItem] {
        guard !sharing.isActive else { return [] }
        var seen = Set<QuickLogRanking.Key>()
        return favoritePayments.compactMap { favorite in
            guard favorite.amount.currencyCode == card.currencyCode, favorite.amount.minorUnits > 0,
                  categories(isIncome: false).contains(favorite.category) else { return nil }
            let payment = favorite.payment(cardID: card.id, date: now)
            guard seen.insert(QuickLogRanking.Key(payment)).inserted else { return nil }
            return QuickLogItem(template: payment, count: 0)
        }
    }
}


extension MoneyStore {
    /// Only a completed, category-corrected capture with the same exact
    /// normalized merchant may suggest remembering a category for next time.
    func proposeMerchantCorrection(from capture: CheckItem, generation: UUID) -> MerchantRuleCorrection? {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              !checkItems.contains(where: { $0.id == capture.id }),
              let payment = payments.first(where: { $0.id == capture.id }),
              payment.kind == .moneyOut, payment.isEveryday, payment.addedBy == nil,
              payment.categoryAllocations == nil, payment.category != capture.suggestedCategory,
              categories(isIncome: false).contains(payment.category) else { return nil }
        let key = MerchantRule.normalized(capture.merchant)
        guard !key.isEmpty, key == MerchantRule.normalized(payment.note),
              payment.note.count <= TextLimit.name,
              !payment.note.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let prior = merchantRules.first { $0.kind == .moneyOut && MerchantRule.normalized($0.merchant) == key }
        guard prior?.category != payment.category else { return nil }
        var next = prior ?? MerchantRule(merchant: payment.note, kind: .moneyOut, category: payment.category)
        next.category = payment.category
        return MerchantRuleCorrection(payment: payment, previousRule: prior, proposedRule: next, generation: generation)
    }

    /// Confirmation is a separate durable preference write. A failed rule write
    /// must not undo the already saved payment or overwrite a newer rule.
    @discardableResult
    func rememberMerchantCorrection(_ correction: MerchantRuleCorrection) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, correction.generation == ledgerGeneration,
              payments.contains(correction.payment), correction.payment.isEveryday,
              correction.payment.addedBy == nil, correction.payment.categoryAllocations == nil,
              correction.proposedRule.kind == correction.payment.kind,
              correction.proposedRule.category == correction.payment.category,
              MerchantRule.normalized(correction.proposedRule.merchant) == MerchantRule.normalized(correction.payment.note) else { return false }
        let current = merchantRules.first {
            $0.kind == correction.proposedRule.kind &&
                MerchantRule.normalized($0.merchant) == MerchantRule.normalized(correction.proposedRule.merchant)
        }
        guard current == correction.previousRule else { return false }
        return saveMerchantRule(correction.proposedRule)
    }

    /// Settings editor may remain open while another capture saves a rule or
    /// the ledger is replaced. Never overwrite a newer preference or resurrect
    /// a deleted rule from a stale draft.
    @discardableResult
    func saveReviewedMerchantRule(_ rule: MerchantRule, original: MerchantRule?, generation: UUID) -> Bool {
        guard generation == ledgerGeneration, original.map({ $0.id == rule.id }) ?? true,
              merchantRules.first(where: { $0.id == rule.id }) == original else { return false }
        return saveMerchantRule(rule)
    }

    @discardableResult
    func saveMerchantRule(_ rule: MerchantRule) -> Bool {
        let key = MerchantRule.normalized(rule.merchant)
        guard !isWriteBlocked, !sharing.isActive, !key.isEmpty,
              rule.kind != .move, categories(isIncome: rule.kind == .moneyIn).contains(rule.category) else { return false }
        let previous = merchantRules
        guard !rule.conflicts(with: merchantRules) else { return false }
        if let index = merchantRules.firstIndex(where: { $0.id == rule.id }) {
            merchantRules[index] = rule
        } else {
            guard merchantRules.count < 200 else { return false }
            merchantRules.append(rule)
        }
        return commitMerchantRules(previous: previous)
    }

    @discardableResult
    func removeMerchantRule(_ id: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive else { return false }
        let previous = merchantRules
        merchantRules.removeAll { $0.id == id }
        return commitMerchantRules(previous: previous)
    }

    private func commitMerchantRules(previous: [MerchantRule]) -> Bool {
        guard writer != nil else { persist(syncShared: false); return true }
        let priorPlan = plan
        let priorBills = bills
        do {
            try commitDurably()
            return true
        } catch {
            merchantRules = previous
            plan = priorPlan
            bills = priorBills
            return false
        }
    }
}


extension MoneyStore {
    func tripSummary(_ trip: TripBudget) -> TripBudget.Summary {
        let ledger = payments
        if tripIndex?.revision != revision {
            tripIndex = (revision, Dictionary(ledger.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        let index = tripIndex?.payments ?? [:]
        return trip.summary(payments: trip.paymentIDs.compactMap { index[$0] },
                            currency: trip.limit?.currencyCode ?? currencyCode)
    }

    @discardableResult
    func saveTripBudget(_ draft: TripBudget) -> Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isWriteBlocked, !sharing.isActive, !name.isEmpty,
              draft.limit.map({ $0.minorUnits > 0 && Locale.commonISOCurrencyCodes.contains($0.currencyCode) }) ?? true else { return false }
        var value = draft
        value.name = String(name.prefix(TextLimit.name))
        let eligible = Set(payments.filter { $0.isSpending && $0.addedBy == nil }.map(\.id))
        value.paymentIDs = value.paymentIDs.intersection(eligible)
        let prior = tripBudgets
        if let index = tripBudgets.firstIndex(where: { $0.id == value.id }) {
            tripBudgets[index] = value
        } else {
            guard tripBudgets.count < 100 else { return false }
            tripBudgets.append(value)
        }
        return commitTripBudgets(prior)
    }

    @discardableResult
    func removeTripBudget(_ id: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, tripBudgets.contains(where: { $0.id == id }) else { return false }
        let prior = tripBudgets
        tripBudgets.removeAll { $0.id == id }
        return commitTripBudgets(prior)
    }

    private func commitTripBudgets(_ prior: [TripBudget]) -> Bool {
        guard writer != nil else { persist(syncShared: false); return true }
        let priorPlan = plan
        let priorBills = bills
        do {
            try commitDurably()
            return true
        } catch {
            tripBudgets = prior
            plan = priorPlan
            bills = priorBills
            return false
        }
    }
}
