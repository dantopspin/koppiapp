import Foundation

/// Stable category identity. The raw string remains the wire format for both
/// legacy payment records and non-string-keyed category limit dictionaries.
enum SpendCategory: CaseIterable, Codable, Hashable, Identifiable, Sendable, RawRepresentable {
    case groceries, eatingOut, transport, home, bills, fun, health, shopping, income, other, refund, gift
    case custom(UUID)

    static let allCases: [SpendCategory] = [.groceries, .eatingOut, .transport, .home, .bills, .fun, .health, .shopping, .income, .other, .refund, .gift]
    static let incoming: [SpendCategory] = [.income, .refund, .gift, .other]
    static let spending: [SpendCategory] = [.groceries, .eatingOut, .transport, .shopping, .fun, .home, .health, .bills, .other]

    var id: Self { self }

    init?(rawValue: String) {
        if rawValue.hasPrefix("custom:"),
           let id = UUID(uuidString: String(rawValue.dropFirst(7))) {
            self = .custom(id)
        } else if let builtIn = Self.allCases.first(where: { $0.rawValue == rawValue }) {
            self = builtIn
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .groceries: "groceries"
        case .eatingOut: "eatingOut"
        case .transport: "transport"
        case .home: "home"
        case .bills: "bills"
        case .fun: "fun"
        case .health: "health"
        case .shopping: "shopping"
        case .income: "income"
        case .other: "other"
        case .refund: "refund"
        case .gift: "gift"
        case .custom(let id): "custom:" + id.uuidString.lowercased()
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let category = Self(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid category identity")
        }
        self = category
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var title: LocalizedStringResource {
        switch self {
        case .groceries: "Food shop"
        case .eatingOut: "Eating out"
        case .transport: "Getting around"
        case .home: "Home"
        case .bills: "Bills"
        case .fun: "Fun"
        case .health: "Health"
        case .shopping: "Shopping"
        case .income: "Pay"
        case .other: "Other"
        case .refund: "Refund"
        case .gift: "Gift"
        case .custom: "Custom category"
        }
    }

    var systemImage: String {
        switch self {
        case .groceries: "basket"
        case .eatingOut: "fork.knife"
        case .transport: "tram"
        case .home: "house"
        case .bills: "doc.text"
        case .fun: "ticket"
        case .health: "heart"
        case .shopping: "bag"
        case .income: "arrow.down.left"
        case .other: "square.grid.2x2"
        case .refund: "arrow.uturn.backward"
        case .gift: "gift"
        case .custom: "tag"
        }
    }
}

/// Metadata is separate from identity so renames never change a payment's key.
struct CustomCategory: Identifiable, Codable, Hashable, Sendable {
    enum Tint: String, CaseIterable, Codable, Hashable, Sendable {
        // These correspond to existing text tokens, not arbitrary RGB values.
        case violetText, ink, iron, careText
    }

    static let symbols = ["tag", "basket", "fork.knife", "tram", "house", "doc.text", "ticket", "heart", "bag", "gift", "book", "airplane", "pawprint", "briefcase", "graduationcap", "music.note", "sportscourt", "leaf", "cart", "cup.and.saucer"]

    let id: UUID
    let name: String
    let systemImage: String
    let tint: Tint
    let isIncome: Bool

    var category: SpendCategory { .custom(id) }

    init?(id: UUID = UUID(), name: String, systemImage: String, tint: Tint, isIncome: Bool = false) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.symbols.contains(systemImage) else { return nil }
        self.id = id
        self.name = trimmed
        self.systemImage = systemImage
        self.tint = tint
        self.isIncome = isIncome
    }

    private enum CodingKeys: String, CodingKey { case id, name, systemImage, tint, isIncome }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(id: try c.decode(UUID.self, forKey: .id),
                               name: try c.decode(String.self, forKey: .name),
                               systemImage: try c.decode(String.self, forKey: .systemImage),
                               tint: try c.decode(Tint.self, forKey: .tint),
                               isIncome: try c.decode(Bool.self, forKey: .isIncome)) else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: c, debugDescription: "Invalid custom category")
        }
        self = value
    }
}
