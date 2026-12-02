//
//  SpcClient.swift
//  SkyAware
//
//  Created by Justin Rooks on 7/3/25.
//

import Foundation
import OSLog

enum SPCForecastDay: Int, CaseIterable, Equatable, Sendable {
    case current = 0
    case day1 = 1
    case day2 = 2
    case day3 = 3
}

enum SPCForecastProduct: Equatable, Sendable, CustomStringConvertible {
    case categorical
    case tornado
    case hail
    case wind
    case fire
    case meso

    var description: String {
        switch self {
        case .categorical: "categorical"
        case .tornado: "tornado"
        case .hail: "hail"
        case .wind: "wind"
        case .fire: "fire"
        case .meso: "mesoscale"
        }
    }

    var supportedDays: Set<SPCForecastDay> {
        switch self {
        case .categorical: [.day1, .day2, .day3]
        case .tornado, .hail, .wind: [.day1, .day2]
        case .fire, .meso: [.current]
        }
    }

    func supports(_ day: SPCForecastDay) -> Bool {
        supportedDays.contains(day)
    }
}

extension SPCForecastDay: CustomStringConvertible {
    var description: String {
        switch self {
        case .current: "current"
        case .day1: "Day 1"
        case .day2: "Day 2"
        case .day3: "Day 3"
        }
    }
}

/// Mapping enum that associates a product to its gis spc url
enum GeoJSONProduct: String, CustomStringConvertible {
    case categorical = "cat"       // this corresponds to the url builder, see buildUrl func below
    case tornado     = "torn"
    case hail        = "hail"
    case wind        = "wind"
    case fireRH      = "windrh"
    
    var description: String {
        switch self {
        case .categorical: return "categorical"
        case .tornado:     return "tornado"
        case .hail:        return "hail"
        case .wind:        return "wind"
        case .fireRH:      return "fireRH"
        }
    }
}

/// Mapping enum that associates a product to its spc xml url
enum RssProduct: String, CustomStringConvertible {
    case convective  = "spcacrss"  // Convective outlooks only
    case meso        = "spcmdrss"  // Meso discussions only
    case watch       = "spcwwrss"  // Watches and status updates
    case combined    = "spcrss"    // All the watches, warnings, mesos, convective, & fire
    
    var description: String {
        switch self {
        case .convective: return "convective"
        case .meso:       return "meso"
        case .watch:      return "watch"
        case .combined:   return "combined"
        }
    }
}

protocol SpcClient: Sendable {
    func fetchCurrentOutlookResponse(for day: SPCForecastDay) async throws -> HTTPResponse
    /// Fetches  the backing data for rss product
    ///  includes Convective outlook, Meso Discussions, Severe Watches
    func fetchRssData(for product: RssProduct) async throws -> Data
    func fetchRssResponse(for product: RssProduct) async throws -> HTTPResponse
    
    /// Fetches the backing data for geojson
    /// includes Categorical, Hail, Wind, Tornado geojson polygons
    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data
    func fetchGeoJsonData(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> Data
    func fetchGeoJsonResponse(for product: GeoJSONProduct) async throws -> HTTPResponse
    func fetchGeoJsonResponse(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> HTTPResponse
    func fetchRevalidatedFireResponse() async throws -> HTTPResponse
}

extension SpcClient {
    func fetchRevalidatedFireResponse() async throws -> HTTPResponse {
        try await fetchGeoJsonResponse(for: .fireRH)
    }

    func fetchCurrentOutlookResponse(for day: SPCForecastDay) async throws -> HTTPResponse {
        throw SpcError.missingData
    }

    func fetchGeoJsonData(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> Data {
        guard product.forecastProduct.supports(day) else {
            throw SpcError.unsupportedForecastRequest(day: day, product: product.forecastProduct)
        }
        guard product.supportsLegacyRequest(on: day) else {
            throw SpcError.dayAwareFetchRequired(day: day, product: product.forecastProduct)
        }
        return try await fetchGeoJsonData(for: product)
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> HTTPResponse {
        guard product.forecastProduct.supports(day) else {
            throw SpcError.unsupportedForecastRequest(day: day, product: product.forecastProduct)
        }
        guard product.supportsLegacyRequest(on: day) else {
            throw SpcError.dayAwareFetchRequired(day: day, product: product.forecastProduct)
        }
        return try await fetchGeoJsonResponse(for: product)
    }

    func fetchRssResponse(for product: RssProduct) async throws -> HTTPResponse {
        .init(status: 200, headers: [:], data: try await fetchRssData(for: product))
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct) async throws -> HTTPResponse {
        .init(status: 200, headers: [:], data: try await fetchGeoJsonData(for: product))
    }
}

private extension GeoJSONProduct {
    func supportsLegacyRequest(on day: SPCForecastDay) -> Bool {
        switch self {
        case .fireRH: day == .current
        case .categorical, .tornado, .hail, .wind: day == .day1
        }
    }

    var forecastProduct: SPCForecastProduct {
        switch self {
        case .categorical: .categorical
        case .tornado: .tornado
        case .hail: .hail
        case .wind: .wind
        case .fireRH: .fire
        }
    }
}

struct SpcHttpClient: SpcClient {
    private let http: HTTPClient
    private let logger = Logger.providersSpcClient
    private static let baseURL = URL(string: "https://www.spc.noaa.gov")!
    private let fallbackPolicy: HTTPFallbackPolicy = .maximumAge(10 * 60)
    
    init(http: HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }
    
    /// The official current-product pages include the full discussion and source issuance/validity headers.
    func fetchCurrentOutlookResponse(for day: SPCForecastDay) async throws -> HTTPResponse {
        guard [.day1, .day2, .day3].contains(day) else { throw SpcError.invalidUrl }
        let url = try makeSPCURL(path: "/products/outlook/day\(day.rawValue)otlk.html")
        return try await fetchSpcResponse(for: url, headers: ["Accept": "text/html"])
    }

    /// Tries to get GeoJSON data for the provided product
    /// - Parameter product: the product to query (cat, torn, hail, wind)
    /// - Returns: the Data
    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        let day: SPCForecastDay = product == .fireRH ? .current : .day1
        return try await fetchGeoJsonData(for: product, day: day)
    }

    func fetchGeoJsonData(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> Data {
        let response = try await fetchGeoJsonResponse(for: product, day: day)
        guard let data = response.data else { throw SpcError.missingData }
        return data
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct) async throws -> HTTPResponse {
        let day: SPCForecastDay = product == .fireRH ? .current : .day1
        return try await fetchGeoJsonResponse(for: product, day: day)
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> HTTPResponse {
        guard product.forecastProduct.supports(day) else {
            throw SpcError.unsupportedForecastRequest(day: day, product: product.forecastProduct)
        }

        let url = try getGeoJSONUrl(for: product, day: day)
        logger.info(
            "SPC request started kind=geojson product=\(product.description, privacy: .public) mode=\(HTTPExecutionMode.current.logName, privacy: .public) endpoint=\(url.path, privacy: .public)"
        )
        return try await fetchSpcResponse(for: url, headers: HTTPRequestHeaders.spcGeoJSON())
    }

    func fetchRevalidatedFireResponse() async throws -> HTTPResponse {
        let url = try getGeoJSONUrl(for: .fireRH, day: .current)
        var headers = HTTPRequestHeaders.spcGeoJSON()
        headers["Cache-Control"] = "no-cache"
        return try await fetchSpcResponse(for: url, headers: headers, fallbackOverride: .explicitRevalidation)
    }
    
    /// Wrapper func that pulls the rss data from spc
    /// - Parameter product: product to obtain data for
    /// - Returns: the Data
    func fetchRssData(for product: RssProduct) async throws -> Data {
        let response = try await fetchRssResponse(for: product)
        guard let data = response.data else { throw SpcError.missingData }
        return data
    }

    func fetchRssResponse(for product: RssProduct) async throws -> HTTPResponse {
        let url = try getRssUrl(for: product)
        logger.info(
            "SPC request started kind=rss product=\(product.description, privacy: .public) mode=\(HTTPExecutionMode.current.logName, privacy: .public) endpoint=\(url.path, privacy: .public)"
        )
        return try await fetchSpcResponse(for: url, headers: HTTPRequestHeaders.spcRss())
    }
    
    private func fetchSpcResponse(
        for url: URL,
        headers: [String: String],
        fallbackOverride: HTTPFallbackPolicy? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()

        let resp = try await http.get(url, headers: headers, fallbackPolicy: fallbackOverride ?? fallbackPolicy)
        try Task.checkCancellation()

        if resp.source != .live {
            logger.notice("SPC response served from \(resp.source.description, privacy: .public) endpoint=\(url.path, privacy: .public)")
        }

        switch resp.classifyStatus() {
        case .success:
            break
        case .notModified:
            // Downloader already rehydrates cached body for 304 when available.
            break
        case .rateLimited(let retryAfter):
            logger.warning("SPC rate limited endpoint=\(url.path, privacy: .public) status=\(resp.status, privacy: .public) retryAfterSeconds=\(retryAfter ?? -1, privacy: .public)")
            throw SpcError.rateLimited(retryAfterSeconds: retryAfter)
        case .serviceUnavailable(let retryAfter):
            logger.warning("SPC service unavailable endpoint=\(url.path, privacy: .public) status=\(resp.status, privacy: .public) retryAfterSeconds=\(retryAfter ?? -1, privacy: .public)")
            throw SpcError.serviceUnavailable(retryAfterSeconds: retryAfter)
        case .failure(let status):
            logger.error("SPC request failed endpoint=\(url.path, privacy: .public) status=\(status, privacy: .public)")
            throw SpcError.networkError(status: status)
        }

        guard let data = resp.data else {
            logger.error("SPC response missing body endpoint=\(url.path, privacy: .public) status=\(resp.status, privacy: .public)")
            throw SpcError.missingData
        }

        logger.info(
            "SPC request completed endpoint=\(url.path, privacy: .public) status=\(resp.status, privacy: .public) source=\(resp.source.description, privacy: .public) bytes=\(data.count, privacy: .public)"
        )
        return resp
    }

    // MARK: Private URL Building Helpers
    
    /// Builds out the URL required to get geojson data from the SPC
    /// the url is mostly consistent between each product, so this
    /// standardizes that creation process
    /// - Parameter product: the product to fetch
    /// - Returns: a url to use to fetch geojson data for the provided product
    private func getGeoJSONUrl(for product: GeoJSONProduct, day: SPCForecastDay) throws -> URL {
        switch product {
        case .fireRH:
            return try makeSPCURL(path: "/products/fire_wx/day1fw_\(product.rawValue).lyr.geojson")
        case .categorical, .tornado, .hail, .wind:
            let prefix = "day\(day.rawValue)otlk"
            return try makeSPCURL(path: "/products/outlook/\(prefix)_\(product.rawValue).lyr.geojson")
        }
    }
    
    /// Build an absolute URL for a SPC RSS products
    /// - Parameter product: the product to fetch
    /// - Returns: a url to use to fetch rss data for the provided product
    private func getRssUrl(for product: RssProduct) throws -> URL {
        try makeSPCURL(path: "/products/\(product.rawValue).xml")
    }
    
    /// Build an absolute SPC URL from a relative path, or throw on failure.
    private func makeSPCURL(path: String) throws -> URL {
        guard var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false) else {
            throw SpcError.invalidUrl
        }
        components.path = path
        guard let url = components.url else { throw SpcError.invalidUrl }
        return url
    }
}
