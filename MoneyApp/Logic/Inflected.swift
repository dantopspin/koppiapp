import Foundation

/// A localized string with automatic grammar agreement applied
/// ("1 card" / "2 cards"). `String(localized:)` alone leaves the ^[…] markup in.
/// Resolves against the active in-app language by default so immediate EN/RU/KK
/// switching updates pluralized copy without requiring a restart.
func inflected(_ resource: LocalizedStringResource, locale: Locale = AppLanguage.activeEffectiveLocale()) -> String {
    var resource = resource
    resource.locale = locale
    return String(AttributedString(localized: resource).characters)
}
