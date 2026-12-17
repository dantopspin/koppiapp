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
            guard phase == .active else { return }
            AppLock.shared.foreground()
            Task { await AppLock.shared.automaticUnlock() }
            store.refreshLiveClock(force: true)
            Task {
                await KoppiPulse.refresh(store: store, endExpired: true)
                await Reminders.reschedule(for: store)
            }
        }
        .onChange(of: AppLock.shared.isLocked) { _, locked in LockCover.show(locked) }
        .task {
            // There's no onboarding screen yet: the app opens straight to Today.
            AppLock.shared.updateOnboarding(true)
            LockCover.show(AppLock.shared.isLocked)
            await AppLock.shared.automaticUnlock()
        }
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
