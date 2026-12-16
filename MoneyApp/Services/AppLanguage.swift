import Foundation

/// In-app language override independent of currency and regional number formatting.
enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case english = "en"
    case russian = "ru"
    case kazakh = "kk"

    static let storageKey = "appLanguage"

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .system: "Follow System"
        case .english: "English"
        case .russian: "Русский"
        case .kazakh: "Қазақша"
        }
    }

    var languageCode: String? {
        switch self {
        case .system: nil
        case .english: "en"
        case .russian: "ru"
        case .kazakh: "kk"
        }
    }

    /// Returns a `Locale` that switches UI strings to the selected language while preserving
    /// the user's regional formatting (region, currency, numbering system, calendar).
    func effectiveLocale(systemLocale: Locale = .autoupdatingCurrent) -> Locale {
        guard let code = languageCode else { return systemLocale }
        var components = Locale.Components(locale: systemLocale)
        components.languageComponents.languageCode = Locale.LanguageCode(code)
        return Locale(components: components)
    }

    /// Resolve eager strings with the same locale as SwiftUI, not the launch language.
    static func localized(_ resource: LocalizedStringResource, locale: Locale = activeEffectiveLocale()) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    /// Mirrors the preference into `AppleLanguages` for system-provided sheets/alerts on next launch.
    func applySystemDefaults(_ defaults: UserDefaults = .standard) {
        if let code = languageCode {
            defaults.set([code], forKey: "AppleLanguages")
        } else {
            defaults.removeObject(forKey: "AppleLanguages")
        }
    }

    /// Resolves the currently active in-app language preference into a `Locale`.
    static func activeEffectiveLocale(
        systemLocale: Locale = .autoupdatingCurrent,
        defaults: UserDefaults = .standard
    ) -> Locale {
        let raw = defaults.string(forKey: storageKey) ?? AppLanguage.system.rawValue
        let language = AppLanguage(rawValue: raw) ?? .system
        return language.effectiveLocale(systemLocale: systemLocale)
    }

    /// Deterministic cache key combining explicit `locale` (when provided) and persisted `AppLanguage`.
    static func activeCacheKey(
        locale: Locale? = nil,
        defaults: UserDefaults = .standard
    ) -> String {
        let raw = defaults.string(forKey: storageKey) ?? AppLanguage.system.rawValue
        let resolved = locale ?? activeEffectiveLocale(defaults: defaults)
        return "\(raw)|\(resolved.identifier)"
    }
}
