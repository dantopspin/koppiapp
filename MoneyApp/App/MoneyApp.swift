import SwiftUI

@main
struct MoneyApp: App {
    #if DEBUG
    // Debug builds show the mockup's demo numbers, in memory only, so they reset
    // on every launch. Add the launch argument -persistDemo (Edit Scheme > Run >
    // Arguments) to start from the same numbers but keep changes between launches.
    // Release uses the real ledger.
    @State private var store = ProcessInfo.processInfo.arguments.contains("-persistDemo")
        ? MoneyStore.persistentDemo() : MoneyStore.designDemo()
    #else
    @State private var store = MoneyStore.shared
    #endif
    /// One for the whole app: it listens to StoreKit for renewals and refunds.
    @State private var purchases = PurchaseManager()

    init() {
        // The watch can wake the app in the background, so the link starts here, not in a view.
        WatchBridge.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
                .environment(purchases)
                .task {
                    WatchBridge.shared.store = store
                    store.drainPendingWatchExpenses()
                    await purchases.refreshEntitlements()
                    purchases.prepareCatalog()
                }
        }
    }
}
