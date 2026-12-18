import SwiftUI

struct RootTabView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = AppTab.today
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    /// Also read by capture, Siri and widgets, which wait for it.
    @AppStorage("hasFinishedOnboarding") private var onboarded = false

    var body: some View {
        Group {
            if onboarded {
                TabView(selection: $tab) {
                    Tab("Today", systemImage: "house", value: AppTab.today) {
                        TodayView(showHistory: { tab = .history })
                    }
                    Tab("Plan", systemImage: "calendar", value: AppTab.plan) {
                        PlanView()
                    }
                    Tab("History", systemImage: "clock", value: AppTab.history) {
                        HistoryView()
                    }
                }
            } else {
                OnboardingView {
                    tab = .today
                    onboarded = true
                    AppLock.shared.updateOnboarding(true)
                }
            }
        }
        .tint(KoppiColor.accent)
        .preferredColorScheme(appearance.scheme)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { AppLock.shared.background() }
            // Cover now, not on the next redraw: SwiftUI holds that back until the
            // app returns, which left money readable. `.inactive` hides it from the
            // app switcher too.
            guard phase == .active else {
                let lock = AppLock.shared
                LockCover.show(lock.isLocked || (lock.isEnabled && !lock.isBusy))
                return
            }
            AppLock.shared.foreground()
            LockCover.show(AppLock.shared.isLocked)
            Task { await AppLock.shared.automaticUnlock() }
            store.refreshLiveClock(force: true)
            store.drainPendingWatchExpenses()
            _ = store.saveNetWorthObservation()
            Task { await store.recoverPendingHistory() }
            Task {
                await KoppiPulse.refresh(store: store, endExpired: true)
                await Reminders.reschedule(for: store)
            }
        }
        .onChange(of: AppLock.shared.isLocked) { _, locked in
            LockCover.show(locked)
            // A widget tap that arrived while locked opens once the app is unlocked.
            if !locked {
                AppRouter.shared.replayDeferred(isReady: onboarded, locked: false)
                store.drainPendingWatchExpenses()
            }
        }
        // Widget and Island taps (moneyapp://add, moneyapp://checklist). They only
        // open screens, and wait for onboarding and the lock.
        .onOpenURL { url in
            tab = url.host() == "plan" ? .plan : .today
            AppRouter.shared.open(url)
        }
        .onAppear {
            AppLock.shared.updateOnboarding(onboarded)
            LockCover.show(AppLock.shared.isLocked)
        }
        .task { await AppLock.shared.automaticUnlock() }
        #if DEBUG
        // The demo store never saves, so it never tells the widgets anything.
        // Publish by hand here so they can be checked against the numbers on screen.
        .task { store.publishWidgetSnapshot() }
        .onChange(of: store.widgetSnapshot) { _, _ in store.publishWidgetSnapshot() }
        #endif
    }
}

struct NotBuiltYet: View {
    let title: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "hammer")
        } description: {
            Text(verbatim: "This screen isn't built yet.")
        }
    }
}
