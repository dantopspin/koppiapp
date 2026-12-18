import Foundation
import OSLog

/// Daily rates, cached on disk. Never replaces a good cache with invalid provider data.
enum ExchangeRateService {
    static let attributionURL = URL(string: "https://www.exchangerate-api.com")
    private static let endpoint = URL(string: "https://open.er-api.com/v6/latest/USD")
    private static let logger = Logger(subsystem: "com.koppiapp.koppi", category: "ExchangeRates")

    private struct Response: Decodable {
        let result: String
        let baseCode: String
        let timeLastUpdateUnix: TimeInterval
        let rates: [String: Decimal]

        enum CodingKeys: String, CodingKey {
            case result
            case baseCode = "base_code"
            case timeLastUpdateUnix = "time_last_update_unix"
            case rates
        }
    }

    private static var cacheURL: URL {
        SharedContainer.url.appending(path: "rates.json")
    }

    private static var historicalCacheURL: URL {
        // The original cache stamped historical responses with the requested
        // date, not the publication date. Do not trust those legacy keys.
        SharedContainer.url.appending(path: "historical-rates-v2.json")
    }

    /// Serializes all reads and writes to the historical rate cache and avoids
    /// re-reading/decoding the full 365-day JSON file on every payment in a loop.
    private final class HistoricalCacheStorage: @unchecked Sendable {
        private struct FileStamp: Equatable {
            let modifiedAt: Date?
            let size: Int?
        }

        private struct Entry {
            let stamp: FileStamp
            let tables: [String: RateTable]
        }

        private let lock = NSLock()
        private var entries: [URL: Entry] = [:]

        // Production uses one file; temporary/test namespaces must not
        // accumulate indefinitely. Disk remains authoritative on cache misses.
        private func remember(_ entry: Entry, for key: URL) {
            if entries[key] == nil, entries.count >= 4 { entries.removeAll() }
            entries[key] = entry
        }

        func evictMemory() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
        }

        func load(from url: URL) -> [String: RateTable] {
            lock.lock()
            defer { lock.unlock() }
            let key = url.standardizedFileURL
            guard let stamp = fileStamp(for: key) else {
                entries.removeValue(forKey: key)
                return [:]
            }
            if let cached = entries[key], cached.stamp == stamp {
                return cached.tables
            }
            let decoded = readFromDisk(key)
            remember(Entry(stamp: stamp, tables: decoded), for: key)
            return decoded
        }

        func update(url: URL, transform: (inout [String: RateTable]) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            let key = url.standardizedFileURL
            var cache: [String: RateTable]
            if let stamp = fileStamp(for: key), let cached = entries[key], cached.stamp == stamp {
                cache = cached.tables
            } else {
                cache = readFromDisk(key)
            }
            transform(&cache)
            if let encoded = try? JSONEncoder().encode(cache),
               (try? encoded.write(to: key, options: .atomic)) != nil,
               let newStamp = fileStamp(for: key) {
                remember(Entry(stamp: newStamp, tables: cache), for: key)
            } else {
                entries.removeValue(forKey: key)
            }
        }

        private func fileStamp(for url: URL) -> FileStamp? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)) else {
                return nil
            }
            return FileStamp(
                modifiedAt: attrs[.modificationDate] as? Date,
                size: (attrs[.size] as? NSNumber)?.intValue
            )
        }

        private func readFromDisk(_ url: URL) -> [String: RateTable] {
            guard let data = try? Data(contentsOf: url),
                  let cache = try? JSONDecoder().decode([String: RateTable].self, from: data) else { return [:] }
            return cache
        }
    }

    private static let historicalStorage = HistoricalCacheStorage()
    private static let historicalFlights = HistoricalFlights()

    static func evictHistoricalMemoryCache() {
        historicalStorage.evictMemory()
    }

    /// Each waiter has its own cancellation boundary. Only the last
    /// cancellation cancels the shared worker.
    actor HistoricalFlights {
        private struct Flight {
            let id: UUID
            let task: Task<Void, Never>
            var waiters: [UUID: CheckedContinuation<RateTable?, Never>]
        }
        private var flights: [String: Flight] = [:]

        func run(key: String, operation: @escaping @Sendable () async -> RateTable?) async -> RateTable? {
            let waiter = UUID()
            let result: RateTable? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if var flight = flights[key] {
                        flight.waiters[waiter] = continuation
                        flights[key] = flight
                    } else {
                        let id = UUID()
                        let task = Task {
                            let value = await operation()
                            finish(key: key, id: id, value: value)
                        }
                        flights[key] = Flight(id: id, task: task, waiters: [waiter: continuation])
                    }
                }
            } onCancel: {
                Task { await self.cancel(key: key, waiter: waiter) }
            }
            return Task.isCancelled ? nil : result
        }

        private func cancel(key: String, waiter: UUID) {
            guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
            if flight.waiters.isEmpty {
                flights.removeValue(forKey: key)
                flight.task.cancel()
            } else {
                flights[key] = flight
            }
            continuation.resume(returning: nil)
        }

        private func finish(key: String, id: UUID, value: RateTable?) {
            guard let flight = flights[key], flight.id == id else { return }
            flights.removeValue(forKey: key)
            for continuation in flight.waiters.values { continuation.resume(returning: value) }
        }

        func waiterCount(for key: String) -> Int { flights[key]?.waiters.count ?? 0 }
    }

    private static var publicationCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        // Bank statement days and provider publication dates are ISO Gregorian,
        // regardless of the user's preferred display calendar.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let comps = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    private static func publicationDate(_ day: String) -> Date? {
        let bytes = Array(day.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return nil }
        func digit(_ b: UInt8) -> Int? { b >= 48 && b <= 57 ? Int(b - 48) : nil }
        guard let y0 = digit(bytes[0]), let y1 = digit(bytes[1]), let y2 = digit(bytes[2]), let y3 = digit(bytes[3]),
              let m0 = digit(bytes[5]), let m1 = digit(bytes[6]),
              let d0 = digit(bytes[8]), let d1 = digit(bytes[9]) else { return nil }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let dayOfMonth = d0 * 10 + d1
        guard (1...12).contains(month), (1...31).contains(dayOfMonth) else { return nil }
        let cal = publicationCalendar
        var components = DateComponents()
        components.calendar = cal
        components.timeZone = .gmt
        components.year = year
        components.month = month
        components.day = dayOfMonth
        guard let date = cal.date(from: components),
              dayKey(for: date, calendar: cal) == day else { return nil }
        return date
    }

    struct HistoricalQuote: Equatable, Sendable {
        let rate: Decimal
        let requestedDay: String
        let publicationDay: String
        var isExactDay: Bool { requestedDay == publicationDay }

        func evidence(from: String, to: String, providerConfirmed: Bool = false) -> HistoricalFXEvidence {
            // A sparse local cache cannot prove that its nearest preceding
            // publication is the last available observation for the date.
            HistoricalFXEvidence(sourceCurrency: from, targetCurrency: to, rate: rate,
                                 requestedDay: requestedDay, effectiveDay: publicationDay,
                                 matchKind: isExactDay ? .exact : (providerConfirmed ? .priorPublication : .staleEstimate))
        }
    }

    static func loadHistoricalCache(from url: URL = historicalCacheURL) -> [String: RateTable] {
        historicalStorage.load(from: url)
    }

    static func saveHistoricalTable(_ table: RateTable, for date: Date, calendar: Calendar = .current, to url: URL = historicalCacheURL) {
        guard table.isValid(at: .now) else { return }
        let key = dayKey(for: table.updatedAt, calendar: publicationCalendar)
        guard key <= dayKey(for: date, calendar: calendar) else { return }
        historicalStorage.update(url: url) { cache in
            // Never replace a later intraday publication with an earlier one.
            if let existing = cache[key], existing.isValid(at: .now),
               existing.updatedAt > table.updatedAt { return }
            cache[key] = table
            // Keep up to 365 days of historical rate tables cached locally.
            if cache.count > 365 {
                let sortedKeys = cache.keys.sorted()
                for oldKey in sortedKeys.prefix(cache.count - 365) {
                    cache.removeValue(forKey: oldKey)
                }
            }
        }
    }

    /// A single-card statement needs at most one lookup per local day.
    struct StatementRates: Sendable {
        let source: String
        let target: String
        let calendar: Calendar
        private let values: [Date: HistoricalQuote]

        init(rows: [ImportedRow], source: String, target: String, calendar: Calendar) {
            self.source = source
            self.target = target
            self.calendar = calendar
            let tables = ExchangeRateService.loadHistoricalCache()
            let days = Set(rows.map { calendar.startOfDay(for: $0.date) })
            var rates: [Date: HistoricalQuote] = [:]
            for day in days {
                rates[day] = ExchangeRateService.historicalQuote(
                    for: day, from: source, to: target, calendar: calendar, cache: tables
                )
            }
            values = rates
        }

        func rate(on date: Date) -> Decimal? {
            source == target ? 1 : quote(on: date)?.rate
        }

        func quote(on date: Date) -> HistoricalQuote? {
            values[calendar.startOfDay(for: date)]
        }
    }

    /// Exact publication day, or a preceding publication within three days.
    /// Never use a later publication or today's unrelated spot rate.
    static func cachedHistoricalRate(
        for date: Date,
        from: String,
        to: String,
        calendar: Calendar = .current,
        cacheURL: URL = historicalCacheURL
    ) -> Decimal? {
        if from == to { return 1 }
        return historicalRate(for: date, from: from, to: to, calendar: calendar,
                              cache: loadHistoricalCache(from: cacheURL))
    }

    static func historicalRate(for date: Date, from: String, to: String, calendar: Calendar,
                               cache: [String: RateTable]) -> Decimal? {
        if from == to { return 1 }
        return historicalQuote(for: date, from: from, to: to, calendar: calendar, cache: cache)?.rate
    }

    static func historicalQuote(for date: Date, from: String, to: String, calendar: Calendar,
                                cache: [String: RateTable]) -> HistoricalQuote? {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let requested = dayKey(for: date, calendar: calendar)
        guard let requestedDate = publicationDate(requested), !cache.isEmpty else { return nil }
        for offset in [0, -1, -2, -3] {
            guard let candidate = publicationCalendar.date(byAdding: .day, value: offset, to: requestedDate) else { continue }
            let key = dayKey(for: candidate, calendar: publicationCalendar)
            guard let table = cache[key], table.isValid(at: .now),
                  dayKey(for: table.updatedAt, calendar: publicationCalendar) == key,
                  let rate = table.rate(from: from, to: to) else { continue }
            return HistoricalQuote(rate: rate, requestedDay: requested, publicationDay: key)
        }
        return nil
    }

    /// Decode Frankfurter's actual publication date, including weekend responses.
    /// Reject malformed, future and out-of-window dates instead of stamping the
    /// requested day onto rates that may have been published at another time.
    static func decodeHistorical(_ data: Data, requestedDay: String, now: Date) throws -> RateTable {
        struct FrankfurterResponse: Decodable {
            let base: String
            let date: String
            let rates: [String: Decimal]
        }
        let decoded = try JSONDecoder().decode(FrankfurterResponse.self, from: data)
        guard let requested = publicationDate(requestedDay),
              let published = publicationDate(decoded.date),
              let earliest = publicationCalendar.date(byAdding: .day, value: -3, to: requested),
              published >= earliest, published <= requested, published <= now,
              decoded.base == "USD", decoded.rates["USD"].map({ $0 == 1 }) ?? true else {
            throw URLError(.cannotParseResponse)
        }
        var rates = decoded.rates
        rates[decoded.base] = 1
        let table = RateTable(base: decoded.base, rates: rates, updatedAt: published)
        guard table.isValid(at: now), !decoded.rates.isEmpty else { throw URLError(.cannotParseResponse) }
        return table
    }

    /// Decode the fawazahmed0 daily file: `{"date": "YYYY-MM-DD", "usd": {"kzt": 461.7, ...}}`.
    /// Same date window and sanity checks as Frankfurter. Codes are upper-cased.
    static func decodeDailyFile(_ data: Data, requestedDay: String, now: Date) throws -> RateTable {
        struct DailyFile: Decodable {
            let date: String
            let usd: [String: Decimal]
        }
        let decoded = try JSONDecoder().decode(DailyFile.self, from: data)
        var rates: [String: Decimal] = [:]
        for (code, rate) in decoded.usd where code.count == 3 && rate > 0 {
            rates[code.uppercased()] = rate
        }
        rates["USD"] = 1
        guard let requested = publicationDate(requestedDay),
              let published = publicationDate(decoded.date),
              let earliest = publicationCalendar.date(byAdding: .day, value: -3, to: requested),
              published >= earliest, published <= requested, published <= now else {
            throw URLError(.cannotParseResponse)
        }
        let table = RateTable(base: "USD", rates: rates, updatedAt: published)
        guard table.isValid(at: now), rates.count > 1 else { throw URLError(.cannotParseResponse) }
        return table
    }

    /// Daily file from the free fawazahmed0 currency API (CC0). Tries jsDelivr, then Cloudflare Pages.
    private static func requestDailyFile(key: String) async -> RateTable? {
        let urls = [
            "https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@\(key)/v1/currencies/usd.json",
            "https://\(key).currency-api.pages.dev/v1/currencies/usd.json",
        ].compactMap(URL.init(string:))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        for url in urls {
            guard !Task.isCancelled else { return nil }
            do {
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled else { continue }
                return try decodeDailyFile(data, requestedDay: key, now: .now)
            } catch {
                continue
            }
        }
        return nil
    }

    /// Fetches a historical daily rate table from the free ECB Frankfurter API (no backend, no key)
    /// and caches it locally. Returns nil if offline or unsupported currency without fabricating a rate.
    static func fetchHistorical(for date: Date, calendar: Calendar = .current, cacheURL: URL = historicalCacheURL) async -> RateTable? {
        let key = dayKey(for: date, calendar: calendar)
        guard date.timeIntervalSinceReferenceDate.isFinite,
              key <= dayKey(for: .now, calendar: calendar) else { return nil }
        if let existing = loadHistoricalCache(from: cacheURL)[key],
           existing.isValid(at: .now),
           dayKey(for: existing.updatedAt, calendar: publicationCalendar) == key { return existing }
        let namespace = cacheURL.standardizedFileURL.absoluteString + "|" + key
        return await historicalFlights.run(key: namespace) {
            // Recheck exact cache evidence after joining the registry.
            if let existing = loadHistoricalCache(from: cacheURL)[key],
               existing.isValid(at: .now),
               dayKey(for: existing.updatedAt, calendar: publicationCalendar) == key { return existing }
            return await requestHistorical(for: date, calendar: calendar, key: key, cacheURL: cacheURL)
        }
    }

    private static func requestHistorical(for date: Date, calendar: Calendar, key: String, cacheURL: URL) async -> RateTable? {
        guard !Task.isCancelled else { return nil }
        let primary = await requestFrankfurter(key: key)
        // Frankfurter follows central-bank references and lacks some currencies (KZT, RUB).
        // Fill only what it is missing from the daily file, for the same day. Never overwrite.
        let backup = await requestDailyFile(key: key)
        var table = primary ?? backup
        if let primary, let backup, primary.updatedAt == backup.updatedAt {
            var merged = primary.rates
            for (code, rate) in backup.rates where merged[code] == nil { merged[code] = rate }
            table = RateTable(base: primary.base, rates: merged, updatedAt: primary.updatedAt)
        }
        guard let table, !Task.isCancelled else { return nil }
        saveHistoricalTable(table, for: date, calendar: calendar, to: cacheURL)
        return table
    }

    private static func requestFrankfurter(key: String) async -> RateTable? {
        guard let url = URL(string: "https://api.frankfurter.app/\(key)?from=USD") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled else { return nil }
            return try decodeHistorical(data, requestedDay: key, now: .now)
        } catch {
            return nil
        }
    }

    static func cached() -> RateTable? {
        guard let data = try? Data(contentsOf: cacheURL),
              let table = try? JSONDecoder().decode(RateTable.self, from: data),
              table.isValid(at: .now) else { return nil }
        return table
    }

    static func decode(_ data: Data, now: Date) throws -> RateTable {
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let table = RateTable(base: decoded.baseCode, rates: decoded.rates, updatedAt: Date(timeIntervalSince1970: decoded.timeLastUpdateUnix))
        guard decoded.result == "success", table.base == "USD", table.isValid(at: now),
              table.rates["USD"] == 1 else { throw URLError(.cannotParseResponse) }
        return table
    }

    /// Bounded transport retries only. Never retry an invalid payload or client error.
    static func fetch() async throws -> RateTable {
        guard let endpoint else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        for attempt in 0..<2 {
            do {
                try Task.checkCancellation()
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if attempt == 0, (500...599).contains(http.statusCode) {
                    try await Task.sleep(for: .milliseconds(350))
                    continue
                }
                guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
                let table = try decode(data, now: .now)
                try Task.checkCancellation()
                if let old = cached(), old.updatedAt > table.updatedAt { throw URLError(.cannotParseResponse) }
                do {
                    try JSONEncoder().encode(table).write(to: cacheURL, options: .atomic)
                    saveHistoricalTable(table, for: table.updatedAt, calendar: publicationCalendar)
                } catch {
                    logger.error("Exchange-rate cache write failed; using in-memory rates")
                }
                return table
            } catch let error as URLError {
                guard attempt == 0, !Task.isCancelled,
                      [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) else { throw error }
                try await Task.sleep(for: .milliseconds(350))
            }
        }
        throw URLError(.badServerResponse)
    }
}
