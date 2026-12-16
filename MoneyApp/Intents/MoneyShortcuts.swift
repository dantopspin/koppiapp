import AppIntents

/// Ready-made Siri phrases, shown in the Shortcuts app and Spotlight without setup.
struct MoneyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SpendTodayIntent(),
            phrases: [
                "How much can I spend today in \(.applicationName)",
                "What's left today in \(.applicationName)",
            ],
            shortTitle: "Can spend today",
            systemImageName: "circle.dashed"
        )
        AppShortcut(
            intent: LogPaymentIntent(),
            phrases: [
                "Log a payment in \(.applicationName)",
                "Add spending in \(.applicationName)",
            ],
            shortTitle: "Log a payment",
            systemImageName: "plus.circle"
        )
    }
}
