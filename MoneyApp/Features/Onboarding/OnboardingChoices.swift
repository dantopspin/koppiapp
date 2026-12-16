import Foundation

enum BillPreset: String, Codable, CaseIterable, Identifiable {
    case rent, phone, internet, utilities, gym, loan, streaming, other

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .rent: "Rent"
        case .phone: "Phone"
        case .internet: "Internet"
        case .utilities: "Utilities"
        case .gym: "Gym"
        case .loan: "Loan"
        case .streaming: "Streaming"
        case .other: "Other"
        }
    }

    var systemImage: String {
        switch self {
        case .rent: "house"
        case .phone: "iphone"
        case .internet: "wifi"
        case .utilities: "bolt"
        case .gym: "figure.run"
        case .loan: "banknote"
        case .streaming: "play.tv"
        case .other: "doc.text"
        }
    }

    /// Where the due date starts before the person changes it.
    var dueOffsetDays: Int {
        switch self {
        case .rent: 1
        case .phone: 7
        case .internet: 11
        case .utilities: 5
        case .gym: 9
        case .loan: 10
        case .streaming: 12
        case .other: 0
        }
    }
}

/// A bill added during onboarding. The amount is typed in: nothing is guessed.
struct BillDraft: Identifiable, Hashable, Codable {
    let id: UUID
    var preset: BillPreset
    var amount: Int
    var dueDate: Date
    // Optional fields preserve decoding of existing setup checkpoints.
    var customName: String? = nil
    var recurrence: Bill.Repeat? = nil

    var resolvedRecurrence: Bill.Repeat { recurrence ?? .monthly }

    func displayName(locale: Locale = AppLanguage.activeEffectiveLocale()) -> String {
        let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? AppLanguage.localized(preset.title, locale: locale) : custom
    }
}

/// Card names offered on the card step, picked by the phone's region.
/// Plain text shortcuts: no logos and no connection to the bank.
struct BankSuggestion: Hashable, Identifiable {
    let name: String
    let tint: Card.Tint

    var id: String { name }

    static func suggestions(for region: Locale.Region?, locale: Locale = AppLanguage.activeEffectiveLocale()) -> [BankSuggestion] {
        // Region supplies optional shortcuts; language only controls their labels.
        // Never infer the person's bank from either preference.
        let russian = locale.language.languageCode?.identifier == "ru"
        let banks: [BankSuggestion] = switch region?.identifier ?? "" {
        case "KZ":
            [.init(name: "Kaspi Gold", tint: .berry), .init(name: "Halyk", tint: .mint), .init(name: "Freedom", tint: .ocean)]
        case "RU":
            [.init(name: russian ? "Сбер" : "Sber", tint: .mint), .init(name: russian ? "Т-Банк" : "T-Bank", tint: .sun), .init(name: russian ? "Альфа-Банк" : "Alfa", tint: .berry)]
        case "GB":
            [.init(name: "Monzo", tint: .berry), .init(name: "Revolut", tint: .ink), .init(name: "Barclays", tint: .ocean)]
        case "US":
            [.init(name: "Chase", tint: .ocean), .init(name: "Bank of America", tint: .berry), .init(name: "Wells Fargo", tint: .sun)]
        default: []
        }
        return banks + [
            .init(name: AppLanguage.localized("Everyday", locale: locale), tint: .violet),
            .init(name: AppLanguage.localized("Cash", locale: locale), tint: .bone)
        ]
    }
}

/// Tap-to-try payments on the first-payment step, sized to the person's own daily number.
struct ExamplePayment: Identifiable, Hashable {
    let id: Int
    let note: String
    let category: SpendCategory
    let amount: Int
}
