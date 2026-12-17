import SwiftUI

@main
struct MoneyApp: App {
    #if DEBUG
    // Debug builds show the mockup's demo numbers. Release uses the real ledger.
    @State private var store = MoneyStore.designDemo()
    #else
    @State private var store = MoneyStore.shared
    #endif

    init() {
        // The calendar that pops up from a date field doesn't take SwiftUI's
        // tint, so it is set on the UIKit views. Calendars only, nothing else.
        UIDatePicker.appearance().tintColor = UIColor(KoppiColor.violet)
        UICalendarView.appearance().tintColor = UIColor(KoppiColor.violet)
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
        }
    }
}
