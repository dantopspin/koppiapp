import Foundation

/// What the watch face complications show. The watch app writes it, the widget reads it.
/// Already formatted, so the widget needs no money code of its own.
/// KEEP IDENTICAL with the copy in the KoppiWatchWidget target.
nonisolated struct WatchWidgetSnapshot: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case ready, setup, locked }

    var state: State
    var amountText: String
    var unitText: String
    var tomorrowText: String?
    /// Share of today's number still left, 0...1.
    var progress: Double
    var isOver: Bool
    var message: String?

    static let suite = "group.com.dantopspin.moneyapp"
    static let key = "koppi.watch.widget"

    static let sample = WatchWidgetSnapshot(state: .ready, amountText: "$30", unitText: "left",
                                            tomorrowText: "Tomorrow $65", progress: 0.62,
                                            isOver: false, message: nil)

    static func current() -> WatchWidgetSnapshot {
        guard let data = UserDefaults(suiteName: suite)?.data(forKey: key),
              let value = try? JSONDecoder().decode(WatchWidgetSnapshot.self, from: data) else {
            return WatchWidgetSnapshot(state: .setup, amountText: "", unitText: "", tomorrowText: nil,
                                       progress: 0, isOver: false, message: nil)
        }
        return value
    }
}
