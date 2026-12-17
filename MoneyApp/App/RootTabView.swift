import SwiftUI

struct RootTabView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = AppTab.today
    @AppStorage(Appearance.key) private var appearance = Appearance.system

    var body: some View {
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
            _ = store.saveNetWorthObservation()
            Task {
                await KoppiPulse.refresh(store: store, endExpired: true)
                await Reminders.reschedule(for: store)
            }
        }
        .onChange(of: AppLock.shared.isLocked) { _, locked in LockCover.show(locked) }
        .onAppear {
            // There's no onboarding screen yet: the app opens straight to Today.
            // Capture, Siri and widgets refuse to run until this is set.
            UserDefaults.standard.set(true, forKey: "hasFinishedOnboarding")
            AppLock.shared.updateOnboarding(true)
            LockCover.show(AppLock.shared.isLocked)
        }
        .task { await AppLock.shared.automaticUnlock() }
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
