import Foundation

@MainActor
final class TransformCurrencyRateProvider {
    private struct Rate: Decodable {
        let base: String
        let quote: String
        let rate: Double
    }

    private struct Cache: Codable {
        let fetchedAt: Date
        let rates: [String: Double]
    }

    private enum RateError: LocalizedError {
        case invalidResponse
        case noRates

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "The exchange-rate service returned an invalid response."
            case .noRates: return "No exchange rates are available."
            }
        }
    }

    private static let cacheKey = "super.transform-menu.gbp-rates"
    private static let cacheLifetime: TimeInterval = 24 * 60 * 60
    private static let maximumStaleCacheAge: TimeInterval = 7 * 24 * 60 * 60
    private static let endpoint = URL(string: "https://api.frankfurter.dev/v2/rates?base=GBP")!

    private let defaults: UserDefaults
    private let session: URLSession
    private var inMemoryCache: Cache?

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
    }

    func gbpRates() async throws -> [String: Double] {
        let cached = inMemoryCache ?? persistedCache()
        if let cached, Date().timeIntervalSince(cached.fetchedAt) < Self.cacheLifetime {
            inMemoryCache = cached
            return cached.rates
        }

        do {
            let (data, response) = try await session.data(from: Self.endpoint)
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                throw RateError.invalidResponse
            }
            let values = try JSONDecoder().decode([Rate].self, from: data)
            var rates: [String: Double] = ["GBP": 1]
            for value in values where value.base.uppercased() == "GBP"
                && value.rate.isFinite && value.rate > 0 {
                let quote = value.quote.uppercased()
                guard quote.utf8.count == 3,
                      quote.utf8.allSatisfy({ (65...90).contains($0) }) else { continue }
                rates[quote] = value.rate
            }
            guard rates.count > 1 else { throw RateError.noRates }
            let cache = Cache(fetchedAt: Date(), rates: rates)
            inMemoryCache = cache
            if let encoded = try? JSONEncoder().encode(cache) {
                defaults.set(encoded, forKey: Self.cacheKey)
            }
            return rates
        } catch {
            if let cached,
               Date().timeIntervalSince(cached.fetchedAt) < Self.maximumStaleCacheAge {
                inMemoryCache = cached
                return cached.rates
            }
            throw error
        }
    }

    private func persistedCache() -> Cache? {
        guard let data = defaults.data(forKey: Self.cacheKey),
              let cache = try? JSONDecoder().decode(Cache.self, from: data),
              cache.rates["GBP"] == 1 else { return nil }
        return cache
    }
}
