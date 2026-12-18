import SwiftUI

@main
struct KoppiWatchApp: App {
    @State private var model = WatchModel.shared

    init() {
        WatchFont.registerIfNeeded()
        WatchModel.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            TodayView()
                .environment(model)
                .tint(WatchTheme.violet)
        }
    }
}
