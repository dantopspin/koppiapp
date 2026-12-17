import SwiftUI

struct RootTabView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = AppTab.today

    var body: some View {
        TabView(selection: $tab) {
            Tab("Today", systemImage: "house", value: AppTab.today) {
                TodayView(showHistory: { tab = .history })
            }
            Tab("Plan", systemImage: "calendar", value: AppTab.plan) {
                NotBuiltYet(title: "Plan")
            }
            Tab("History", systemImage: "clock", value: AppTab.history) {
                NotBuiltYet(title: "History")
            }
        }
        .tint(KoppiColor.accent)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            store.refreshLiveClock(force: true)
            Task { await KoppiPulse.refresh(store: store, endExpired: true) }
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
