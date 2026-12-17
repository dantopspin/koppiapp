import SwiftUI

@main
struct MoneyApp: App {
    #if DEBUG
    // Debug builds show the mockup's demo numbers. Release uses the real ledger.
    @State private var store = MoneyStore.designDemo()
    #else
    @State private var store = MoneyStore.shared
    #endif

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
        }
    }
}
