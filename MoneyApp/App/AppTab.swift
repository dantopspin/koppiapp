/// The three navigation destinations. Actions are not tabs.
enum AppTab: CaseIterable, Hashable {
    case today, plan, history

    var icon: String {
        switch self {
        case .today: "house.fill"
        case .plan: "calendar"
        case .history: "clock.arrow.circlepath"
        }
    }
}
