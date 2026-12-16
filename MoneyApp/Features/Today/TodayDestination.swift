/// What Today pushes onto its stack: Charts, or Settings as a full page (not a sheet).
/// One optional value on `AppRouter`, so a notification or a quick action can open
/// Settings from anywhere, and the tab bar can hide while it's up.
enum TodayDestination: Hashable {
    case charts
    case settings
}
