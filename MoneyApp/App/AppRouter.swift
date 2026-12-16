import Foundation
import Observation
import OSLog

/// Window-level presentation state: which tab is showing and which sheets are up.
/// Lives at the scene root so any screen, a widget link, a Home Screen quick action
/// or a notification can open Add, the Check list or Settings.
@MainActor
@Observable
final class AppRouter {
    /// One per app: UIKit entry points (quick actions, notifications) have no environment.
    static let shared = AppRouter()

    // Keep the security-scoped URL in memory only, until setup creates the card.
    var onboardingCSV: URL?

    enum ExternalRoute: Equatable {
        case today, plan, add, voice, snap, checkList, settings
    }
    private(set) var deferredRoute: ExternalRoute?

    /// Latest sanitized route wins; no URL payload or financial data is retained.
    func receive(_ route: ExternalRoute, isReady: Bool, locked: Bool) {
        guard isReady else { return }
        if locked {
            deferredRoute = route
        } else {
            deferredRoute = nil
            applyExternal(route)
        }
    }

    func replayDeferred(isReady: Bool, locked: Bool) {
        guard isReady, !locked, let route = deferredRoute else { return }
        deferredRoute = nil
        applyExternal(route)
    }

    func clearForLock() {
        cancelManualEntryHandoff()
        sheet = nil
        todayDestination = nil
        historyDestination = nil
        planRequest = nil
        cancelTutorials()
        requestedTutorialTabs.removeAll()
        reviewSavedPaymentID = nil
    }

    func clearForWriteBlock() {
        deferredRoute = nil
        clearForLock()
    }

    private func applyExternal(_ route: ExternalRoute) {
        clearForLock()
        selectedTab = .today
        switch route {
        case .today: break
        case .plan: selectedTab = .plan
        case .add: presentAdd()
        case .voice: presentVoice()
        case .snap: presentSnap()
        case .checkList: presentCheckList()
        case .settings: presentSettings()
        }
    }

    var selectedTab: AppTab = .today {
        didSet {
            guard let replay = tutorialReplay else { return }
            if selectedTab != replay.replayTab { cancelTutorials() }
        }
    }
    var historyDestination: HistoryDestination?

    enum PlanRequest: Equatable { case bills, addBill, editPlan }
    var planRequest: PlanRequest?

    func openPlan(_ request: PlanRequest) {
        selectedTab = .plan
        planRequest = request
    }
    /// The custom tab control restores pop-to-root and scroll-to-top on re-tap.
    struct TabRetapEvent: Equatable {
        let tab: AppTab
        let nonce: Int
    }
    var tabRetapEvent: TabRetapEvent?
    @ObservationIgnored private var retapNonce = 0

    func handleTabTap(_ tab: AppTab) {
        guard !isTouring else { return }
        if tutorialReplay != nil { cancelTutorials() }
        if selectedTab == tab {
            retapNonce += 1
            tabRetapEvent = TabRetapEvent(tab: tab, nonce: retapNonce)
        } else {
            selectedTab = tab
        }
        noteTabInteraction(tab)
    }
    /// App opens this run: the cold launch is 1, each return from the background adds one.
    /// Pulling down Notification or Control Center (inactive → active) isn't an open.
    private(set) var opens = 1
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored private(set) var shouldRollOnOpen = true
    @ObservationIgnored var didIntroducePlans = false
    /// The open that Today's number last rolled for, so it rolls once per open.
    @ObservationIgnored var rolledForOpen = 0

    func sceneDidEnterBackground(at instant: ContinuousClock.Instant = .now) {
        requestedTutorialTabs.removeAll()
        cancelTutorials()
        if backgroundedAt == nil { backgroundedAt = instant }
    }

    func sceneDidBecomeActive(at instant: ContinuousClock.Instant = .now) {
        guard let backgroundedAt else { return }
        self.backgroundedAt = nil
        shouldRollOnOpen = instant - backgroundedAt >= .seconds(10)
        opens += 1
    }

    /// The one window-level sheet that's up, if any. One value instead of a flag per
    /// sheet, so two can never be "open" at once and a new request replaces the old.
    var sheet: AppSheet? {
        didSet {
            if let replay = tutorialReplay {
                if replay == .voice, oldValue == .voice, sheet != .voice {
                    cancelTutorials()
                } else if replay != .voice && sheet != nil {
                    cancelTutorials()
                }
            }
        }
    }
    private(set) var pendingManualEntry = false

    /// Present Add only after the receipt sheet has actually dismissed.
    func requestManualEntryFromReceipt() {
        guard sheet == .snap else { return }
        pendingManualEntry = true
        sheet = nil
    }

    @discardableResult
    func completeManualEntryHandoff(isReady: Bool, locked: Bool) -> Bool {
        guard pendingManualEntry else { return false }
        pendingManualEntry = false
        guard isReady, !locked, sheet == nil else { return false }
        presentAdd()
        return true
    }

    func cancelManualEntryHandoff() { pendingManualEntry = false }

    /// One-shot event emitted only after the root Add sheet has dismissed.
    var reviewSavedPaymentID: UUID?

    /// The button the Add sheet grows out of; nil from a widget, link or shortcut.
    var addSourceID: String? {
        guard case .add(let source) = sheet else { return nil }
        return source
    }

    @ObservationIgnored private var addPresentationSignpost: OSSignpostIntervalState?

    func presentAdd() {
        presentAdd(from: nil)
    }

    func presentAdd(from sourceID: String?) {
        cancelManualEntryHandoff()
        if let prior = addPresentationSignpost {
            MoneyStore.performanceSignposter.endInterval("AddPaymentPresentation", prior)
        }
        addPresentationSignpost = MoneyStore.performanceSignposter.beginInterval(
            "AddPaymentPresentation",
            id: MoneyStore.performanceSignposter.makeSignpostID()
        )
        sheet = .add(source: sourceID)
    }

    func finishAddPresentationSignpost() {
        if let state = addPresentationSignpost {
            addPresentationSignpost = nil
            MoneyStore.performanceSignposter.endInterval("AddPaymentPresentation", state)
        }
        MoneyStore.performanceSignposter.emitEvent("AddPaymentKeypadReady")
    }

    func presentVoice() {
        cancelManualEntryHandoff()
        sheet = .voice
    }

    func presentSnap() {
        cancelManualEntryHandoff()
        sheet = .snap
    }

    func presentCheckList() {
        cancelManualEntryHandoff()
        sheet = .checkList
    }

    /// Settings is a full page pushed on Today, not a sheet.
    func presentSettings() {
        cancelManualEntryHandoff()
        sheet = nil
        cancelTutorials()
        selectedTab = .today
        todayDestination = .settings
    }

    /// External entry points (notifications, system Notification Settings) must not
    /// queue Settings while onboarding is still running.
    func presentSettingsIfReady(isReady: Bool? = nil) {
        guard isReady ?? self.isReady else { return }
        receive(.settings, isReady: true, locked: isReady == nil && AppLock.shared.isLocked)
    }

    /// Clears transient navigation and modal state when entering or leaving onboarding.
    func resetForOnboarding() {
        clearForWriteBlock()
        selectedTab = .today
    }

    /// What Today has pushed, if anything. Settings hides the tab bar.
    var todayDestination: TodayDestination?
    /// Set by RootView when onboarding finishes; Today's card stack reads it once to
    /// play its arrival (cards rising into place) and clears it.
    @ObservationIgnored var isArrivingFromOnboarding = false
    /// True while the first-run tour is on screen. The tab bar dims and stops taking
    /// taps and VoiceOver focus, so the tour is modal across the whole window.
    var isTouring = false
    /// A deliberate interaction, never launch, geometry or a background update.
    /// Session-only; durable completion still uses existing TutorialProgress.
    private var requestedTutorialTabs: Set<AppTab> = []

    var todayGuidanceRequested: Bool { hasRequestedTabGuidance(.today) }

    func hasRequestedTabGuidance(_ tab: AppTab) -> Bool {
        requestedTutorialTabs.contains(tab)
    }

    func noteTabInteraction(_ tab: AppTab) {
        guard selectedTab == tab, !isTouring, !requestedTutorialTabs.contains(tab) else { return }
        requestedTutorialTabs.insert(tab)
    }

    func noteTodayInteraction() { noteTabInteraction(.today) }

    private(set) var tutorialOwner: TutorialFeature?
    private(set) var tutorialReplay: TutorialFeature?
    @ObservationIgnored private var replayHasActivatedBudget = true
    private(set) var tutorialReminderOwner: TutorialFeature?

    func beginTutorial(_ feature: TutorialFeature) -> Bool {
        guard tutorialOwner == nil, tutorialReminderOwner == nil, !isTouring,
              !AppLock.shared.isLocked,
              tutorialReplay == nil || tutorialReplay == feature else { return false }
        tutorialOwner = feature
        isTouring = true
        return true
    }

    @discardableResult
    func finishTutorial(_ feature: TutorialFeature, outcome: TutorialOutcome,
                        defaults: UserDefaults = .standard, offerReminder: Bool = true) -> Bool {
        guard tutorialOwner == feature else { return false }
        tutorialOwner = nil
        isTouring = false
        if tutorialReplay == feature {
            guard outcome != .interrupted else { tutorialReplay = nil; return false }
            // A deliberately dismissed replay must not immediately auto-show.
            _ = TutorialProgress.record(feature, outcome: outcome, defaults: defaults, manualReplay: true)
            advanceTutorialReplay(after: feature)
            return false
        }
        let remind = TutorialProgress.record(feature, outcome: outcome, defaults: defaults, offerReminder: offerReminder)
        if remind { tutorialReminderOwner = feature }
        return remind
    }

    func interruptTutorial(_ feature: TutorialFeature) {
        guard tutorialOwner == feature else { return }
        _ = finishTutorial(feature, outcome: .interrupted)
    }

    func dismissTutorialReminder(_ feature: TutorialFeature) {
        if tutorialReminderOwner == feature { tutorialReminderOwner = nil }
    }

    func cancelTutorials() {
        tutorialOwner = nil
        tutorialReplay = nil
        tutorialReminderOwner = nil
        isTouring = false
    }

    /// Never leave replay eligibility locked to a destination with no target.
    func expireTutorialReplay(_ feature: TutorialFeature) {
        guard tutorialReplay == feature, tutorialOwner == nil else { return }
        cancelTutorials()
    }

    func startTutorialReplay(hasActivatedBudget: Bool = true) {
        cancelTutorials()
        replayHasActivatedBudget = hasActivatedBudget
        sheet = nil
        historyDestination = nil
        todayDestination = nil
        let first = TutorialFeature.replayOrder(hasActivatedBudget: hasActivatedBudget).first
        tutorialReplay = first
        selectedTab = first?.replayTab ?? .today
    }

    private func advanceTutorialReplay(after feature: TutorialFeature) {
        let order = TutorialFeature.replayOrder(hasActivatedBudget: replayHasActivatedBudget)
        guard let index = order.firstIndex(of: feature) else { cancelTutorials(); return }
        let masked = UserDefaults.standard.bool(forKey: "today.maskBalances")
        let next = order.dropFirst(index + 1).first { !masked || $0.planDestination == nil }
        tutorialReplay = next
        guard let next else {
            if sheet == .voice { sheet = nil }
            return
        }
        selectedTab = next.replayTab
        switch next {
        case .today: todayDestination = nil
        case .history: historyDestination = nil
        case .plan: planRequest = .bills
        case .voice: presentVoice()
        default: break // PlanView owns its pushed destinations.
        }
    }
    /// Nothing outside the app may open a screen before onboarding is done.
    private var isReady: Bool {
        UserDefaults.standard.bool(forKey: "hasFinishedOnboarding")
    }

    /// Links from the widget: moneyapp://today and moneyapp://add.
    /// Anyone can call a URL scheme, so it only ever opens screens: it never
    /// saves, deletes or reads out data, and unknown hosts do nothing.
    func open(_ url: URL) {
        open(url, isReady: isReady, locked: AppLock.shared.isLocked)
    }

    func open(_ url: URL, isReady: Bool, locked: Bool = false) {
        guard url.scheme == "moneyapp", isReady else { return }
        switch url.host() {
        case "today": receive(.today, isReady: true, locked: locked)
        case "plan": receive(.plan, isReady: true, locked: locked)
        case "add": receive(.add, isReady: true, locked: locked)
        case "voice": receive(.voice, isReady: true, locked: locked)
        case "snap": receive(.snap, isReady: true, locked: locked)
        case "checklist": receive(.checkList, isReady: true, locked: locked)
        default: break
        }
    }

    func receiveCapture(_ target: CaptureLaunchTarget, isReady: Bool, locked: Bool) {
        let route: ExternalRoute = switch target {
        case .type: .add
        case .say: .voice
        case .snap: .snap
        }
        receive(route, isReady: isReady, locked: locked)
    }

    func perform(_ action: QuickAction) {
        let route: ExternalRoute = switch action {
        case .add: .add
        case .voice: .voice
        case .snap: .snap
        case .checkList: .checkList
        }
        receive(route, isReady: isReady, locked: AppLock.shared.isLocked)
    }
}

/// The sheets the window can show. Add carries the button it grows out of.
enum AppSheet: Identifiable, Hashable {
    case add(source: String?)
    case voice
    case snap
    case importFile
    case checkList

    var id: String {
        switch self {
        case .add: "add"
        case .voice: "voice"
        case .snap: "snap"
        case .importFile: "import"
        case .checkList: "checkList"
        }
    }
}
