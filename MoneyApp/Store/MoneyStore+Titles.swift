import Foundation

extension MoneyStore {
    func displayTitle(for payment: Payment, locale: Locale = AppLanguage.activeEffectiveLocale()) -> String {
        guard payment.note.isEmpty, payment.kind != .move else { return payment.displayTitle }
        return categoryName(payment.category, locale: locale)
    }

    func historyTokenTitle(_ token: HistoryToken, locale: Locale = AppLanguage.activeEffectiveLocale()) -> String {
        if case .category(let category) = token { return categoryName(category, locale: locale) }
        return token.title
    }

    func historyTokenSymbol(_ token: HistoryToken) -> String {
        if case .category(let category) = token { return categorySymbol(category) }
        return token.systemImage
    }
}
