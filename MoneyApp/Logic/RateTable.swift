import Foundation

/// Exact string-based JSON coding for `Decimal` FX rates so Foundation's
/// `JSONDecoder` never round-trips high-precision quotients through binary `Double`.
/// Retains backward-compatible numeric JSON decoding for previously saved payloads.
enum ExactDecimalCoding {
    private static let posix = Locale(identifier: "en_US_POSIX")

    static func string(from value: Decimal) -> String {
        var copy = value
        return NSDecimalString(&copy, posix)
    }

    static func decode<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> Decimal {
        if let text = try? container.decode(String.self, forKey: key) {
            guard let parsed = Decimal(string: text, locale: posix), !parsed.isNaN else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Invalid decimal string")
            }
            return parsed
        }
        return try container.decode(Decimal.self, forKey: key)
    }

    static func decodeIfPresent<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> Decimal? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) { return nil }
        return try decode(from: container, forKey: key)
    }

    static func encodeIfPresent<K: CodingKey>(_ value: Decimal?, to container: inout KeyedEncodingContainer<K>, forKey key: K) throws {
        if let value {
            try container.encode(string(from: value), forKey: key)
        }
    }

    static func decodeDictionary<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> [String: Decimal] {
        if let strings = try? container.decode([String: String].self, forKey: key) {
            var result: [String: Decimal] = [:]
            result.reserveCapacity(strings.count)
            for (code, text) in strings {
                guard let parsed = Decimal(string: text, locale: posix), !parsed.isNaN else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Invalid decimal string")
                }
                result[code] = parsed
            }
            return result
        }
        return try container.decode([String: Decimal].self, forKey: key)
    }
}

/// Exchange rates against one base currency: 1 `base` = `rates[code]` of `code`.
struct RateTable: Codable, Equatable, Sendable {
    var base: String
    var rates: [String: Decimal]
    /// When the provider last updated these rates.
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case base, rates, updatedAt
    }

    init(base: String, rates: [String: Decimal], updatedAt: Date) {
        self.base = base
        self.rates = rates
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        base = try container.decode(String.self, forKey: .base)
        rates = try ExactDecimalCoding.decodeDictionary(from: container, forKey: .rates)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(base, forKey: .base)
        try container.encode(rates.mapValues(ExactDecimalCoding.string(from:)), forKey: .rates)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    /// Units of `to` per 1 unit of `from`, or `nil` when either is unknown.
    func rate(from: String, to: String) -> Decimal? {
        if from == to { return 1 }
        let fromRate = from == base ? 1 : rates[from]
        let toRate = to == base ? 1 : rates[to]
        // A provider that returns 0 for a currency would otherwise convert every
        // amount to nothing and mark it converted, so the payment would count as
        // zero spending and never show as waiting for rates.
        guard let fromRate, let toRate, fromRate > 0, toRate > 0 else { return nil }
        let result = toRate / fromRate
        return result.isNaN || result <= 0 ? nil : result
    }

    /// Converts and rounds half up to the target currency's own minor units.
    func convert(_ money: Money, to code: String) -> Money? {
        guard let rate = rate(from: money.currencyCode, to: code) else { return nil }
        return Money.checked(major: money.decimalValue * rate, currencyCode: code)
    }

    /// Reject malformed and future-dated tables, but keep old valid rates available offline.
    func isValid(at instant: Date) -> Bool {
        guard base.count == 3, !rates.isEmpty,
              updatedAt.timeIntervalSince1970.isFinite,
              updatedAt.timeIntervalSince1970 > 0,
              updatedAt.timeIntervalSince(instant) <= 300 else { return false }
        return rates.allSatisfy { code, rate in
            code.count == 3 && !rate.isNaN && rate > 0
        } && (rates[base].map { $0 == 1 } ?? true)
    }

    func isStale(at instant: Date) -> Bool {
        instant.timeIntervalSince(updatedAt) >= Self.maxAge
    }

    /// Rates older than this are refreshed when the app opens.
    static let maxAge: TimeInterval = 12 * 60 * 60
}
