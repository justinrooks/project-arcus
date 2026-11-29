//
//  HTTPDataDownloader.swift
//  SkyAware
//
//  Created by Justin Rooks on 7/3/25.
//

import Foundation
import OSLog
import Synchronization

public enum HTTPExecutionMode: Sendable, Equatable {
    case foreground
    case background

    @TaskLocal public static var current: HTTPExecutionMode = .background
}

/// Determines whether a GET may use the HTTP cache.
public enum HTTPFallbackPolicy: Sendable, Equatable {
    /// Maintains legacy behavior for callers that do not make a feed-specific decision.
    case unrestricted
    /// Rejects transport fallback and lets the caller retain its application cache.
    case disallowed
    /// Accepts fallback only when the origin response has a trustworthy, bounded age.
    case maximumAge(TimeInterval)
    /// Send the caller's conditional request as-is, preserve bodyless 304s, and recover only
    /// a matching cached representation after a 304. Require the exact URL and a live response.
    case explicitRevalidation
}

extension HTTPExecutionMode {
    var logName: String {
        switch self {
        case .foreground:
            return "foreground"
        case .background:
            return "background"
        }
    }
}

public struct HTTPRequestPolicy: Sendable {
    public let requestTimeout: TimeInterval
    public let resourceTimeout: TimeInterval
    public let retryDelays: [TimeInterval]
    public let retryableStatusCodes: Set<Int>
    public let allowCacheFallback: Bool
    public let maxRetryAfterSeconds: Int
    public let jitterMultiplierRange: ClosedRange<Double>

    public init(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        retryDelays: [TimeInterval],
        retryableStatusCodes: Set<Int> = [429, 503],
        allowCacheFallback: Bool = true,
        maxRetryAfterSeconds: Int = 120,
        jitterMultiplierRange: ClosedRange<Double> = 0.90...1.10
    ) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.retryDelays = retryDelays
        self.retryableStatusCodes = retryableStatusCodes
        self.allowCacheFallback = allowCacheFallback
        self.maxRetryAfterSeconds = maxRetryAfterSeconds
        self.jitterMultiplierRange = jitterMultiplierRange
    }

    public static let foreground = HTTPRequestPolicy(
        requestTimeout: 10,
        resourceTimeout: 15,
        retryDelays: [0.75, 1.5],
        retryableStatusCodes: [429, 503],
        allowCacheFallback: true,
        maxRetryAfterSeconds: 45,
        jitterMultiplierRange: 0.85...1.05
    )

    public static let background = HTTPRequestPolicy(
        requestTimeout: 15,
        resourceTimeout: 25,
        retryDelays: [5, 10, 15],
        retryableStatusCodes: [429, 503],
        allowCacheFallback: true,
        maxRetryAfterSeconds: 180,
        jitterMultiplierRange: 0.90...1.10
    )
}

public enum HTTPStatusClassification: Sendable, Equatable {
    case success
    case notModified
    case rateLimited(retryAfterSeconds: Int?)
    case serviceUnavailable(retryAfterSeconds: Int?)
    case failure(status: Int)
}

public enum HTTPRetryAfterParser {
    public static func seconds(from value: String?, now: Date = .now) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }

        if let seconds = Int(value) {
            return max(0, seconds)
        }

        let retryAt = value.fromRFC1123String() ?? value.fromRFC822()
        guard let retryAt else { return nil }

        return max(0, Int(ceil(retryAt.timeIntervalSince(now))))
    }
}

public enum HTTPRequestHeaders {
    public static func userAgent(bundle: Bundle = .main, fallbackName: String = "SkyAware") -> String {
        let appName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? fallbackName
        let bundleID = bundle.bundleIdentifier ?? "skyaware.app"
        return "\(appName)/\(bundle.appVersion) (\(bundleID); build:\(bundle.buildNumber))"
    }

    public static func arcus(bundle: Bundle = .main) -> [String: String] {
        [
            "User-Agent": userAgent(bundle: bundle),
             "Accept": "application/json"//,
//            "If-None-Match": "*"
        ]
    }
    
    public static func nws(bundle: Bundle = .main) -> [String: String] {
        [
            "User-Agent": userAgent(bundle: bundle),
            "Accept": "application/geo+json"
        ]
    }

    public static func spcRss(bundle: Bundle = .main) -> [String: String] {
        [
            "User-Agent": userAgent(bundle: bundle),
            "Accept": "application/rss+xml, application/xml;q=0.9, */*;q=0.8"
        ]
    }

    public static func spcGeoJSON(bundle: Bundle = .main) -> [String: String] {
        [
            "User-Agent": userAgent(bundle: bundle),
            "Accept": "application/geo+json, application/json;q=0.9, */*;q=0.8"
        ]
    }
}

public struct HTTPResponse: Sendable {
    public enum Source: Sendable, Equatable, CustomStringConvertible {
        case live
        case localCache
        case cacheFallback
        case cacheRevalidated304

        public var description: String {
            switch self {
            case .live:
                "live"
            case .localCache:
                "localCache"
            case .cacheFallback:
                "cacheFallback"
            case .cacheRevalidated304:
                "cacheRevalidated304"
            }
        }

        var isNetworkBacked: Bool {
            switch self {
            case .live, .cacheRevalidated304:
                true
            case .localCache, .cacheFallback:
                false
            }
        }
    }

    public let status: Int
    public let headers: [String: String]
    public let data: Data?
    public let source: Source

    public init(
        status: Int,
        headers: [String: String],
        data: Data?,
        source: Source = .live
    ) {
        self.status = status
        self.headers = headers
        self.data = data
        self.source = source
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public func classifyStatus(now: Date = .now) -> HTTPStatusClassification {
        guard !(200...299).contains(status) else { return .success }
        if status == 304 { return .notModified }

        let retryAfter = HTTPRetryAfterParser.seconds(from: header("Retry-After"), now: now)
        switch status {
        case 429:
            return .rateLimited(retryAfterSeconds: retryAfter)
        case 503:
            return .serviceUnavailable(retryAfterSeconds: retryAfter)
        default:
            return .failure(status: status)
        }
    }
}

public protocol HTTPResponseObserving: Sendable {
    func didReceive(response: HTTPURLResponse, for requestURL: URL) async
}

public struct NoOpHTTPResponseObserver: HTTPResponseObserving {
    public init() {}
    public func didReceive(response: HTTPURLResponse, for requestURL: URL) async {}
}

public actor LastGlobalSuccessHTTPObserver: HTTPResponseObserving {
    private let store: UserDefaults?
    private let key: String

    public init(
        store: UserDefaults? = UserDefaults(suiteName: "com.justinrooks.skyaware"),
        key: String = "lastGlobalSuccessAt"
    ) {
        self.store = store
        self.key = key
    }

    public func didReceive(response: HTTPURLResponse, for requestURL: URL) async {
        guard (200...299).contains(response.statusCode) else { return }
        guard let lastModified = response.value(forHTTPHeaderField: "Last-Modified")?.fromRFC1123String() else { return }
        store?.set(lastModified.timeIntervalSince1970, forKey: key)
    }
}

public protocol HTTPClient: Sendable {
    func get(
        _ url: URL,
        headers: [String: String],
        fallbackPolicy: HTTPFallbackPolicy
    ) async throws -> HTTPResponse
    func post(_ url: URL, headers: [String: String], body: Data?) async throws -> HTTPResponse
    func clearCache()
}

public extension HTTPClient {
    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        try await get(url, headers: headers, fallbackPolicy: .unrestricted)
    }
}

public final class URLSessionHTTPClient: HTTPClient {
    private let logger = Logger.networkDownloader
    private let observer: any HTTPResponseObserving
    private let foregroundPolicy: HTTPRequestPolicy
    private let backgroundPolicy: HTTPRequestPolicy
    private let foregroundSession: URLSession
    private let backgroundSession: URLSession
    private let urlCache: URLCache
    private let sleepFor: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let budgetNow: @Sendable () -> ContinuousClock.Instant
    private let sleepForDeadline: @Sendable (Duration) async throws -> Void

    public init(
        observer: any HTTPResponseObserving = NoOpHTTPResponseObserver(),
        foregroundPolicy: HTTPRequestPolicy = .foreground,
        backgroundPolicy: HTTPRequestPolicy = .background,
        urlCache: URLCache = .shared,
        foregroundSession: URLSession? = nil,
        backgroundSession: URLSession? = nil,
        sleepFor: @escaping @Sendable (TimeInterval) async throws -> Void = URLSessionHTTPClient.defaultSleep,
        now: @escaping @Sendable () -> Date = Date.init,
        budgetNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
        sleepForDeadline: @escaping @Sendable (Duration) async throws -> Void = URLSessionHTTPClient.defaultDeadlineSleep
    ) {
        self.observer = observer
        self.foregroundPolicy = foregroundPolicy
        self.backgroundPolicy = backgroundPolicy
        self.urlCache = urlCache
        self.foregroundSession = foregroundSession ?? Self.makeSession(policy: foregroundPolicy, cache: urlCache)
        self.backgroundSession = backgroundSession ?? Self.makeSession(policy: backgroundPolicy, cache: urlCache)
        self.sleepFor = sleepFor
        self.now = now
        self.budgetNow = budgetNow
        self.sleepForDeadline = sleepForDeadline
    }

    public func get(
        _ url: URL,
        headers: [String: String] = [:],
        fallbackPolicy: HTTPFallbackPolicy = .unrestricted
    ) async throws -> HTTPResponse {
        try await request(url: url, method: "GET", headers: headers, body: nil, fallbackPolicy: fallbackPolicy)
    }

    public func post(_ url: URL, headers: [String : String], body: Data?) async throws -> HTTPResponse {
        try await request(
            url: url,
            method: "POST",
            headers: headers,
            body: body,
            fallbackPolicy: .unrestricted
        )
    }

    public func clearCache() {
        urlCache.removeAllCachedResponses()
    }

    func getCachedResponse(for url: URL, timeout: TimeInterval) -> CachedURLResponse? {
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataDontLoad, timeoutInterval: timeout)
        return urlCache.cachedResponse(for: request)
    }

    private static func makeSession(policy: HTTPRequestPolicy, cache: URLCache) -> URLSession {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .useProtocolCachePolicy
        config.timeoutIntervalForRequest = policy.requestTimeout
        config.timeoutIntervalForResource = policy.resourceTimeout
        config.urlCache = cache
        return URLSession(configuration: config)
    }

    public static func defaultSleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        let nanos = UInt64((seconds * 1_000_000_000).rounded())
        try await Task.sleep(nanoseconds: nanos)
    }

    public static func defaultDeadlineSleep(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    private func request(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        fallbackPolicy: HTTPFallbackPolicy
    ) async throws -> HTTPResponse {
        let mode = HTTPExecutionMode.current
        let policy = policy(for: mode)
        let session = session(for: mode)
        let executionContext = mode == .background ? BackgroundRefreshExecutionContext.current : nil
        let maxAttempts = policy.retryDelays.count + 1
        let explicitRevalidation = fallbackPolicy == .explicitRevalidation

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            guard let requestTimeout = requestTimeout(policy: policy, executionContext: executionContext) else {
                return try await deadlineFallbackOrThrow(
                    method: method,
                    url: url,
                    policy: policy,
                    fallbackPolicy: fallbackPolicy,
                    executionContext: executionContext,
                    reason: "deadline_before_attempt"
                )
            }
            do {
                var req = URLRequest(url: url)
                if explicitRevalidation {
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                }
                req.httpMethod = method
                req.httpBody = body
                req.timeoutInterval = requestTimeout

                headers.forEach { header in
                    req.setValue(
                        header.value,
                        forHTTPHeaderField: header.key
                    )
                }

                let metricsCollector = URLSessionTaskMetricsCollector(allowsRedirects: !explicitRevalidation)
                let (data, response) = try await data(
                    for: req,
                    session: session,
                    metricsCollector: metricsCollector,
                    executionContext: executionContext
                )

                try Task.checkCancellation()
                guard hasRemainingWork(in: executionContext) else {
                    return try await deadlineFallbackOrThrow(
                        method: method,
                        url: url,
                        policy: policy,
                        fallbackPolicy: fallbackPolicy,
                        executionContext: executionContext,
                        reason: "deadline_after_response"
                    )
                }

                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }

                await observer.didReceive(response: http, for: url)

                let responseHeaders = normalizedHeaders(from: http.allHeaderFields)
                let responseSource = source(for: metricsCollector.metrics)
                if explicitRevalidation, http.url != url || responseSource != .live {
                    throw URLError(.badServerResponse)
                }
                let liveResponse = HTTPResponse(status: http.statusCode,
                                                headers: responseHeaders,
                                                data: data.isEmpty ? nil : data,
                                                source: responseSource)
                switch liveResponse.classifyStatus(now: now()) {
                case .success:
                    return liveResponse
                case .notModified:
                    if explicitRevalidation {
                        return explicitlyRevalidated(liveResponse, for: req, timeout: policy.requestTimeout)
                    }
                    if let cached = getCachedResponse(for: url, timeout: policy.requestTimeout) {
                        logger.notice("Using cache revalidation fallback (304) for host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public)")
                        return HTTPResponse(status: liveResponse.status,
                                            headers: responseHeaders,
                                            data: cached.data.isEmpty ? nil : cached.data,
                                            source: .cacheRevalidated304)
                    }

                    logger.error("Received 304 without cached body for host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public)")
                    throw URLError(.badServerResponse)
                case .rateLimited(let retryAfter), .serviceUnavailable(let retryAfter):
                    if policy.retryableStatusCodes.contains(liveResponse.status) {
                        if let wait = retryInterval(
                            attempt: attempt,
                            retryAfterSeconds: retryAfter,
                            policy: policy
                        ) {
                            guard retryIsAdmitted(wait, in: executionContext) else {
                                if explicitRevalidation, hasRemainingWork(in: executionContext) {
                                    try Task.checkCancellation()
                                    return liveResponse
                                }
                                return try await deadlineFallbackOrThrow(
                                    method: method,
                                    url: url,
                                    policy: policy,
                                    fallbackPolicy: fallbackPolicy,
                                    executionContext: executionContext,
                                    reason: "deadline_before_retry"
                                )
                            }
                            logger.debug("Retrying HTTP status \(liveResponse.status, privacy: .public) in \(wait, privacy: .public)s host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public)")
                            try await sleepFor(wait)
                            try Task.checkCancellation()
                            continue
                        }
                    }

                    if let fallback = cacheFallbackResponse(
                        method: method,
                        url: url,
                        policy: policy,
                        fallbackPolicy: fallbackPolicy,
                        reason: "status_\(liveResponse.status)"
                    ) {
                        return fallback
                    }

                    return liveResponse
                case .failure:
                    return liveResponse
                }
            } catch {
                if error is CancellationError || Task.isCancelled
                    || (explicitRevalidation && (error as? URLError)?.code == .cancelled) {
                    logger.debug("Request cancelled for host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public)")
                    throw CancellationError()
                }

                if isTransient(error) {
                    if let wait = retryInterval(attempt: attempt, retryAfterSeconds: nil, policy: policy) {
                        guard retryIsAdmitted(wait, in: executionContext) else {
                            if explicitRevalidation, hasRemainingWork(in: executionContext) {
                                try Task.checkCancellation()
                                throw error
                            }
                            return try await deadlineFallbackOrThrow(
                                method: method,
                                url: url,
                                policy: policy,
                                fallbackPolicy: fallbackPolicy,
                                executionContext: executionContext,
                                reason: "deadline_before_retry"
                            )
                        }
                        logger.debug("Retrying transient transport failure in \(wait, privacy: .public)s host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public)")
                        try await sleepFor(wait)
                        try Task.checkCancellation()
                        continue
                    }

                    if let fallback = cacheFallbackResponse(
                        method: method,
                        url: url,
                        policy: policy,
                        fallbackPolicy: fallbackPolicy,
                        reason: "transport_error"
                    ) {
                        return fallback
                    }

                    logger.error("Transient request error exhausted retries host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public): \(error, privacy: .private)")
                    throw error
                }

                logger.error("Non transient request error. Fatal: \(error, privacy: .public)")
                throw error
            }
        }

        // Defensive fallback; loop should either return or throw earlier.
        throw URLError(.cannotLoadFromNetwork)
    }

    private func session(for mode: HTTPExecutionMode) -> URLSession {
        switch mode {
        case .foreground:
            foregroundSession
        case .background:
            backgroundSession
        }
    }

    private func policy(for mode: HTTPExecutionMode) -> HTTPRequestPolicy {
        switch mode {
        case .foreground:
            foregroundPolicy
        case .background:
            backgroundPolicy
        }
    }

    private func retryInterval(
        attempt: Int,
        retryAfterSeconds: Int?,
        policy: HTTPRequestPolicy
    ) -> TimeInterval? {
        guard attempt < policy.retryDelays.count else { return nil }

        let baseDelay = retryAfterSeconds.map { Double(min($0, policy.maxRetryAfterSeconds)) } ?? policy.retryDelays[attempt]
        let jitter = Double.random(in: policy.jitterMultiplierRange)
        let jittered = max(0, min(baseDelay * jitter, Double(policy.maxRetryAfterSeconds)))
        return jittered
    }

    private func requestTimeout(
        policy: HTTPRequestPolicy,
        executionContext: BackgroundRefreshExecutionContext?
    ) -> TimeInterval? {
        guard let executionContext else { return policy.requestTimeout }
        let budget = executionContext.budget
        let remaining = budget.remainingWork(at: budgetNow())
        guard remaining > .zero else { return nil }
        return min(policy.requestTimeout, timeInterval(for: remaining))
    }

    private func retryIsAdmitted(_ delay: TimeInterval, in executionContext: BackgroundRefreshExecutionContext?) -> Bool {
        guard let executionContext else { return true }
        return delay < timeInterval(for: executionContext.budget.remainingWork(at: budgetNow()))
    }

    private func hasRemainingWork(in executionContext: BackgroundRefreshExecutionContext?) -> Bool {
        guard let executionContext else { return true }
        return executionContext.budget.remainingWork(at: budgetNow()) > .zero
    }

    private func deadlineFallbackOrThrow(
        method: String,
        url: URL,
        policy: HTTPRequestPolicy,
        fallbackPolicy: HTTPFallbackPolicy,
        executionContext: BackgroundRefreshExecutionContext?,
        reason: String
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        if hasRemainingWork(in: executionContext),
           let fallback = cacheFallbackResponse(
                method: method,
                url: url,
                policy: policy,
                fallbackPolicy: fallbackPolicy,
                reason: reason
           ) {
            return fallback
        }
        await executionContext?.deadlineState.markExceeded()
        throw CancellationError()
    }

    private func data(
        for request: URLRequest,
        session: URLSession,
        metricsCollector: URLSessionTaskMetricsCollector,
        executionContext: BackgroundRefreshExecutionContext?
    ) async throws -> (Data, URLResponse) {
        guard let executionContext else {
            return try await session.data(for: request, delegate: metricsCollector)
        }

        let remaining = executionContext.budget.remainingWork(at: budgetNow())
        guard remaining > .zero else {
            await executionContext.deadlineState.markExceeded()
            throw CancellationError()
        }

        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await session.data(for: request, delegate: metricsCollector)
            }
            group.addTask {
                try await self.sleepForDeadline(remaining)
                try Task.checkCancellation()
                await executionContext.deadlineState.markExceeded()
                throw CancellationError()
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    private func timeInterval(for duration: Duration) -> TimeInterval {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }

    private func explicitlyRevalidated(
        _ response: HTTPResponse, for request: URLRequest, timeout: TimeInterval
    ) -> HTTPResponse {
        guard let url = request.url,
              let validator = request.value(forHTTPHeaderField: "If-None-Match"),
              let tag = HTTPETag.opaqueValue(validator),
              response.header("ETag").map({ HTTPETag.opaqueValue($0) == tag }) ?? true,
              let cached = getCachedResponse(for: url, timeout: timeout),
              let cachedHTTP = cached.response as? HTTPURLResponse,
              cachedHTTP.url == url, cachedHTTP.statusCode == 200,
              let cachedValidator = cachedHTTP.value(forHTTPHeaderField: "ETag"),
              HTTPETag.opaqueValue(cachedValidator) == tag, !cached.data.isEmpty else {
            return HTTPResponse(status: 304, headers: response.headers, data: nil)
        }
        return HTTPResponse(status: 304, headers: response.headers, data: cached.data, source: .cacheRevalidated304)
    }

    private func cacheFallbackResponse(
        method: String,
        url: URL,
        policy: HTTPRequestPolicy,
        fallbackPolicy: HTTPFallbackPolicy,
        reason: String
    ) -> HTTPResponse? {
        guard method == "GET", policy.allowCacheFallback, fallbackPolicy != .explicitRevalidation else { return nil }
        guard let cached = getCachedResponse(for: url, timeout: policy.requestTimeout) else { return nil }
        guard allowsFallback(cached, policy: fallbackPolicy) else {
            logger.notice("Rejected cached HTTP fallback host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public) reason=\(reason, privacy: .public)")
            return nil
        }

        let headers: [String: String]
        let status: Int
        if let cachedHttp = cached.response as? HTTPURLResponse {
            headers = normalizedHeaders(from: cachedHttp.allHeaderFields)
            status = cachedHttp.statusCode
        } else {
            headers = [:]
            status = 200
        }

        logger.notice("Serving cached HTTP fallback host=\(url.host ?? "unknown", privacy: .public) path=\(self.diagnosticPath(for: url), privacy: .public) reason=\(reason, privacy: .public)")

        return HTTPResponse(status: status,
                            headers: headers,
                            data: cached.data.isEmpty ? nil : cached.data,
                            source: .cacheFallback)
    }

    private func allowsFallback(_ cached: CachedURLResponse, policy: HTTPFallbackPolicy) -> Bool {
        switch policy {
        case .unrestricted:
            return true
        case .disallowed, .explicitRevalidation:
            return false
        case .maximumAge(let maximumAge):
            guard maximumAge >= 0,
                  let response = cached.response as? HTTPURLResponse,
                  let date = response.value(forHTTPHeaderField: "Date")?.fromRFC1123String()
            else {
                return false
            }

            let age = now().timeIntervalSince(date)
            return age >= 0 && age <= maximumAge
        }
    }

    private func normalizedHeaders(from raw: [AnyHashable: Any]) -> [String: String] {
        var output: [String: String] = [:]
        output.reserveCapacity(raw.count)

        for (key, value) in raw {
            let headerName = String(describing: key)
            let headerValue = String(describing: value)
            output[headerName] = headerValue
        }

        return output
    }

    private func diagnosticPath(for url: URL) -> String {
        // NWS points paths contain precise coordinates; transport retries must not expose them.
        if url.host == "api.weather.gov" {
            if url.path.hasPrefix("/points/") { return "/points/[redacted]" }
            if url.path.hasPrefix("/zones/") { return "/zones/[redacted]" }
        }
        return url.path
    }

    private func source(for metrics: URLSessionTaskMetrics?) -> HTTPResponse.Source {
        guard let fetchType = metrics?.transactionMetrics.last?.resourceFetchType else {
            return .live
        }

        switch fetchType {
        case .localCache:
            return .localCache
        case .networkLoad, .serverPush, .unknown:
            return .live
        @unknown default:
            return .live
        }
    }
    
    private func isTransient(_ error: Error) -> Bool {
        let e = error as? URLError
        switch e?.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost,
             .networkConnectionLost, .dnsLookupFailed, .resourceUnavailable,
             .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed, .requestBodyStreamExhausted:
            return true
        default:
            return false
        }
    }
}

enum InstallationRequestRedirectPolicy {
    static func allowsRedirect(for request: URLRequest) -> Bool {
        guard request.httpMethod == "POST", let path = request.url?.path else { return true }
        return ![
            "/v2/devices/", "/api/v2/devices/",
            "/v3/devices/", "/api/v3/devices/",
            "/v4/devices/", "/api/v4/devices/"
        ].contains { path.hasPrefix($0) }
    }
}

enum HTTPETag {
    static func opaqueValue(_ value: String) -> Data? {
        let tag = value.hasPrefix("W/") ? value.utf8.dropFirst(2) : value.utf8[...]
        let opaque = tag.dropFirst().dropLast()
        guard tag.count >= 2, tag.first == 0x22, tag.last == 0x22,
              opaque.allSatisfy({ $0 == 0x21 || ($0 >= 0x23 && $0 != 0x7F) }) else {
            return nil
        }
        return Data(opaque)
    }
}

final class URLSessionTaskMetricsCollector: NSObject, URLSessionTaskDelegate {
    private let storedMetrics = Mutex<URLSessionTaskMetrics?>(nil)
    private let allowsRedirects: Bool

    init(allowsRedirects: Bool = true) {
        self.allowsRedirects = allowsRedirects
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // Enrollment bodies contain a permanent secret. Never forward installation writes,
        // including same-origin redirects, to another endpoint or protocol.
        guard allowsRedirects, let original = task.originalRequest,
              InstallationRequestRedirectPolicy.allowsRedirect(for: original) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    var metrics: URLSessionTaskMetrics? {
        storedMetrics.withLock { $0 }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        storedMetrics.withLock { $0 = metrics }
    }
}
