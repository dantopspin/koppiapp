import Speech
import SwiftUI

enum VoiceLanguage {
    /// Empty string means "same as the phone".
    static let storageKey = "voiceLanguage"

    /// Device-supported locales, with the app's three principal languages first.
    static func supportedIdentifiers(displayedIn locale: Locale) -> [String] {
        SFSpeechRecognizer.supportedLocales()
            .map(\.identifier)
            .sorted { lhs, rhs in
                let left = priority(lhs), right = priority(rhs)
                if left != right { return left < right }
                let l = name(for: lhs, in: locale), r = name(for: rhs, in: locale)
                if l == r { return lhs < rhs }
                return l.localizedStandardCompare(r) == .orderedAscending
            }
    }

    /// One prominent locale per language. The full device-supported list
    /// remains available, including accents and regional variants.
    static let prominentLanguageCodes = ["en", "ru", "kk", "es", "fr", "de", "pt",
                                         "zh", "ja", "ko", "ar", "tr", "hi", "it", "uk"]

    static func languageCode(_ identifier: String) -> String {
        Locale(identifier: identifier).language.languageCode?.identifier ?? ""
    }

    static func supportsNumberWords(_ identifier: String) -> Bool {
        ["en", "ru", "kk"].contains(languageCode(identifier))
    }

    /// Pure catalog selection, injectable for tests without Speech permissions.
    static func prominentIdentifiers(from supported: [String], selected: String,
                                     systemIdentifier: String) -> [String] {
        let preferred = ["en": "en-US", "ru": "ru-RU", "kk": "kk-KZ", "es": "es-ES",
                         "fr": "fr-FR", "de": "de-DE", "pt": "pt-BR", "zh": "zh-CN",
                         "ja": "ja-JP", "ko": "ko-KR", "ar": "ar-SA", "tr": "tr-TR",
                         "hi": "hi-IN", "it": "it-IT", "uk": "uk-UA"]
        return prominentLanguageCodes.compactMap { code in
            let candidates = supported.filter { languageCode($0) == code }.sorted()
            return candidates.first { equivalent($0, selected) }
                ?? candidates.first { equivalent($0, systemIdentifier) }
                ?? candidates.first { equivalent($0, preferred[code] ?? "") }
                ?? candidates.first
        }
    }

    /// The languages shown in a picker: one per language, with US English always pickable.
    /// A region like en-CN takes English's one slot, so US English is added back when missing.
    static func menuChoices(selected: String) -> [String] {
        let supported = SFSpeechRecognizer.supportedLocales().map(\.identifier)
        var choices = prominentIdentifiers(
            from: supported, selected: selected, systemIdentifier: Locale.current.identifier)
        if let us = supported.first(where: { equivalent($0, "en-US") }),
           !choices.contains(where: { equivalent($0, us) }) {
            choices.insert(us, at: 0)
        }
        return choices
    }

    static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        lhs.replacingOccurrences(of: "_", with: "-").lowercased() ==
            rhs.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    static func matchesSearch(_ identifier: String, query: String, locale: Locale) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let ownLocale = Locale(identifier: identifier)
        return [identifier, name(for: identifier, in: locale), name(for: identifier, in: ownLocale),
                name(for: identifier, in: Locale(identifier: "en"))]
            .contains { $0.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    private static func priority(_ identifier: String) -> Int {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        if let preferred = ["en-us", "ru-ru", "kk-kz"].firstIndex(of: normalized) { return preferred }
        let code = Locale(identifier: identifier).language.languageCode?.identifier
        return (["en", "ru", "kk"].firstIndex { $0 == code } ?? 3) + 3
    }

    /// Language only, without the region ("Russian", not "Russian (Russia)"), so it fits on one line.
    static func shortName(for identifier: String, in locale: Locale) -> String {
        if identifier.replacingOccurrences(of: "_", with: "-").lowercased() == "hi-in-translit" {
            return name(for: identifier, in: locale)
        }
        if let code = Locale(identifier: identifier).language.languageCode?.identifier,
           let name = locale.localizedString(forLanguageCode: code) { return name.capitalized }
        return name(for: identifier, in: locale)
    }

    static func name(for identifier: String, in locale: Locale) -> String {
        if identifier.replacingOccurrences(of: "_", with: "-").lowercased() == "hi-in-translit" {
            return AppLanguage.localized("Hindi (Latin script)", locale: locale)
        }
        if let name = locale.localizedString(forIdentifier: identifier), name != identifier { return name }
        if let code = Locale(identifier: identifier).language.languageCode?.identifier,
           let name = locale.localizedString(forLanguageCode: code) { return name }
        return identifier
    }
}
