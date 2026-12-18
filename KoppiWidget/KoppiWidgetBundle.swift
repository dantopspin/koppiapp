import SwiftUI
import WidgetKit

@main
struct KoppiWidgetBundle: WidgetBundle {
    var body: some Widget {
        SpendTodayWidget()
        QuickAddWidget()
        KoppiPulseLiveActivity()
    }
}
