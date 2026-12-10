import Foundation
import CoreLocation
import Testing
import Synchronization
import UIKit
import ArcusCore
@testable import SkyAware

private struct OfflineSnapshotUploader: LocationSnapshotUploading {
    func upload(_ payload: LocationSnapshotPushPayload) async throws { throw URLError(.notConnectedToInternet) }
}
private struct OfflinePreferenceUploader: DevicePreferenceSyncUploading {
    func upload(_ payload: DevicePreferenceSyncPayload) async throws { throw URLError(.notConnectedToInternet) }
}

@Suite("LocationProvider")
struct LocationProviderTests {
    private let sampleH3Cell: Int64 = 0x872681364FFFFFF

    private indirect enum GeocoderMode: Sendable {
        case success(String)
        case failure(any Error & Sendable)
        case delay(seconds: Double, then: GeocoderMode)
    }

    private struct MockGeocoder: LocationGeocoding {
        let mode: GeocoderMode

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            switch mode {
            case .success(let value):
                return value
            case .failure(let error):
                throw error
            case .delay(let seconds, let then):
                try await Task.sleep(for: .seconds(seconds))
                return try await MockGeocoder(mode: then).reverseGeocode(coord)
            }
        }
    }

    private actor CountingGeocoder: LocationGeocoding {
        private var reverseGeocodeCallCount = 0

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            reverseGeocodeCallCount += 1
            return "Denver, CO"
        }

        func callCount() -> Int {
            reverseGeocodeCallCount
        }
    }
    
    private struct MockHasher: LocationHashing {
        enum Mode: Sendable {
            case success(Int64)
            case failure(any Error & Sendable)
        }
        
        let mode: Mode
        
        func h3Cell(for coord: CLLocationCoordinate2D) throws -> Int64 {
            switch mode {
            case .success(let value):
                return value
            case .failure(let error):
                throw error
            }
        }
    }
    
    private actor MockSnapshotUploader: LocationSnapshotUploading {
        private var payloads: [LocationSnapshotPushPayload] = []
        
        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            payloads.append(payload)
        }
        
        func uploadedPayloads() -> [LocationSnapshotPushPayload] {
            payloads
        }
    }

    private actor MockPreferenceUploader: DevicePreferenceSyncUploading {
        private var payloads: [DevicePreferenceSyncPayload] = []

        func upload(_ payload: DevicePreferenceSyncPayload) async throws {
            payloads.append(payload)
        }

        func uploadedPayloads() -> [DevicePreferenceSyncPayload] {
            payloads
        }
    }

    private actor FailFirstThenSucceedSnapshotUploader: LocationSnapshotUploading {
        private var payloads: [LocationSnapshotPushPayload] = []
        private var shouldFailNext: Bool

        init(shouldFailFirst: Bool = true) {
            self.shouldFailNext = shouldFailFirst
        }

        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            payloads.append(payload)
            if shouldFailNext {
                shouldFailNext = false
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        func uploadedPayloads() -> [LocationSnapshotPushPayload] {
            payloads
        }
    }

    private actor FailFirstThenSucceedPreferenceUploader: DevicePreferenceSyncUploading {
        private var payloads: [DevicePreferenceSyncPayload] = []
        private var shouldFailNext: Bool

        init(shouldFailFirst: Bool = true) {
            self.shouldFailNext = shouldFailFirst
        }

        func upload(_ payload: DevicePreferenceSyncPayload) async throws {
            payloads.append(payload)
            if shouldFailNext {
                shouldFailNext = false
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        func uploadedPayloads() -> [DevicePreferenceSyncPayload] {
            payloads
        }
    }

    private actor CompatibilitySnapshotUploader: LocationSnapshotUploading {
        private var payloads: [LocationSnapshotPushPayload] = []
        private let failingStatus: Int
        private let fallbackSource: String

        init(failingStatus: Int, fallbackSource: String = "unknown") {
            self.failingStatus = failingStatus
            self.fallbackSource = fallbackSource
        }

        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            payloads.append(payload)
            if payload.source != fallbackSource {
                throw LocationPushError.invalidResponseStatus(failingStatus)
            }
        }

        func uploadedPayloads() -> [LocationSnapshotPushPayload] {
            payloads
        }
    }

    private struct FirstAttemptSignal: Sendable {
        private let event = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

        func record() { event.continuation.yield(()) }
        func finish() { event.continuation.finish() }

        func wait() async -> Bool {
            var iterator = event.stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
    }

    // These assertions exercise quota, cancellation, or recovery, not the passage of time.
    private func quotaBudget(_ quota: Int) -> PendingLocationUploadDrainBudget {
        .init(uploadQuota: quota, deadline: .now + .seconds(3600))
    }

    private actor BackoffCancellingUploader: LocationSnapshotUploading {
        private var payloads: [LocationSnapshotPushPayload] = []
        let firstAttempt = FirstAttemptSignal()

        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            payloads.append(payload)
            if payloads.count == 1 {
                firstAttempt.record()
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        func attemptCount() -> Int {
            payloads.count
        }
    }

    private actor GateableSnapshotUploader: LocationSnapshotUploading {
        private let failFirst: Bool
        init(failFirst: Bool = false) { self.failFirst = failFirst }
        private var payloads: [LocationSnapshotPushPayload] = []
        private var isBlocked = true
        private var firstAttemptContinuation: CheckedContinuation<Void, Never>?
        private var unblockContinuation: CheckedContinuation<Void, Never>?
        private var firstAttemptWaitFinished = false

        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            payloads.append(payload)
            if payloads.count == 1 {
                firstAttemptContinuation?.resume()
                firstAttemptContinuation = nil
            }
            while isBlocked {
                await withCheckedContinuation { continuation in
                    unblockContinuation = continuation
                }
            }
            if failFirst && payloads.count == 1 { throw LocationPushError.invalidResponseStatus(503) }
        }

        func waitForFirstAttempt() async {
            if payloads.isEmpty == false || firstAttemptWaitFinished { return }
            await withCheckedContinuation { continuation in
                firstAttemptContinuation = continuation
            }
        }

        func finishFirstAttemptWait() {
            firstAttemptWaitFinished = true
            firstAttemptContinuation?.resume()
            firstAttemptContinuation = nil
        }

        func unblock() {
            isBlocked = false
            unblockContinuation?.resume()
            unblockContinuation = nil
        }

        func capturedDates() -> [Date] { payloads.map(\.capturedAt) }

        func attemptCount() -> Int {
            payloads.count
        }

        func waitForAttemptCount(atLeast count: Int) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while payloads.count < count, clock.now < deadline {
                do {
                    try await Task.sleep(for: .milliseconds(1))
                } catch {
                    return false
                }
            }
            return payloads.count >= count
        }
    }

    private actor GateablePreferenceUploader: DevicePreferenceSyncUploading {
        private var payloads: [DevicePreferenceSyncPayload] = []
        private var isBlocked = true
        let firstAttempt = FirstAttemptSignal()
        private var unblockContinuation: CheckedContinuation<Void, Never>?

        func upload(_ payload: DevicePreferenceSyncPayload) async throws {
            payloads.append(payload)
            if payloads.count == 1 {
                firstAttempt.record()
            }
            while isBlocked {
                await withCheckedContinuation { continuation in
                    unblockContinuation = continuation
                }
            }
        }

        func unblock() {
            isBlocked = false
            unblockContinuation?.resume()
            unblockContinuation = nil
        }

        func uploadedPayloads() -> [DevicePreferenceSyncPayload] { payloads }

        func attemptCount() -> Int {
            payloads.count
        }
    }

    private actor SteppedPreferenceUploader: DevicePreferenceSyncUploading {
        private var payloads: [DevicePreferenceSyncPayload] = []
        private var releases: [Int: CheckedContinuation<Void, Never>] = [:]

        func upload(_ payload: DevicePreferenceSyncPayload) async throws {
            payloads.append(payload)
            let index = payloads.count
            await withCheckedContinuation { releases[index] = $0 }
        }

        func waitForAttempt(_ count: Int) async -> Bool {
            let deadline = ContinuousClock().now.advanced(by: .seconds(5))
            while payloads.count < count, ContinuousClock().now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
            return payloads.count >= count
        }

        func release(_ index: Int) { releases.removeValue(forKey: index)?.resume() }
        func subscriptions() -> [Bool] { payloads.map(\.isSubscribed) }
        func osVersions() -> [String] { payloads.map(\.osVersion) }
    }

    private actor RevokingSnapshotUploader: LocationSnapshotUploading {
        let sharing: BoolBox
        let status: Int
        private var count = 0

        init(sharing: BoolBox, status: Int) {
            self.sharing = sharing
            self.status = status
        }

        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            count += 1
            sharing.set(false)
            throw LocationPushError.invalidResponseStatus(status)
        }

        func attemptCount() -> Int { count }
    }

    private actor InMemoryUploadQueueStore: LocationUploadQueueStoring {
        private var pending: [PersistedLocationUploadRequest]

        init(seed: [PersistedLocationUploadRequest] = []) {
            self.pending = seed
        }

        func loadPendingRequests() async -> [PersistedLocationUploadRequest] {
            pending
        }

        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async {
            pending = requests
        }

        func current() async -> [PersistedLocationUploadRequest] {
            pending
        }

        func waitForEmpty() async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while pending.isEmpty == false, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
            return pending.isEmpty
        }
    }

    private func persistedUploadRequest(
        requestedAt: Date,
        isSubscribed: Bool = true,
        forceUpload: Bool = false,
        preferenceOnly: Bool = false
    ) -> PersistedLocationUploadRequest {
        PersistedLocationUploadRequest(
            source: .manualRefresh,
            reason: .locationResolved,
            forceUpload: forceUpload,
            installationId: "install-abc-123",
            requestedAt: requestedAt,
            isSubscribed: isSubscribed,
            authorizationState: "always",
            apnsToken: "",
            operation: preferenceOnly ? .preferenceSync : .locationSnapshot(context: PersistedLocationContext(makeContext()))
        )
    }
    
    private final class MockSnapshotCache: @unchecked Sendable, LocationSnapshotCaching {
        private(set) var storedSnapshot: LocationSnapshot?
        private(set) var saveCount = 0
        
        init(storedSnapshot: LocationSnapshot? = nil) {
            self.storedSnapshot = storedSnapshot
        }
        
        func load() -> LocationSnapshot? {
            storedSnapshot
        }
        
        func save(_ snapshot: LocationSnapshot) {
            saveCount += 1
            storedSnapshot = snapshot
        }
    }

    private final class TokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: String

        init(_ token: String) {
            self.token = token
        }

        func value() -> String {
            lock.lock()
            defer { lock.unlock() }
            return token
        }

        func set(_ newValue: String) {
            lock.lock()
            token = newValue
            lock.unlock()
        }
    }

    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) {
            self.current = date
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private final class BoolBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Bool

        init(_ value: Bool) {
            self.current = value
        }

        func value() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func set(_ newValue: Bool) {
            lock.lock()
            current = newValue
            lock.unlock()
        }
    }

    private actor RacingGeocoder: LocationGeocoding {
        private let start = AsyncStream<Void>.makeStream()
        private var callCount = 0
        private var firstContinuation: CheckedContinuation<String, any Error>?

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            callCount += 1
            if callCount == 1 {
                return try await withCheckedThrowingContinuation { continuation in
                    firstContinuation = continuation
                    start.continuation.yield(())
                }
            }
            return "Latest City"
        }

        func hasStarted() -> Bool { callCount > 0 }
        func waitForStart() async {
            for await _ in start.stream { return }
        }

        func resolveFirst(with value: String, fails: Bool = false) {
            if fails { firstContinuation?.resume(throwing: GeocodeError.noResults) }
            else { firstContinuation?.resume(returning: value) }
            firstContinuation = nil
        }
    }

    private actor CoordinateGateGeocoder: LocationGeocoding {
        private var callCount = 0
        private var firstContinuation: CheckedContinuation<String, any Error>?
        private var initialName: String?
        private let laterName: String

        init(initialName: String? = nil, laterName: String = "B City") {
            self.initialName = initialName
            self.laterName = laterName
        }

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            if let initialName {
                self.initialName = nil
                return initialName
            }
            callCount += 1
            firstCallContinuation?.resume()
            firstCallContinuation = nil
            if callCount == 1 {
                return try await withCheckedThrowingContinuation { continuation in
                    firstContinuation = continuation
                }
            }
            return laterName
        }

        func waitForFirstCall() async {
            if callCount > 0 { return }
            await withCheckedContinuation { continuation in
                firstCallContinuation = continuation
            }
        }

        private var firstCallContinuation: CheckedContinuation<Void, Never>?

        func releaseFirst(with name: String? = "B City") {
            if let name { firstContinuation?.resume(returning: name) }
            else { firstContinuation?.resume(throwing: GeocodeError.noResults) }
            firstContinuation = nil
        }

        func callCountValue() -> Int { callCount }
    }

    private func makeUpdate(
        lat: Double,
        lon: Double,
        timestamp: Date,
        accuracy: CLLocationAccuracy,
        forceAcceptance: Bool = false
    ) -> LocationUpdate {
        LocationUpdate(
            coordinates: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            timestamp: timestamp,
            accuracy: accuracy,
            forceAcceptance: forceAcceptance
        )
    }

    private func makeGridSnapshot(
        countyCode: String? = "OKC109",
        forecastZone: String? = "OKZ025",
        fireZone: String? = "OKZ025",
        countyLabel: String? = "Oklahoma County",
        fireZoneLabel: String? = "Central Oklahoma"
    ) -> GridPointSnapshot {
        GridPointSnapshot(
            nwsId: "https://api.weather.gov/points/35.4676,-97.5164",
            latitude: 35.4676,
            longitude: -97.5164,
            gridId: "OUN",
            gridX: 34,
            gridY: 74,
            forecastURL: nil,
            forecastHourlyURL: nil,
            forecastGridDataURL: nil,
            observationStationsURL: nil,
            city: "Oklahoma City",
            state: "OK",
            timeZoneId: "America/Chicago",
            radarStationId: "KTLX",
            forecastZone: forecastZone,
            countyCode: countyCode,
            fireZone: fireZone,
            countyLabel: countyLabel,
            fireZoneLabel: fireZoneLabel
        )
    }

    private func makeContext(
        timestamp: Date = Date(timeIntervalSince1970: 1_234_567),
        placemark: String? = "OKC, OK",
        h3Cell: Int64? = nil,
        grid: GridPointSnapshot? = nil
    ) -> LocationContext {
        let h3Cell = h3Cell ?? sampleH3Cell
        let snapshot = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
            timestamp: timestamp,
            accuracy: 42,
            placemarkSummary: placemark,
            h3Cell: h3Cell
        )
        return LocationContext(
            snapshot: snapshot,
            h3Cell: h3Cell,
            grid: grid ?? makeGridSnapshot()
        )
    }

    @Test("Startup rejection retries durable presence independently", arguments: ["ready", "locked", "expired", "identity", "consent", "revoked"])
    func scheduledPresenceAfterStartupFailure(mode: String) async throws {
        struct EnrollmentUploader: LocationSnapshotUploading {
            let unavailable: Bool
            let recorder: MockSnapshotUploader
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                if unavailable { throw CocoaError(.fileReadNoPermission) }
                try await recorder.upload(payload)
            }
        }
        struct ConsentReader: DevicePreferenceSyncUploading {
            let unavailable: Bool
            func upload(_ payload: DevicePreferenceSyncPayload) async throws {}
            func locationEvidenceCutoff(installationId: String) async throws -> Date? {
                if unavailable { throw CocoaError(.fileReadNoPermission) }
                return nil
            }
        }
        let suite = "scheduled-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        try await store.savePendingRequests([persistedUploadRequest(requestedAt: .now)])
        let reopened = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: EnrollmentUploader(unavailable: mode == "identity", recorder: uploader),
            preferenceUploader: ConsentReader(unavailable: mode == "consent"), apnsTokenProvider: { "token" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true }, locationUploadEnabledProvider: { mode != "revoked" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: reopened)
        let startup = await AppStartup(makeDependencies: { throw CocoaError(.fileReadNoPermission) })
        #expect(await startup.retry() == nil)
        let outcome = await BackgroundRefreshExecution.reject(attemptID: "startup-failure", reason: "weather-store",
            recoverPresence: {
                let drain = await LocationPresenceRuntime.drainScheduledPresence(using: pusher,
                    protectedDataAvailable: { mode != "locked" },
                    budget: .init(uploadQuota: 1, deadline: .now + (mode == "expired" ? .zero : .seconds(5))))
                if ["locked", "expired", "identity", "consent"].contains(mode) { #expect(drain == .remaining) }
                return drain
            }, scheduleFallback: { .submitted })
        #expect(outcome == .blocked(reason: "weather-store", scheduling: .submitted))
        #expect(await uploader.uploadedPayloads().count == (mode == "ready" ? 1 : 0))
        let retained = await UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue").loadPendingRequests()
        #expect(retained.isEmpty == (mode == "ready" || mode == "revoked"))
    }

    @Test("Scheduled presence bounds active transfer and retains durable intent", arguments: [false, true])
    func scheduledPresenceStopsActiveTransfer(cancel: Bool) async throws {
        actor SuspendedUploader: LocationSnapshotUploading {
            let started: AsyncStream<Void>.Continuation
            private(set) var stopped = false
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                started.yield(())
                do { try await Task.sleep(for: .seconds(60)) }
                catch { stopped = true; throw error }
            }
            init(started: AsyncStream<Void>.Continuation) { self.started = started }
        }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (expired, expire) = AsyncStream<Void>.makeStream()
        let uploader = SuspendedUploader(started: signal)
        let suite = "scheduled-expiration-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let pending = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        try await store.savePendingRequests([pending])
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(), installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: store)
        let task = Task {
            let outcome = await LocationPresenceRuntime.drainScheduledPresence(using: pusher, protectedDataAvailable: { true },
                budget: .init(uploadQuota: 1, deadline: .now + .seconds(30)),
                waitForDeadline: { _ in for await _ in expired { break } })
            signal.finish()
            return outcome
        }
        for await _ in started { break }
        if cancel { task.cancel() } else { expire.yield(()) }
        #expect(await task.value == .remaining)
        #expect(await uploader.stopped)
        #expect(await UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue").loadPendingRequests() == [pending])
    }

    @Test("Scheduled retry requires acknowledged enrollment without joining shared claims",
          arguments: ["ready", "missing", "pending", "in-flight", "credential", "origin", "identity", "locked"])
    func scheduledPresenceEnrollmentPrerequisite(mode: String) async throws {
        struct ClaimHTTP: HTTPClient {
            let allowed: Bool
            let started: AsyncStream<Void>.Continuation
            let release: AsyncStream<Void>
            func get(_ url: URL, headers: [String: String], fallbackPolicy: HTTPFallbackPolicy) async throws -> HTTPResponse {
                throw URLError(.unsupportedURL)
            }
            func post(_ url: URL, headers: [String: String], body: Data?) async throws -> HTTPResponse {
                #expect(allowed, "Scheduled retry must never start enrollment HTTP")
                guard allowed else { throw URLError(.unsupportedURL) }
                started.yield(())
                for await _ in release { break }
                return HTTPResponse(status: 200, headers: [:], data: Data("{\"status\":\"accepted\"}".utf8))
            }
            func clearCache() {}
        }
        struct CredentialDrainer: PendingLocationUploadDraining {
            let coordinator: InstallationEnrollmentCoordinator
            let id: String
            let http: ClaimHTTP
            func drainPendingUploads() async {}
            func drainPendingUploads(using budget: PendingLocationUploadDrainBudget) async -> PendingLocationUploadDrainOutcome {
                do {
                    _ = try await coordinator.credential(for: id, baseURL: URL(string: "https://arcus.example.com")!, http: http)
                    return .drained
                } catch { return .remaining }
            }
        }
        let id = UUID().uuidString
        let record = Mutex<InstallationEnrollmentCoordinator.Record?>(mode == "missing" ? nil : .init(
            installationId: mode == "identity" ? UUID().uuidString : id,
            credential: mode == "credential" ? "invalid" : String(repeating: "A", count: 43),
            enrolledOrigin: ["pending", "in-flight"].contains(mode) ? nil
                : mode == "origin" ? "https://other.example.com:443" : "https://arcus.example.com:443"))
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let coordinator = InstallationEnrollmentCoordinator(installationId: { id }, read: {
            if mode == "locked" { throw CocoaError(.fileReadNoPermission) }
            return record.withLock { $0 }
        }, write: { value in record.withLock { $0 = value } }, enrollmentWaiterDidJoin: {
            Issue.record("Scheduled retry must not join another owner's enrollment")
            release.yield(())
        })
        let http = ClaimHTTP(allowed: mode == "in-flight", started: signal, release: released)
        let independentClaim: Task<String, Error>? = mode == "in-flight" ? Task {
            try await coordinator.credential(for: id, baseURL: URL(string: "https://arcus.example.com")!, http: http)
        } : nil
        if independentClaim != nil { for await _ in started { break } }
        let result = await LocationPresenceRuntime.drainScheduledPresence(
            using: CredentialDrainer(coordinator: coordinator, id: id, http: http), protectedDataAvailable: { true })
        #expect(result == (mode == "ready" ? .drained : .remaining))
        if let independentClaim {
            release.yield(())
            #expect(try await independentClaim.value == String(repeating: "A", count: 43))
        }
        release.finish()
        signal.finish()
    }

    @Test("offline multi-cell presence transport after durable reopen")
    func offlineMultiCellReplay() async throws {
        let suite = "multi-cell-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let clock = ClockBox(Date(timeIntervalSince1970: 20_000))
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let offline = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { clock.now() },
            retryDelaysSeconds: [0], queueStore: store)
        let contexts = (1...100).map { index in
            makeContext(timestamp: Date(timeIntervalSince1970: Double(index * 100)),
                        h3Cell: sampleH3Cell + Int64(index))
        }
        for context in contexts {
            clock.advance(by: 1)
            await offline.enqueue(context, source: .foregroundLocationChange, reason: .locationChanged)
        }
        let reopened = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        #expect(await reopened.loadPendingRequests().count == 1)
        let uploader = MockSnapshotUploader()
        let restored = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: reopened)
        await restored.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().map(\.h3Cell) == [contexts.last?.h3Cell])
        #expect(await reopened.loadPendingRequests().isEmpty)
    }

    @Test("legacy multi-cell backlog compacts by capture time and preserves preference intents", arguments: [false, true])
    func legacyMultiCellCompaction(bounded: Bool) async throws {
        let suite = "legacy-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let contexts = [300.0, 100, 200].enumerated().map { index, time in
            makeContext(timestamp: Date(timeIntervalSince1970: time), h3Cell: sampleH3Cell + Int64(index))
        }
        let locations = contexts.enumerated().map { index, context in
            PersistedLocationUploadRequest(source: .manualRefresh, reason: .locationChanged,
                forceUpload: false, installationId: "install", requestedAt: Date(timeIntervalSince1970: Double(index)),
                isSubscribed: true, authorizationState: "always", apnsToken: "token",
                operation: .locationSnapshot(context: PersistedLocationContext(context)))
        }
        let preference = PersistedLocationUploadRequest(source: .settingsPreference, reason: .preferenceChanged,
            forceUpload: true, installationId: "install", requestedAt: .distantPast,
            isSubscribed: false, authorizationState: "always", apnsToken: "token", operation: .preferenceSync)
        try await store.savePendingRequests(locations + [preference])
        let uploader = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let restored = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: preferences,
            apnsTokenProvider: { "token" }, installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, osVersionProvider: { "test" }, retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue"))
        if bounded {
            #expect(await restored.drainPendingUploads(using: .init(uploadQuota: 1,
                deadline: ContinuousClock().now.advanced(by: .seconds(5)))) == .remaining)
            #expect(await store.loadPendingRequests().count == 1)
        }
        await restored.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().map(\.h3Cell) == [contexts[0].h3Cell])
        #expect(await preferences.uploadedPayloads().count == 1)
        #expect(await store.loadPendingRequests().isEmpty)
    }

    private actor RecoverableAdmissionBoundary: LocationUploadQueueStoring, DevicePreferenceSyncUploading {
        private var requests: [PersistedLocationUploadRequest] = []
        private var failure: String?
        private var pauseNext = false
        private var blocked: CheckedContinuation<Void, Never>?
        private var holdNextSave = false
        private var blockedSave: CheckedContinuation<Void, Never>?
        func pauseNextSave() { holdNextSave = true }
        func releaseSave() {
            holdNextSave = false
            blockedSave?.resume()
            blockedSave = nil
        }
        private var shouldThrowAfterConsentPause = true
        func pauseNextConsent(throwOnRelease: Bool = true) {
            pauseNext = true
            shouldThrowAfterConsentPause = throwOnRelease
        }
        func isSaveBlocked() -> Bool { blockedSave != nil }
        func isBlocked() -> Bool { blocked != nil }
        func releaseFailure() { blocked?.resume(); blocked = nil }
        func setFailure(_ failure: String?) { self.failure = failure }
        func loadPendingRequests() async -> [PersistedLocationUploadRequest] { requests }
        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
            if holdNextSave {
                holdNextSave = false
                await withCheckedContinuation { blockedSave = $0 }
            }
            if failure == "store" { throw URLError(.cannotWriteToFile) }
            self.requests = requests
        }
        func reconcileConsent(installationId: String) async throws {
            if pauseNext {
                pauseNext = false
                let shouldThrow = shouldThrowAfterConsentPause
                await withCheckedContinuation { blocked = $0 }
                if shouldThrow { throw CocoaError(.fileReadNoPermission) }
            }
            if failure == "consent" { throw CocoaError(.fileReadNoPermission) }
        }
        func upload(_ payload: DevicePreferenceSyncPayload) async throws {}
    }

    @Test("late admission failure cannot recreate concurrently acknowledged enrichment", arguments: [false, true], [false, true])
    func lateEnrichmentFailureDoesNotReplay(preacknowledged: Bool, newerCapture: Bool) async throws {
        let boundary = RecoverableAdmissionBoundary()
        let uploader = MockSnapshotUploader()
        let clock = Mutex(Date(timeIntervalSince1970: 300))
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader, preferenceUploader: boundary,
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { clock.withLock { $0 } },
            retryDelaysSeconds: [0], queueStore: boundary
        )
        let acknowledged = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        if preacknowledged {
            await pusher.enqueue(acknowledged, source: .foregroundLocationChange, reason: .locationResolved)
        }
        let context = newerCapture ? makeContext(timestamp: Date(timeIntervalSince1970: 301)) : acknowledged
        clock.withLock { $0 = context.snapshot.timestamp }
        await boundary.pauseNextConsent()
        let failing = Task { await pusher.enqueue(context, source: .foregroundLocationChange, reason: .locationResolved) }
        while await !boundary.isBlocked() { await Task.yield() }
        await pusher.enqueue(context, source: .foregroundLocationChange, reason: .locationResolved)
        await boundary.releaseFailure()
        await failing.value
        clock.withLock { $0 = Date(timeIntervalSince1970: 4500) }
        await pusher.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().count == 1)
    }

    @Test("failed enrichment admission recovers once through bounded drain without replaying old geography",
          arguments: ["consent", "store"], [false, true])
    func enrichmentAdmissionRecovery(failure: String, superseded: Bool) async throws {
        let boundary = RecoverableAdmissionBoundary()
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader, preferenceUploader: boundary,
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: boundary
        )
        let enriched = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        let minimal = LocationContext(snapshot: enriched.snapshot, h3Cell: enriched.h3Cell,
                                     grid: makeGridSnapshot(countyCode: nil, forecastZone: nil, fireZone: nil))
        await pusher.enqueue(minimal, source: .foregroundLocationChange, reason: .locationChanged)
        #expect(await uploader.uploadedPayloads().count == 1)
        await boundary.setFailure(failure)
        await pusher.enqueue(enriched, source: .foregroundLocationChange, reason: .locationResolved)
        #expect(await uploader.uploadedPayloads().count == 1)
        let unavailable = await pusher.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(5)))
        #expect(unavailable == .remaining)
        #expect(await uploader.uploadedPayloads().count == 1)
        await boundary.setFailure(nil)
        if superseded {
            await pusher.enqueue(makeContext(timestamp: Date(timeIntervalSince1970: 400), h3Cell: sampleH3Cell + 1),
                                 source: .foregroundLocationChange, reason: .locationChanged)
        }
        let exhausted = await pusher.drainPendingUploads(using: .init(uploadQuota: 0, deadline: .now + .seconds(5)))
        #expect(exhausted == .remaining)
        #expect(await uploader.uploadedPayloads().count == (superseded ? 2 : 1))
        let result = await pusher.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(5)))
        #expect(result == .drained)
        await pusher.drainPendingUploads()
        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 2)
        #expect(payloads.last?.capturedAt == Date(timeIntervalSince1970: superseded ? 400 : 300))
        #expect(payloads.last?.county == enriched.grid.countyCode)
        #expect(await boundary.loadPendingRequests().isEmpty)
    }

    @Test("loss of a grant after preparation preserves deferred enrichment")
    func cancelledRetryKeepsDeferredEnrichment() async throws {
        let boundary = RecoverableAdmissionBoundary()
        let uploader = MockSnapshotUploader()
        let eligible = Mutex(true)
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader, preferenceUploader: boundary, installationIdProvider: { "install" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: boundary
        )
        let enriched = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        await boundary.setFailure("consent")
        await pusher.enqueue(enriched, source: .foregroundLocationChange, reason: .locationResolved)
        await boundary.setFailure(nil)
        await boundary.pauseNextConsent(throwOnRelease: false)
        let interrupted = Task {
            await LocationSnapshotPusher.$executionIsEligible.withValue({ eligible.withLock { $0 } }) {
                await pusher.drainPendingUploads(using: quotaBudget(1))
            }
        }
        defer { interrupted.cancel(); Task { await boundary.releaseFailure() } }
        let blocked = try await withTimeout(timeout: 3) {
            while await !boundary.isBlocked() { try await Task.sleep(for: .milliseconds(5)) }
            return true
        }
        #expect(blocked)
        eligible.withLock { $0 = false }
        await boundary.releaseFailure()
        #expect(await interrupted.value == .remaining)
        #expect(await uploader.uploadedPayloads().isEmpty)
        let outcome = await pusher.drainPendingUploads(using: quotaBudget(1))
        #expect(outcome == .drained)
        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 1)
        let payload = try #require(payloads.first)
        #expect(payload.county == enriched.grid.countyCode)
    }

    private actor RecoveryIdentityGate {
        private var callsBeforePause: Int?
        private var blocked: CheckedContinuation<Void, Never>?

        func pause(after calls: Int) { callsBeforePause = calls }
        func isBlocked() -> Bool { blocked != nil }
        func release() {
            callsBeforePause = nil
            blocked?.resume()
            blocked = nil
        }

        func installationID() async -> String {
            if let callsBeforePause {
                if callsBeforePause == 0 {
                    self.callsBeforePause = nil
                    await withCheckedContinuation { blocked = $0 }
                } else {
                    self.callsBeforePause = callsBeforePause - 1
                }
            }
            return "install"
        }
    }

    @Test("stale deferred recovery cannot discard or admit over replacement enrichment",
          arguments: ["obsolete", "eligible", "admission"])
    func deferredEnrichmentRecoveryPreservesReplacement(suspension: String) async throws {
        let boundary = RecoverableAdmissionBoundary()
        let identity = RecoveryIdentityGate()
        let uploader = MockSnapshotUploader()
        let aIsCurrent = Mutex(true)
        let pusher = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: boundary,
            installationIdProvider: { await identity.installationID() }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: boundary)

        let a = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        let b = makeContext(timestamp: Date(timeIntervalSince1970: 400), grid: makeGridSnapshot(countyCode: "OKC017"))
        await boundary.setFailure("consent")
        #expect(await !pusher.enqueueEnrichment(a, source: .foregroundLocationChange, reason: .locationResolved,
            waitForDelivery: true, isCurrent: { aIsCurrent.withLock { $0 } }))

        await identity.pause(after: suspension == "admission" ? 1 : 0)
        let recovery = Task { await pusher.drainPendingUploads() }
        guard await waitUntilLocationSnapshot(timeout: .seconds(5), { await identity.isBlocked() }) else {
            await identity.release()
            await recovery.value
            Issue.record("Deferred recovery did not reach the identity gate")
            return
        }

        if suspension == "obsolete" { aIsCurrent.withLock { $0 = false } }
        #expect(await !pusher.enqueueEnrichment(b, source: .foregroundLocationChange, reason: .locationResolved))
        #expect(await boundary.loadPendingRequests().isEmpty)
        await boundary.setFailure(nil)
        await identity.release()
        await recovery.value

        #expect(await boundary.loadPendingRequests().isEmpty)
        #expect(await uploader.uploadedPayloads().isEmpty)
        let result = await pusher.drainPendingUploads(using: quotaBudget(1))
        #expect(result == .drained)
        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.map(\.capturedAt) == [b.snapshot.timestamp])
        #expect(payloads.map(\.county) == [b.grid.countyCode])
        #expect(await boundary.loadPendingRequests().isEmpty)
    }

    @Test("overlapping drains cannot re-defer an enrichment whose save is in progress")
    func deferredEnrichmentRecoveryClaimsOneRetry() async throws {
        let boundary = RecoverableAdmissionBoundary()
        let uploader = MockSnapshotUploader()
        let context = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        let clock = Mutex(context.snapshot.timestamp)
        let pusher = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: boundary,
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { clock.withLock { $0 } },
            retryDelaysSeconds: [0], queueStore: boundary)
        await boundary.setFailure("consent")
        #expect(await !pusher.enqueueEnrichment(context, source: .foregroundLocationChange, reason: .locationResolved))

        await boundary.setFailure(nil)
        await boundary.pauseNextSave()
        let recovery = Task { await pusher.drainPendingUploads() }
        guard await waitUntilLocationSnapshot(timeout: .seconds(5), { await boundary.isSaveBlocked() }) else {
            await boundary.releaseSave()
            await recovery.value
            Issue.record("Deferred recovery did not reach the outbox save gate")
            return
        }

        await boundary.setFailure("consent")
        await pusher.drainPendingUploads()
        await boundary.setFailure(nil)
        await boundary.releaseSave()
        await recovery.value
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [context.snapshot.timestamp])

        // Advance past the exact-capture dedupe window so it cannot mask a redundant deferred retry.
        clock.withLock { $0 += 30 }
        await pusher.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [context.snapshot.timestamp])
        #expect(await boundary.loadPendingRequests().isEmpty)
    }

    @Test("equal-capture current-cell enrichment survives minimal and obsolete replay")
    func currentCellEnrichment() async throws {
        let uploader = GateableSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: MockPreferenceUploader(),
            installationIdProvider: { "install" }, subscriptionStatusProvider: { true }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: store)
        let enriched = makeContext(timestamp: Date(timeIntervalSince1970: 300))
        let minimal = LocationContext(snapshot: enriched.snapshot, h3Cell: enriched.h3Cell,
                                      grid: makeGridSnapshot(countyCode: nil, forecastZone: nil, fireZone: nil))
        let active = Task { await pusher.enqueue(minimal, source: .foregroundLocationChange, reason: .locationChanged) }
        await uploader.waitForFirstAttempt()
        await pusher.enqueue(enriched, source: .foregroundLocationChange, reason: .locationResolved)
        await pusher.enqueue(minimal, source: .foregroundLocationChange, reason: .locationChanged)
        await pusher.enqueue(makeContext(timestamp: Date(timeIntervalSince1970: 200), h3Cell: sampleH3Cell + 1),
                             source: .foregroundLocationChange, reason: .locationChanged)
        #expect(await store.current().map(\.operation) == [.locationSnapshot(context: PersistedLocationContext(enriched))])
        await uploader.unblock()
        await active.value
        #expect(await uploader.attemptCount() == 2)
        #expect(await store.current().isEmpty)
    }

    @Test("newer same-cell pending evidence survives store reopen and older arrivals")
    func newestPendingRestores() async throws {
        let suite = "newest-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let offline = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        let old = makeContext(timestamp: Date(timeIntervalSince1970: 100))
        let newest = makeContext(timestamp: Date(timeIntervalSince1970: 200))
        await offline.enqueue(old, source: .foregroundLocationChange, reason: .locationChanged)
        await offline.enqueue(newest, source: .foregroundLocationChange, reason: .locationChanged)
        await offline.enqueue(old, source: .foregroundLocationChange, reason: .locationChanged)
        let reopened = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "queue")
        let pending = await reopened.loadPendingRequests()
        #expect(pending.count == 1)
        #expect(pending.first?.operation == .locationSnapshot(context: PersistedLocationContext(newest)))
        let uploader = MockSnapshotUploader()
        let restored = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: reopened)
        #expect(await restored.drainPendingUploads(using: .init(uploadQuota: 1,
            deadline: ContinuousClock().now.advanced(by: .seconds(5)))) == .drained)
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [newest.snapshot.timestamp])
        #expect(await reopened.loadPendingRequests().isEmpty)
    }

    @Test("active old presence retains one newest durable follow-up", arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func activePresenceFollowUp(crossCell: Bool, mode: (Bool, Bool)) async {
        let (failFirst, cancelOld) = mode
        let uploader = GateableSnapshotUploader(failFirst: failFirst)
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        let old = makeContext(timestamp: Date(timeIntervalSince1970: 100))
        let newest = makeContext(timestamp: Date(timeIntervalSince1970: 300),
                                 h3Cell: crossCell ? sampleH3Cell + 2 : sampleH3Cell)
        let active = Task { await pusher.enqueue(old, source: .foregroundLocationChange, reason: .locationChanged) }
        await uploader.waitForFirstAttempt()
        await pusher.enqueue(makeContext(timestamp: Date(timeIntervalSince1970: 200),
            h3Cell: crossCell ? sampleH3Cell + 1 : sampleH3Cell),
            source: .foregroundLocationChange, reason: .locationChanged)
        await pusher.enqueue(newest, source: .foregroundLocationChange, reason: .locationChanged)
        #expect(await store.current().first?.operation == .locationSnapshot(context: PersistedLocationContext(newest)))
        if cancelOld { active.cancel() }
        await uploader.unblock()
        await active.value
        if cancelOld {
            #expect(await store.current().first?.operation == .locationSnapshot(context: PersistedLocationContext(newest)))
            let restoredUploader = MockSnapshotUploader()
            let restored = LocationSnapshotPusher(locationUploader: restoredUploader,
                preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
                installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
                authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
            await restored.drainPendingUploads()
            #expect(await restoredUploader.uploadedPayloads().map(\.capturedAt) == [newest.snapshot.timestamp])
            #expect(await store.current().isEmpty)
            return
        }
        #expect(await uploader.capturedDates() == [old.snapshot.timestamp, newest.snapshot.timestamp])
        #expect(await store.current().isEmpty)
        await pusher.enqueue(old, source: .foregroundLocationChange, reason: .locationChanged)
        #expect(await uploader.capturedDates() == [old.snapshot.timestamp, newest.snapshot.timestamp])
    }

    private actor SuspendedQueueStore: LocationUploadQueueStoring {
        private var pending: [PersistedLocationUploadRequest] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var started = false
        private var saves = 0
        private let pauseAt: Int
        let failFirst: Bool
        init(failFirst: Bool, pauseAt: Int = 1, seed: [PersistedLocationUploadRequest] = []) {
            self.failFirst = failFirst
            self.pauseAt = pauseAt
            self.pending = seed
        }
        func loadPendingRequests() async -> [PersistedLocationUploadRequest] { pending }
        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
            saves += 1
            if saves == pauseAt {
                started = true
                await withCheckedContinuation { gate = $0 }
                if failFirst { throw URLError(.cannotWriteToFile) }
            }
            pending = requests
        }
        func hasStarted() -> Bool { started }
        func release() { gate?.resume(); gate = nil }
    }

    @Test("suspended persistence serializes newer replacement and transient failure", arguments: [false, true])
    func suspendedSavePreservesNewest(failFirst: Bool) async throws {
        let store = SuspendedQueueStore(failFirst: failFirst)
        let admissions = Mutex(0)
        func observation(_ time: TimeInterval) -> LocationSnapshot {
            let coordinates = CLLocationCoordinate2D(latitude: 39 + time / 1000, longitude: -104)
            return LocationSnapshot(coordinates: coordinates, timestamp: Date(timeIntervalSince1970: time),
                accuracy: 25, placemarkSummary: nil, h3Cell: try? SwiftyH3Hasher().h3Cell(for: coordinates))
        }
        let pusher = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: MockPreferenceUploader(), installationIdProvider: { "install" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { admissions.withLock { $0 += 1 }; return Date(timeIntervalSince1970: 1000) },
            retryDelaysSeconds: [0], queueStore: store)
        let first = Task { await pusher.enqueuePresence(observation(100),
            source: .foregroundLocationChange, reason: .locationChanged) }
        while await !store.hasStarted() { await Task.yield() }
        let second = Task { await pusher.enqueuePresence(observation(200),
            source: .foregroundLocationChange, reason: .locationChanged) }
        // Each admission reads the clock for validation and again before updating pending state.
        while admissions.withLock({ $0 }) < 4 { await Task.yield() }
        // Actor barrier: the second admission has reached its suspended save before release.
        #expect(await pusher.drainPendingUploads(using: .init(uploadQuota: 0,
            deadline: ContinuousClock().now.advanced(by: .seconds(5)))) == .remaining)
        await store.release()
        #expect(await first.value == !failFirst)
        #expect(await second.value)
        let pending = await store.loadPendingRequests()
        #expect(pending.count == 1)
        if case .locationSnapshot(let context) = pending.first?.operation {
            #expect(context.capturedAt == Date(timeIntervalSince1970: 200))
        } else { Issue.record("Newest presence missing after overlapping saves") }
    }

    @Test("uncommitted replacement cannot drain and failed save restores committed presence",
          arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func replacementCommitFencesDrain(failSave: Bool, mode: (Bool, Bool)) async throws {
        let (bounded, reopen) = mode
        let coordinates = CLLocationCoordinate2D(latitude: 39, longitude: -104)
        let cell = try SwiftyH3Hasher().h3Cell(for: coordinates)
        let old = LocationSnapshot(coordinates: coordinates, timestamp: Date(timeIntervalSince1970: 100),
            accuracy: 25, placemarkSummary: nil, h3Cell: cell)
        let newest = LocationSnapshot(coordinates: coordinates, timestamp: Date(timeIntervalSince1970: 200),
            accuracy: 25, placemarkSummary: nil, h3Cell: cell)
        let request = PersistedLocationUploadRequest(source: .foregroundLocationChange, reason: .locationChanged,
            forceUpload: false, installationId: "install", requestedAt: Date(timeIntervalSince1970: 100),
            isSubscribed: true, authorizationState: "always", apnsToken: "token",
            operation: .locationSnapshot(context: try #require(PersistedLocationContext(observation: old, now: .now))),
            mesoNotificationsEnabled: true)
        let store = SuspendedQueueStore(failFirst: failSave, seed: [request])
        let uploader = MockSnapshotUploader()
        func makePusher() -> LocationSnapshotPusher {
            LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: MockPreferenceUploader(),
                installationIdProvider: { "install" }, subscriptionStatusProvider: { true },
                mesoNotificationEnabledProvider: { true }, locationUploadEnabledProvider: { true },
                authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        }
        let pusher = makePusher()
        let admission = Task { await pusher.enqueuePresence(newest,
            source: .foregroundLocationChange, reason: .locationChanged) }
        while await !store.hasStarted() { await Task.yield() }
        if bounded {
            #expect(await pusher.drainPendingUploads(using: .init(uploadQuota: 1,
                deadline: ContinuousClock().now.advanced(by: .seconds(5)))) == .remaining)
        } else { await pusher.drainPendingUploads() }
        #expect(await uploader.uploadedPayloads().isEmpty)
        #expect(await store.loadPendingRequests() == [request])
        await store.release()
        #expect(await admission.value == !failSave)
        if failSave {
            #expect(await store.loadPendingRequests() == [request])
            await (reopen ? makePusher() : pusher).drainPendingUploads()
            #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [old.timestamp])
        } else {
            #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [newest.timestamp])
        }
        #expect(await store.loadPendingRequests().isEmpty)
    }

    @Test("enriched context rejects reduced or inaccurate targeting", arguments: [0.0, 101, Double.infinity, Double.nan, 20])
    func inaccurateEnrichedContextIsRejected(accuracy: Double) async {
        let suite = "inaccurate-context-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { accuracy == 20 ? .reducedAccuracy : .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending"))
        let original = makeContext()
        let snapshot = LocationSnapshot(coordinates: original.snapshot.coordinates,
            timestamp: original.snapshot.timestamp, accuracy: accuracy, h3Cell: original.h3Cell)
        await pusher.enqueue(LocationContext(snapshot: snapshot, h3Cell: original.h3Cell, grid: original.grid),
            source: .manualRefresh, reason: .locationChanged)
        #expect(await uploader.uploadedPayloads().isEmpty)
        #expect(await UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending").loadPendingRequests().isEmpty)
    }

    @Test("reopened precise pending work is suppressed under reduced accuracy")
    func reducedAccuracySuppressesReopenedQueue() async {
        let suite = "accuracy-reopen-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let offline = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: MockPreferenceUploader(), installationIdProvider: { "install" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        await offline.enqueue(makeContext(), source: .manualRefresh, reason: .locationChanged)
        #expect(await store.loadPendingRequests().count == 1)
        let uploader = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let reopened = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: preferences,
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .reducedAccuracy }, retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending"))
        await reopened.drainPendingUploads()
        await reopened.enqueuePreferenceSync(source: .manualRefresh, requestReason: .locationChanged,
            forceUpload: true, detail: "accuracy")
        #expect(await uploader.uploadedPayloads().isEmpty)
        #expect(await preferences.uploadedPayloads().count == 1)
        #expect(await store.loadPendingRequests().isEmpty)
    }

    @Test("sharing reversal suppresses prepared and reopened evidence while preferences remain deliverable", arguments: [false, true])
    func sharingReversalDoesNotReviveEvidence(relaunch: Bool) async throws {
        let suite = "sharing-reversal-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let sharing = Mutex(true)
        let time = Mutex(Date(timeIntervalSince1970: 100))
        func consentStore() -> InstallationConsentStore {
            InstallationConsentStore(suiteName: suite, settings: {
                .init(isSubscribed: true, mesoNotificationsEnabled: true,
                    locationSharingEnabled: sharing.withLock { $0 }, locationAuthorization: .always)
            }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy }, now: { time.withLock { $0 } })
        }
        let store = consentStore()
        let http = ConsentHTTP()
        let uploader = MockSnapshotUploader()
        let gate = PreparationGate()
        func pusher(_ consent: InstallationConsentStore, block: Bool) -> LocationSnapshotPusher {
            LocationSnapshotPusher(locationUploader: uploader,
                preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                    http: http, enrollment: enrolledTestCoordinator(), consent: consent),
                apnsTokenProvider: { "token" }, installationIdProvider: { id },
                subscriptionStatusProvider: { true }, mesoNotificationEnabledProvider: { true },
                locationUploadEnabledProvider: { sharing.withLock { $0 } }, authorizationStatusProvider: { .authorizedAlways },
                accuracyAuthorizationProvider: { .fullAccuracy },
                osVersionProvider: { block ? await gate.version() : "test" },
                nowProvider: { time.withLock { $0 } }, retryDelaysSeconds: [0],
                queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending"))
        }
        let first = pusher(store, block: true)
        time.withLock { $0 = Date(timeIntervalSince1970: 150) }
        let old = makeContext(timestamp: Date(timeIntervalSince1970: 110))
        let active = Task { await first.enqueue(old, source: .manualRefresh, reason: .locationChanged) }
        while await !gate.hasStarted() { await Task.yield() }
        time.withLock { $0 = Date(timeIntervalSince1970: 200) }
        sharing.withLock { $0 = false }
        first.invalidateLocationEvidence(at: time.withLock { $0 })
        time.withLock { $0 = Date(timeIntervalSince1970: 201) }
        sharing.withLock { $0 = true }
        first.invalidateLocationEvidence(at: time.withLock { $0 })
        await gate.release()
        await active.value
        #expect(await uploader.uploadedPayloads().isEmpty)
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        #expect(await queue.loadPendingRequests().count == 1)
        time.withLock { $0 = Date(timeIntervalSince1970: 300) }
        let resumed = relaunch ? pusher(consentStore(), block: false) : first
        await resumed.drainPendingUploads()
        await resumed.enqueue(old, source: .manualRefresh, reason: .locationChanged)
        #expect(await uploader.uploadedPayloads().isEmpty)
        #expect(await queue.loadPendingRequests().isEmpty)
        await resumed.enqueuePreferenceSync(source: .manualRefresh, requestReason: .preferenceChanged,
            forceUpload: true, detail: "sharing")
        #expect(await http.recorded().contains { $0.path == "/v3/devices/preferences" })
        let fresh = makeContext(timestamp: Date(timeIntervalSince1970: 301))
        time.withLock { $0 = Date(timeIntervalSince1970: 302) }
        await resumed.enqueue(fresh, source: .manualRefresh, reason: .locationChanged)
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [fresh.snapshot.timestamp])
    }

    @Test("unchanged consent preserves eligible pre-startup and durable offline presence", arguments: ["first-launch", "relaunch", "offline"])
    func unchangedConsentPreservesPresence(scenario: String) async throws {
        let suite = "unchanged-consent-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let time = Mutex(Date(timeIntervalSince1970: 100))
        func consentStore() -> InstallationConsentStore {
            InstallationConsentStore(suiteName: suite, settings: {
                .init(isSubscribed: true, mesoNotificationsEnabled: true,
                    locationSharingEnabled: true, locationAuthorization: .always)
            }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy }, now: { time.withLock { $0 } })
        }
        let http = ConsentHTTP()
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        func pusher(_ consent: InstallationConsentStore, uploader: any LocationSnapshotUploading) -> LocationSnapshotPusher {
            LocationSnapshotPusher(locationUploader: uploader,
                preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                    http: http, enrollment: enrolledTestCoordinator(), consent: consent),
                apnsTokenProvider: { "" }, installationIdProvider: { id },
                subscriptionStatusProvider: { true }, mesoNotificationEnabledProvider: { true },
                locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
                accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { time.withLock { $0 } },
                retryDelaysSeconds: [0], queueStore: queue)
        }
        if scenario != "first-launch" {
            let original = consentStore()
            if scenario == "offline" {
                time.withLock { $0 = Date(timeIntervalSince1970: 150) }
                await pusher(original, uploader: OfflineSnapshotUploader()).enqueue(
                    makeContext(timestamp: Date(timeIntervalSince1970: 110)),
                    source: .backgroundLocationChange, reason: .locationChanged)
                #expect(await queue.loadPendingRequests().count == 1)
            }
        }
        time.withLock { $0 = Date(timeIntervalSince1970: 200) }
        let restored = consentStore()
        let uploader = MockSnapshotUploader()
        let delivery = pusher(restored, uploader: uploader)
        let capturedAt = Date(timeIntervalSince1970: scenario == "offline" ? 110 : 199)
        if scenario != "offline" {
            let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Test location")),
                nowProvider: { time.withLock { $0 } })
            let accepted = await LocationPresenceRuntime.acceptBackgroundUpdate(
                .init(coordinates: .init(latitude: 39, longitude: -104), timestamp: capturedAt, accuracy: 20),
                provider: provider, enqueuer: BackgroundPresenceEnqueuer(pusher: delivery), now: time.withLock { $0 })
            #expect(accepted == .accepted)
            #expect(await queue.loadPendingRequests().count == 1)
        }
        await delivery.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [capturedAt])
        #expect(await queue.loadPendingRequests().isEmpty)
    }

    @Test("background drain restores preference intent captured before termination", arguments: [false, true])
    func synchronousPreferenceIntentSurvivesRelaunch(staleLocation: Bool) async throws {
        let suite = "terminated-preference-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let sharing = Mutex(true)
        let time = Mutex(Date(timeIntervalSince1970: 10))
        func consentStore() -> InstallationConsentStore {
            InstallationConsentStore(suiteName: suite, settings: {
                .init(isSubscribed: true, mesoNotificationsEnabled: true,
                    locationSharingEnabled: sharing.withLock { $0 }, locationAuthorization: .always)
            }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy }, now: { time.withLock { $0 } })
        }
        let beforeTermination = consentStore()
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        if staleLocation {
            let offline = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
                preferenceUploader: MockPreferenceUploader(), installationIdProvider: { id },
                locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
                accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: queue)
            await offline.enqueue(makeContext(timestamp: Date(timeIntervalSince1970: 11)),
                source: .manualRefresh, reason: .locationChanged)
        }
        sharing.withLock { $0 = false }
        time.withLock { $0 = Date(timeIntervalSince1970: 20) }
        // Terminate here: no asynchronous preference request has been queued.
        try beforeTermination.invalidateLocationEvidence(at: time.withLock { $0 })
        time.withLock { $0 = Date(timeIntervalSince1970: 30) }
        let restored = consentStore()
        let http = ConsentHTTP()
        let locations = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: locations,
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                http: http, enrollment: enrolledTestCoordinator(), consent: restored),
            apnsTokenProvider: { "" }, installationIdProvider: { id },
            locationUploadEnabledProvider: { false }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: queue)
        await http.failOnce()
        let budget = quotaBudget(4)
        #expect(await pusher.drainPendingUploads(using: budget) == .remaining)
        #expect(restored.hasPendingPreferenceIntent)
        #expect(await queue.loadPendingRequests().count == 1)
        await pusher.drainPendingUploads()
        #expect(restored.hasPendingPreferenceIntent == false)
        #expect(await queue.loadPendingRequests().isEmpty)
        #expect(await locations.uploadedPayloads().isEmpty)
        let requests = await http.recorded()
        #expect(requests.count == 2 && requests.allSatisfy { $0.path == "/v3/devices/preferences" })
        let payload = try JSONDecoder().decode(DevicePreferencesV3Payload.self, from: #require(requests.last?.body))
        #expect(payload.consent.locationSharingEnabled == false && payload.apnsDeviceToken == nil)
    }

    @Test("durable revocation can send with an unreadable outbox, without sending or replacing location intent")
    func preferenceRecoveryWhileOutboxUnreadable() async throws {
        let suite = "unreadable-outbox-consent-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "pending.json")
        let queue = FileLocationUploadQueueStore(fileURL: file, legacySuite: suite, legacyKey: "pending")
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let location = makeContext(timestamp: Date(timeIntervalSince1970: 11))
        try await queue.savePendingRequests([.init(source: .manualRefresh, reason: .locationResolved,
            forceUpload: false, installationId: id, requestedAt: location.snapshot.timestamp, isSubscribed: true,
            authorizationState: "always", apnsToken: "previous-token",
            operation: .locationSnapshot(context: PersistedLocationContext(location)))])
        let before = try Data(contentsOf: file)
        let unreadable = Data("{".utf8)
        try unreadable.write(to: file, options: .atomic)

        let consent = InstallationConsentStore(suiteName: suite, settings: {
            .init(isSubscribed: true, mesoNotificationsEnabled: true,
                  locationSharingEnabled: false, locationAuthorization: .always)
        }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy })
        try consent.invalidateLocationEvidence(at: Date(timeIntervalSince1970: 20))
        let http = ConsentHTTP()
        let locations = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: locations,
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                http: http, enrollment: enrolledTestCoordinator(), consent: consent),
            apnsTokenProvider: { "" }, installationIdProvider: { id },
            // Even a lagging enabled setting may not override the persisted consent cutoff.
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: queue)

        await http.failOnce()
        let budget = quotaBudget(1)
        let grant = BackgroundRefreshExecutionContext(budget: .standard(start: .now))
        await BackgroundRefreshExecutionContext.$current.withValue(grant) {
            #expect(await pusher.drainPendingUploads(using: budget) == .remaining)
            #expect(await pusher.drainPendingUploads(using: budget) == .remaining)
        }
        #expect(await http.recorded().count == 1)
        #expect(consent.hasPendingPreferenceIntent)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "test-revocation")
        #expect(!consent.hasPendingPreferenceIntent)
        #expect(try Data(contentsOf: file) == unreadable)
        #expect(await locations.uploadedPayloads().isEmpty)

        try before.write(to: file, options: .atomic)
        #expect(await pusher.drainPendingUploads(using: budget) == .drained)
        #expect(await locations.uploadedPayloads().isEmpty)
        let requests = await http.recorded()
        #expect(requests.count == 2 && requests.allSatisfy { $0.path == "/v3/devices/preferences" })
        let payload = try JSONDecoder().decode(DevicePreferencesV3Payload.self, from: #require(requests.last?.body))
        #expect(payload.consent.locationSharingEnabled == false && payload.apnsDeviceToken == nil)
    }

    @Test("an explicit notification opt-out retains a new consent intent when the outbox cannot read or write",
          arguments: [false, true])
    func explicitPreferenceChangeRetainsRecoveryIntent(failsOnWrite: Bool) async throws {
        let suite = "outbox-meso-optout-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "pending.json")
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let mesoEnabled = Mutex(true)
        let consent = InstallationConsentStore(suiteName: suite, settings: {
            .init(isSubscribed: true, mesoNotificationsEnabled: mesoEnabled.withLock { $0 },
                  locationSharingEnabled: false, locationAuthorization: .always)
        }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy })
        let http = ConsentHTTP()
        let locations = MockSnapshotUploader()
        func makePusher() -> LocationSnapshotPusher {
            LocationSnapshotPusher(locationUploader: locations,
                preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                    http: http, enrollment: enrolledTestCoordinator(), consent: consent),
                apnsTokenProvider: { "" }, installationIdProvider: { id },
                mesoNotificationEnabledProvider: { mesoEnabled.withLock { $0 } },
                authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
                retryDelaysSeconds: [0], queueStore: FileLocationUploadQueueStore(fileURL: file, legacySuite: suite, legacyKey: "queue"))
        }
        let healthy = makePusher()
        await healthy.drainPendingUploads()
        #expect(!consent.hasPendingPreferenceIntent)
        #expect(await http.recorded().count == 1)

        let unreadable = Data("{".utf8)
        if failsOnWrite {
            // The pusher already opened the queue, but neither this write nor a later retry can commit.
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        } else {
            try unreadable.write(to: file, options: .atomic)
        }
        mesoEnabled.withLock { $0 = false }
        await http.failOnce()
        let pusher = failsOnWrite ? healthy : makePusher()
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "meso-notification")
        #expect(consent.hasPendingPreferenceIntent)
        #expect(await http.recorded().count == 2)
        await pusher.drainPendingUploads()
        #expect(!consent.hasPendingPreferenceIntent)
        if failsOnWrite {
            #expect(try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        } else {
            #expect(try Data(contentsOf: file) == unreadable)
        }
        #expect(await locations.uploadedPayloads().isEmpty)
        let requests = await http.recorded()
        #expect(requests.count == 3 && requests.allSatisfy { $0.path == "/v3/devices/preferences" })
        let first = try JSONDecoder().decode(DevicePreferencesV3Payload.self, from: #require(requests.first?.body))
        let latest = try JSONDecoder().decode(DevicePreferencesV3Payload.self, from: #require(requests.last?.body))
        #expect(first.consent.mesoNotificationsEnabled && !latest.consent.mesoNotificationsEnabled)
        #expect(latest.consentRevision > first.consentRevision)
    }

    @Test("preference recovery retries failed queue persistence without relaunch")
    func preferenceRecoveryRetriesQueuePersistence() async throws {
        let suite = "preference-save-retry-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let consent = InstallationConsentStore(suiteName: suite, settings: {
            .init(isSubscribed: false, mesoNotificationsEnabled: false,
                locationSharingEnabled: false, locationAuthorization: .denied)
        }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy })
        let http = ConsentHTTP()
        let queue = SuspendedQueueStore(failFirst: true)
        let pusher = LocationSnapshotPusher(locationUploader: MockSnapshotUploader(),
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                http: http, enrollment: enrolledTestCoordinator(), consent: consent),
            installationIdProvider: { id }, locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .denied }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: queue)
        await http.failOnce()
        let first = Task { await pusher.drainPendingUploads() }
        while await !queue.hasStarted() { await Task.yield() }
        await queue.release()
        await first.value
        #expect(consent.hasPendingPreferenceIntent)
        #expect(await http.recorded().map(\.path) == ["/v3/devices/preferences"])
        await pusher.drainPendingUploads()
        #expect(consent.hasPendingPreferenceIntent == false)
        #expect(await http.recorded().map(\.path) == Array(repeating: "/v3/devices/preferences", count: 2))
        #expect(await queue.loadPendingRequests().isEmpty)
    }

    private actor PreferenceWriteFailingOutbox: LocationUploadQueueStoring {
        let backing: FileLocationUploadQueueStore
        private(set) var writeAttempts = 0

        init(backing: FileLocationUploadQueueStore) { self.backing = backing }

        func loadPendingRequests() async throws -> [PersistedLocationUploadRequest] {
            try await backing.loadPendingRequests()
        }

        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
            writeAttempts += 1
            if requests.contains(where: { if case .preferenceSync = $0.operation { true } else { false } }) {
                throw URLError(.cannotWriteToFile)
            }
            try await backing.savePendingRequests(requests)
        }
    }

    private final class FallbackExecutionLifetime: Sendable {
        let completion: AsyncStream<Void>.Continuation

        init(_ completion: AsyncStream<Void>.Continuation) { self.completion = completion }
        func isEligible() -> Bool { true }
        deinit { completion.finish() }
    }

    @Test("consent-only recovery leaves a committed and queued location for its normal drain")
    func preferenceFallbackDoesNotStartQueuedLocation() async throws {
        let suite = "consent-only-isolation-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "pending.json")
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let disk = FileLocationUploadQueueStore(fileURL: file, legacySuite: suite, legacyKey: "pending")
        let queue = PreferenceWriteFailingOutbox(backing: disk)
        let consent = InstallationConsentStore(suiteName: suite, settings: {
            .init(isSubscribed: true, mesoNotificationsEnabled: false,
                  locationSharingEnabled: true, locationAuthorization: .always)
        }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy }, now: { .distantPast })
        let http = ConsentHTTP()
        let locations = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: locations,
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                http: http, enrollment: enrolledTestCoordinator(), consent: consent),
            apnsTokenProvider: { "eligible-token" }, installationIdProvider: { id },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: queue)
        let coordinates = CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164)
        let snapshot = LocationSnapshot(coordinates: coordinates, timestamp: .now - 1, accuracy: 20,
                                        h3Cell: try SwiftyH3Hasher().h3Cell(for: coordinates))
        try #require(await pusher.retainPresence(snapshot, source: .foregroundLocationChange))
        let retained = try await disk.loadPendingRequests()
        try #require(retained.count == 1)
        let retainedBytes = try Data(contentsOf: file)
        #expect(await locations.uploadedPayloads().isEmpty)

        let executionFinished = AsyncStream<Void>.makeStream()
        func syncPreference() async {
            let lifetime = FallbackExecutionLifetime(executionFinished.continuation)
            await LocationSnapshotPusher.$executionIsEligible.withValue({ lifetime.isEligible() }) {
                await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                                   forceUpload: true, detail: "consent-only-isolation")
            }
        }
        await syncPreference()
        // An unstructured drain inherits the eligibility closure. Wait until that execution
        // and any inherited work have released it, rather than racing a negative assertion.
        _ = try await withTimeout(timeout: 5) {
            var iterator = executionFinished.stream.makeAsyncIterator()
            return await iterator.next()
        }
        #expect(await http.recorded().map(\.path) == ["/v3/devices/preferences"])
        #expect(!consent.hasPendingPreferenceIntent)
        #expect(await locations.uploadedPayloads().isEmpty)
        #expect(await queue.writeAttempts == 2)
        #expect(try Data(contentsOf: file) == retainedBytes)
        #expect(try await disk.loadPendingRequests() == retained)

        await pusher.drainPendingUploads()
        #expect(await locations.uploadedPayloads().map(\.capturedAt) == [snapshot.timestamp])
        #expect(try await disk.loadPendingRequests().isEmpty)
    }

    private actor CancellableLocationTransport: LocationSnapshotUploading {
        private(set) var started = false
        private(set) var cancelled = false
        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            started = true
            do { try await Task.sleep(for: .seconds(60)) }
            catch { cancelled = Task.isCancelled; throw error }
        }
    }

    @Test("synchronous revocation cancels an active location transport without cancelling preference sync")
    func revocationCancelsActiveTransport() async {
        let suite = "active-revocation-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let uploader = CancellableLocationTransport()
        let preferences = MockPreferenceUploader()
        let sharing = Mutex(true)
        let pusher = LocationSnapshotPusher(locationUploader: uploader, preferenceUploader: preferences,
            apnsTokenProvider: { "token" }, installationIdProvider: { "install" },
            locationUploadEnabledProvider: { sharing.withLock { $0 } }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending"))
        let active = Task { await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationChanged) }
        while await !uploader.started { await Task.yield() }
        sharing.withLock { $0 = false }
        pusher.invalidateLocationEvidence(at: .now)
        await active.value
        #expect(await uploader.cancelled)
        await pusher.enqueuePreferenceSync(source: .manualRefresh, requestReason: .preferenceChanged,
            forceUpload: true, detail: "revocation")
        #expect(await preferences.uploadedPayloads().count == 1)
    }

    @Test("accuracy downgrade suppresses pending transport after preparation suspends")
    func accuracyDowngradeDuringPreparation() async {
        let suite = "accuracy-transition-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let accuracy = Mutex(CLAccuracyAuthorization.fullAccuracy)
        let gate = PreparationGate()
        let uploader = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: preferences, apnsTokenProvider: { "token" },
            installationIdProvider: { "install" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { accuracy.withLock { $0 } },
            osVersionProvider: { await gate.version() }, retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending"))
        let active = Task { await pusher.enqueue(makeContext(timestamp: .now),
            source: .foregroundLocationChange, reason: .locationChanged) }
        while await !gate.hasStarted() { await Task.yield() }
        accuracy.withLock { $0 = .reducedAccuracy }
        await gate.release()
        await active.value
        #expect(await uploader.uploadedPayloads().isEmpty)
        await pusher.enqueuePreferenceSync(source: .foregroundLocationChange,
            requestReason: .locationChanged, forceUpload: true, detail: "accuracy")
        #expect(await preferences.uploadedPayloads().count == 1)
    }

    private actor PreparationGate {
        private var gate: CheckedContinuation<Void, Never>?
        private var opened = false
        private var started = false
        func version() async -> String {
            started = true
            if !opened { await withCheckedContinuation { gate = $0 } }
            return "test"
        }
        func hasStarted() -> Bool { started }
        func release() { opened = true; gate?.resume(); gate = nil }
    }

    @Test("active preparation retains committed A when replacement B persistence fails")
    func activePreparationDuringFailedReplacement() async throws {
        let coordinates = CLLocationCoordinate2D(latitude: 39, longitude: -104)
        let cell = try SwiftyH3Hasher().h3Cell(for: coordinates)
        func observation(_ time: TimeInterval) -> LocationSnapshot {
            LocationSnapshot(coordinates: coordinates, timestamp: Date(timeIntervalSince1970: time),
                accuracy: 25, placemarkSummary: nil, h3Cell: cell)
        }
        let old = observation(100)
        let store = SuspendedQueueStore(failFirst: true, pauseAt: 2)
        let preparation = PreparationGate()
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), installationIdProvider: { "install" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            osVersionProvider: { await preparation.version() }, retryDelaysSeconds: [0], queueStore: store)
        let active = Task { await pusher.enqueuePresence(old,
            source: .foregroundLocationChange, reason: .locationChanged) }
        while await !preparation.hasStarted() { await Task.yield() }
        let replacement = Task { await pusher.enqueuePresence(observation(200),
            source: .foregroundLocationChange, reason: .locationChanged) }
        while await !store.hasStarted() { await Task.yield() }
        await preparation.release()
        #expect(await active.value)
        #expect(await uploader.uploadedPayloads().isEmpty)
        await store.release()
        #expect(await replacement.value == false)
        #expect(await store.loadPendingRequests().count == 1)
        await pusher.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().map(\.capturedAt) == [old.timestamp])
        #expect(await store.loadPendingRequests().isEmpty)
    }

    private actor SuspendedLoadStore: LocationUploadQueueStoring {
        private var pending: [PersistedLocationUploadRequest]
        private var gate: CheckedContinuation<Void, Never>?
        private var loads = 0
        init(seed: PersistedLocationUploadRequest) { pending = [seed] }
        func loadPendingRequests() async -> [PersistedLocationUploadRequest] {
            loads += 1
            let snapshot = pending
            await withCheckedContinuation { gate = $0 }
            return snapshot
        }
        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async { pending = requests }
        func loadCount() -> Int { loads }
        func release() { gate?.resume(); gate = nil }
        func stored() -> [PersistedLocationUploadRequest] { pending }
    }

    @Test("overlapping startup admissions share restored state without overwriting newer evidence")
    func suspendedLoadPreservesNewest() async throws {
        let old = makeContext(timestamp: Date(timeIntervalSince1970: 100))
        let newest = makeContext(timestamp: Date(timeIntervalSince1970: 200))
        let store = SuspendedLoadStore(seed: .init(source: .foregroundLocationChange, reason: .locationChanged,
            forceUpload: false, installationId: "install", requestedAt: Date(timeIntervalSince1970: 100),
            isSubscribed: true, authorizationState: "always", apnsToken: "token",
            operation: .locationSnapshot(context: PersistedLocationContext(old)), mesoNotificationsEnabled: true))
        let entries = Mutex(0)
        let admissions = Mutex(0)
        let pusher = LocationSnapshotPusher(locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: MockPreferenceUploader(), installationIdProvider: {
                entries.withLock { $0 += 1 }; return "install"
            }, locationUploadEnabledProvider: { admissions.withLock { $0 += 1 }; return true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: store)
        let first = Task { await pusher.enqueue(old, source: .foregroundLocationChange, reason: .locationChanged) }
        while await store.loadCount() == 0 { await Task.yield() }
        let second = Task { await pusher.enqueue(newest, source: .foregroundLocationChange, reason: .locationChanged) }
        while admissions.withLock({ $0 }) < 2 { await Task.yield() }
        let drain = Task { await pusher.drainPendingUploads(using: .init(uploadQuota: 0,
            deadline: ContinuousClock().now.advanced(by: .seconds(5)))) }
        await store.release()
        await first.value
        await second.value
        _ = await drain.value
        #expect(await store.loadCount() == 1)
        #expect(entries.withLock { $0 } == 2)
        #expect(await store.stored().first?.operation == .locationSnapshot(context: PersistedLocationContext(newest)))
    }

    private actor FailingQueueStore: LocationUploadQueueStoring {
        func loadPendingRequests() async -> [PersistedLocationUploadRequest] { [] }
        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
            throw URLError(.cannotWriteToFile)
        }
    }

    @Test("presence caller observes failed durable enqueue without starting transfer")
    func presencePersistenceFailure() async throws {
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(locationUploader: uploader,
            preferenceUploader: MockPreferenceUploader(), installationIdProvider: { "install" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            queueStore: FailingQueueStore())
        let coordinates = CLLocationCoordinate2D(latitude: 39, longitude: -104)
        let observation = LocationSnapshot(coordinates: coordinates, timestamp: Date(timeIntervalSince1970: 100),
            accuracy: 25, placemarkSummary: nil, h3Cell: try SwiftyH3Hasher().h3Cell(for: coordinates))
        #expect(await pusher.enqueuePresence(observation, source: .foregroundLocationChange,
            reason: .locationChanged) == false)
        #expect(await uploader.uploadedPayloads().isEmpty)
    }

    @Test("invalid and out-of-order fixes preserve accepted evidence", arguments: [false, true])
    func send_validatesBeforeForce(force: Bool) async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let provider = LocationProvider(
            geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)),
            hasher: MockHasher(mode: .success(sampleH3Cell)), nowProvider: { now }
        )
        let initial = makeUpdate(lat: 39, lon: -104, timestamp: now, accuracy: 25)
        #expect(await provider.send(update: initial) == .accepted)
        for (lat, accuracy, timestamp) in [
            (91.0, 25.0, now), (Double.nan, 25.0, now),
            (39.0, -1.0, now), (39.0, 0.0, now), (39.0, Double.nan, now), (39.0, Double.infinity, now),
            (39.0, 25.0, now.addingTimeInterval(1)),
            (39.0, 25.0, now.addingTimeInterval(-1))
        ] {
            #expect(await provider.send(update: makeUpdate(
                lat: lat, lon: -104, timestamp: timestamp, accuracy: accuracy,
                forceAcceptance: force
            )) == .rejected)
        }
        #expect(await provider.send(update: initial) == .redundant)
        #expect(await provider.snapshot()?.timestamp == now)
    }

    private struct MovementFailureHasher: LocationHashing {
        let cell: Int64

        func h3Cell(for coord: CLLocationCoordinate2D) throws -> Int64 {
            guard coord.latitude == 39, coord.longitude == -104 else { throw GeocodeError.noResults }
            return cell
        }
    }

    @Test("H3 failure after movement cannot reuse a previous cell")
    func send_rejectsUnresolvableMovement() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let cached = LocationSnapshot(coordinates: .init(latitude: 39, longitude: -104),
                                      timestamp: now.addingTimeInterval(-10), accuracy: 25,
                                      placemarkSummary: nil, h3Cell: sampleH3Cell)
        let provider = LocationProvider(
            hasher: MovementFailureHasher(cell: sampleH3Cell),
            snapshotCache: MockSnapshotCache(storedSnapshot: cached), nowProvider: { now }
        )
        #expect(await provider.send(update: makeUpdate(
            lat: 40, lon: -105, timestamp: now, accuracy: 25, forceAcceptance: true
        )) == .rejected)
        #expect(await provider.snapshot() == cached)
    }

    private actor PlacemarkGate: LocationGeocoding {
        private var calls = 0
        private var release: CheckedContinuation<String, Never>?
        let started: AsyncStream<Void>
        private let signal: AsyncStream<Void>.Continuation

        init() { (started, signal) = AsyncStream.makeStream() }

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            calls += 1
            if calls == 1 {
                return await withCheckedContinuation { release = $0; signal.yield(()) }
            }
            return ""
        }

        func callCount() -> Int { calls }

        func finish() { release?.resume(returning: "Old"); release = nil }
    }

    @Test("suspended placemark enrichment preserves newer accepted evidence")
    func ensurePlacemark_preservesNewerEvidenceDuringOverlap() async throws {
        let gate = PlacemarkGate()
        let now = Date(timeIntervalSince1970: 10_000)
        let provider = LocationProvider(geocoder: gate,
            hasher: MockHasher(mode: .success(sampleH3Cell)), nowProvider: { now })
        await provider.send(update: makeUpdate(lat: 39, lon: -104, timestamp: now.addingTimeInterval(-10), accuracy: 25))
        var started = gate.started.makeAsyncIterator()
        _ = await started.next()
        let original = try #require(await provider.snapshot())
        let enrichment = Task { await provider.ensurePlacemark(for: original) }
        await provider.send(update: makeUpdate(lat: 41, lon: -106, timestamp: now, accuracy: 25, forceAcceptance: true))
        await gate.finish()
        let enriched = await enrichment.value
        #expect(enriched == original)
        #expect(await provider.snapshot()?.timestamp == now)
        #expect(await provider.snapshot()?.coordinates.latitude == 41)
    }

    @Test("ordinary admission of stale evidence leaves the foreground freshness opportunity available")
    func send_staleAcceptanceDoesNotSatisfyForegroundActivation() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let clock = Mutex(now)
        let activation = ForegroundLocationActivation(startedAt: now, evidenceNotBefore: nil)
        let original = CLLocationCoordinate2D(latitude: 39.7392, longitude: -104.9903)
        let nearby = CLLocationCoordinate2D(latitude: 39.73925, longitude: -104.9903)
        let hasher = SwiftyH3Hasher()
        let cell = try hasher.h3Cell(for: original)
        #expect(try hasher.h3Cell(for: nearby) == cell)

        let suite = "foreground-freshness-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let cache = LocationSnapshotCache(suiteName: suite)
        let restored = now.addingTimeInterval(-100)
        cache.save(.init(coordinates: original, timestamp: restored, accuracy: 15, h3Cell: cell))
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)),
                                        hasher: hasher, snapshotCache: cache,
                                        nowProvider: { clock.withLock { $0 } })
        #expect(await provider.snapshot()?.timestamp == restored)

        func deliver(_ coordinates: CLLocationCoordinate2D, captured: TimeInterval,
                     received: TimeInterval) async -> LocationAcceptance {
            clock.withLock { $0 = now.addingTimeInterval(received) }
            return await provider.send(update: .init(coordinates: coordinates,
                timestamp: now.addingTimeInterval(captured), accuracy: 15, foregroundActivation: activation))
        }

        // Twenty seconds old at receipt, but the prior capture is ninety seconds older.
        #expect(await deliver(original, captured: -10, received: 10) == .accepted)
        #expect(cache.load()?.timestamp == now.addingTimeInterval(-10))

        #expect(await deliver(nearby, captured: 11, received: 11) == .accepted)
        #expect(await provider.snapshot()?.coordinates.latitude == nearby.latitude)
        #expect(cache.load()?.timestamp == now.addingTimeInterval(11))
        #expect(cache.load()?.coordinates.latitude == nearby.latitude)

        #expect(await deliver(original, captured: 12, received: 12) == .redundant)

        // A later stale fix admitted by the silence gate cannot reopen this activation.
        #expect(await deliver(nearby, captured: 75, received: 100) == .accepted)
        #expect(await deliver(original, captured: 101, received: 101) == .redundant)
        #expect(await provider.snapshot()?.timestamp == now.addingTimeInterval(75))
        #expect(cache.load()?.timestamp == now.addingTimeInterval(75))
    }

    @Test("snapshot is nil before any updates")
    func snapshot_isNilInitially() async {
        let provider = LocationProvider()
        let snapshot = await provider.snapshot()
        #expect(snapshot == nil)
    }
    
    @Test("snapshot restores from cache at startup")
    func snapshot_restoresFromCacheAtStartup() async throws {
        let now = Date(timeIntervalSince1970: 1_234_500)
        let cached = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
            timestamp: now,
            accuracy: 42,
            placemarkSummary: "Oklahoma City, OK",
            h3Cell: sampleH3Cell
        )
        let cache = MockSnapshotCache(storedSnapshot: cached)
        let provider = LocationProvider(hasher: MockHasher(mode: .success(sampleH3Cell)),
                                        snapshotCache: cache, nowProvider: { now })
        
        let snapshot = try #require(await provider.snapshot())
        #expect(snapshot.coordinates.latitude == cached.coordinates.latitude)
        #expect(snapshot.coordinates.longitude == cached.coordinates.longitude)
        #expect(snapshot.timestamp == now)
        #expect(snapshot.placemarkSummary == "Oklahoma City, OK")
        #expect(snapshot.h3Cell == sampleH3Cell)
    }

    @Test("recent cache must satisfy accepted accuracy and spatial identity",
          arguments: [0, 1, 2, 3, 4, 5, 6, 7])
    func snapshot_rejectsInvalidCachedEvidence(scenario: Int) async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let cached = LocationSnapshot(
            coordinates: .init(latitude: scenario == 6 ? 91 : 39, longitude: -104),
            timestamp: now.addingTimeInterval(-30),
            accuracy: [25, 0, -1, Double.nan, Double.infinity, 150, 25, 25][scenario],
            placemarkSummary: "Cached", h3Cell: scenario == 7 ? nil : sampleH3Cell
        )
        // Scenario 0 reproduces legacy coordinates paired with a previous location's cell.
        let hasher = MockHasher(mode: .success(scenario == 0 ? sampleH3Cell + 1 : sampleH3Cell))
        let cache = MockSnapshotCache(storedSnapshot: cached)
        let provider = LocationProvider(hasher: hasher, snapshotCache: cache, nowProvider: { now })
        #expect(await provider.snapshot() == nil)
        #expect(cache.saveCount == 0)
        #expect(cache.storedSnapshot?.timestamp == cached.timestamp)
    }

    @Test("cache restoration fails closed when H3 derivation fails")
    func snapshot_rejectsCacheOnHashFailure() async {
        let now = Date(timeIntervalSince1970: 10_000)
        let cached = LocationSnapshot(coordinates: .init(latitude: 39, longitude: -104),
                                      timestamp: now, accuracy: 25, placemarkSummary: nil, h3Cell: sampleH3Cell)
        let provider = LocationProvider(hasher: MockHasher(mode: .failure(GeocodeError.noResults)),
            snapshotCache: MockSnapshotCache(storedSnapshot: cached), nowProvider: { now })
        #expect(await provider.snapshot() == nil)
    }

    @Test("snapshot ignores stale cached snapshot at startup")
    func snapshot_ignoresStaleCacheAtStartup() async {
        let now = Date(timeIntervalSince1970: 20_000)
        let staleTimestamp = now.addingTimeInterval(-(60 * 60 + 1))
        let cached = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
            timestamp: staleTimestamp,
            accuracy: 42,
            placemarkSummary: "Oklahoma City, OK",
            h3Cell: sampleH3Cell
        )
        let cache = MockSnapshotCache(storedSnapshot: cached)
        let provider = LocationProvider(hasher: MockHasher(mode: .success(sampleH3Cell)),
                                        snapshotCache: cache, nowProvider: { now })

        let snapshot = await provider.snapshot()
        #expect(snapshot == nil)
    }

    @Test("send rejects updates with low accuracy")
    func send_rejectsLowAccuracy() async {
        let provider = LocationProvider()
        let now = Date()
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: now, accuracy: 150))

        let snapshot = await provider.snapshot()
        #expect(snapshot == nil)
    }

    @Test("send accepts first update and stores snapshot")
    func send_acceptsFirstUpdate() async throws {
        let provider = LocationProvider()
        let now = Date()
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: now, accuracy: 50))

        let snapshot = await provider.snapshot()
        let value = try #require(snapshot)
        #expect(value.coordinates.latitude == 39.0)
        #expect(value.coordinates.longitude == -104.0)
        #expect(value.timestamp == now)
        #expect(value.accuracy == 50)
    }

    @Test("send accepts explicit refresh even when throttle would normally suppress it")
    func send_acceptsExplicitRefreshWhenStationary() async throws {
        let provider = LocationProvider()
        let first = Date(timeIntervalSince1970: 1_000)
        let second = first.addingTimeInterval(6)

        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: first, accuracy: 50))
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: second, accuracy: 50, forceAcceptance: true))

        let snapshot = try #require(await provider.snapshot())
        #expect(snapshot.timestamp == second)
        #expect(snapshot.coordinates.latitude == 39.0)
        #expect(snapshot.coordinates.longitude == -104.0)
    }
    
    @Test("send persists accepted snapshot to cache")
    func send_persistsAcceptedSnapshotToCache() async throws {
        let cache = MockSnapshotCache()
        let provider = LocationProvider(snapshotCache: cache)
        let now = Date(timeIntervalSince1970: 1_234_560)
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: now, accuracy: 50))
        
        let cached = try #require(cache.storedSnapshot)
        #expect(cached.coordinates.latitude == 39.0)
        #expect(cached.coordinates.longitude == -104.0)
        #expect(cached.timestamp == now)
    }
    
    @Test("send stores h3 hash when hasher succeeds")
    func send_storesH3Hash() async throws {
        let provider = LocationProvider(
            geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)),
            hasher: MockHasher(mode: .success(sampleH3Cell))
        )
        let now = Date()
        
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: now, accuracy: 25))
        
        let snapshot = try #require(await provider.snapshot())
        #expect(snapshot.h3Cell == sampleH3Cell)
    }
    
    @Test("minimal presence rejects invalid observation evidence", arguments: 0...7)
    func minimalPresence_rejectsInvalidEvidence(scenario: Int) async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let coordinates = CLLocationCoordinate2D(latitude: 39, longitude: -104)
        let cell = try SwiftyH3Hasher(resolution: scenario == 2 ? .res7 : .res8).h3Cell(for: coordinates)
        let snapshot = LocationSnapshot(
            coordinates: scenario == 7 ? CLLocationCoordinate2D(latitude: 91, longitude: -104) : coordinates,
            timestamp: scenario == 3 ? now.addingTimeInterval(1) : now,
            accuracy: scenario == 4 ? .nan : (scenario == 5 ? -1 : (scenario == 6 ? 0 : 25)),
            placemarkSummary: nil, h3Cell: scenario == 0 ? nil : (scenario == 1 ? 1 : cell)
        )
        let uploads = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploads, preferenceUploader: MockPreferenceUploader(),
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { now }, retryDelaysSeconds: [0], queueStore: store
        )
        await pusher.enqueuePresence(snapshot, source: .foregroundLocationChange, reason: .locationChanged)
        #expect(await uploads.uploadedPayloads().isEmpty)
        #expect(await store.current().isEmpty)
    }

    @Test("minimal presence preserves observation evidence through durable queue reopen", arguments: [false, true])
    func minimalPresence_reopensWithoutRegionMetadata(background: Bool) async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let coordinates = CLLocationCoordinate2D(latitude: 39, longitude: -104)
        let snapshot = LocationSnapshot(coordinates: coordinates, timestamp: now.addingTimeInterval(-45),
            accuracy: 25, placemarkSummary: "Display only", h3Cell: try SwiftyH3Hasher().h3Cell(for: coordinates))
        let suite = "minimal-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let first = LocationSnapshotPusher(
            locationUploader: OfflineSnapshotUploader(), preferenceUploader: MockPreferenceUploader(),
            installationIdProvider: { "installation" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { now }, retryDelaysSeconds: [0],
            queueStore: UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        )
        if background {
            let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Test")), nowProvider: { now })
            let accepted = await LocationPresenceRuntime.acceptBackgroundUpdate(
                LocationUpdate(coordinates: coordinates, timestamp: snapshot.timestamp, accuracy: snapshot.accuracy),
                provider: provider, enqueuer: BackgroundPresenceEnqueuer(pusher: first), now: now
            )
            #expect(accepted == .accepted)
        } else {
            await first.enqueuePresence(snapshot, source: .foregroundLocationChange, reason: .locationChanged)
        }
        let uploads = MockSnapshotUploader()
        let reopenedStore = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        #expect(await reopenedStore.loadPendingRequests().count == 1)
        let reopened = LocationSnapshotPusher(
            locationUploader: uploads, preferenceUploader: MockPreferenceUploader(),
            installationIdProvider: { "installation" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { now }, retryDelaysSeconds: [0],
            queueStore: reopenedStore
        )
        await reopened.drainPendingUploads()
        let payload = try #require(await uploads.uploadedPayloads().first)
        #expect(payload.capturedAt == snapshot.timestamp)
        #expect(payload.locationAgeSeconds == 45)
        #expect(payload.horizontalAccuracyMeters == 25)
        #expect(payload.h3Cell == snapshot.h3Cell && payload.h3Resolution == 8)
        #expect(payload.county == nil && payload.zone == nil && payload.fireZone == nil)
        #expect(payload.countyLabel == nil && payload.fireZoneLabel == nil)
        #expect(await reopenedStore.loadPendingRequests().isEmpty)
    }

    @MainActor
    private final class ManualBackgroundGrant {
        var expiration: (@MainActor @Sendable () -> Void)?
        var ended = 0
        func begin(_ expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
            self.expiration = expiration
            return UIBackgroundTaskIdentifier(rawValue: 1)
        }
        func end(_ identifier: UIBackgroundTaskIdentifier) { ended += 1 }
    }

    @Test("background grant preserves durable newest intent during blocked transport and weather",
          arguments: [false, true])
    @MainActor
    func backgroundPresenceExpiresWithoutLosingIntent(expire: Bool) async throws {
        // The production queue's ISO8601 encoding stores whole-second timestamps.
        let now = Date(timeIntervalSince1970: 10_000)
        let suite = "background-presence-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let uploader = GateableSnapshotUploader(failFirst: true)
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader, preferenceUploader: MockPreferenceUploader(),
            installationIdProvider: { "installation" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { now },
            retryDelaysSeconds: [0], queueStore: store
        )
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Test")), nowProvider: { now })
        let enqueuer = BackgroundPresenceEnqueuer(pusher: pusher)
        let first = makeUpdate(lat: 39, lon: -104, timestamp: now.addingTimeInterval(-120), accuracy: 25)
        let newest = makeUpdate(lat: 39, lon: -104, timestamp: now, accuracy: 25)
        let grant = ManualBackgroundGrant()
        let workCancelled = Mutex(false)
        let (weatherStarted, started) = AsyncStream<Void>.makeStream()
        let (weatherGate, _) = AsyncStream<Void>.makeStream()
        let delivery = Task {
            await BackgroundPresenceDelivery.run(begin: grant.begin, end: grant.end) {
                let accepted = await LocationPresenceRuntime.acceptBackgroundUpdate(
                    first, provider: provider, enqueuer: enqueuer, now: now
                )
                #expect(accepted == .accepted)
                let persisted = await store.loadPendingRequests()
                #expect(persisted.count == 1)
                #expect(persisted.first?.source == .backgroundLocationChange)
                async let transport: Void = pusher.drainPendingUploads()
                // Represents the discretionary handler remaining active during another delivery.
                await withTaskCancellationHandler {
                    started.yield(()) // The cancellation handler is installed before the test expires the grant.
                    for await _ in weatherGate { }
                } onCancel: {
                    workCancelled.withLock { $0 = true }
                }
                await transport
                return accepted
            }
        }
        var events = weatherStarted.makeAsyncIterator()
        await events.next()
        await uploader.waitForFirstAttempt()
        let accepted = await LocationPresenceRuntime.acceptBackgroundUpdate(
            newest, provider: provider, enqueuer: enqueuer, now: now
        )
        #expect(accepted == .accepted)
        if expire {
            grant.expiration?()
            // No actor turn or suspension may intervene between expiration and cleanup.
            #expect(workCancelled.withLock { $0 })
            #expect(grant.ended == 1)
        } else {
            delivery.cancel()
        }
        await uploader.unblock()
        #expect(await delivery.value == .rejected)
        #expect(grant.ended == 1)
        let restoredUploads = MockSnapshotUploader()
        let reopenedStore = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        #expect(await reopenedStore.loadPendingRequests().count == 1)
        let restored = LocationSnapshotPusher(
            locationUploader: restoredUploads, preferenceUploader: MockPreferenceUploader(),
            installationIdProvider: { "installation" }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, nowProvider: { now },
            retryDelaysSeconds: [0], queueStore: reopenedStore
        )
        await restored.drainPendingUploads()
        #expect(await restoredUploads.uploadedPayloads().map(\.capturedAt) == [newest.timestamp])
        #expect(await reopenedStore.loadPendingRequests().isEmpty)
    }

    @Test("background grant normal completion ends exactly once")
    @MainActor
    func backgroundPresenceNormalCompletionEndsOnce() async {
        let grant = ManualBackgroundGrant()
        let result = await BackgroundPresenceDelivery.run(begin: grant.begin, end: grant.end) { .accepted }
        #expect(result == .accepted)
        #expect(grant.ended == 1)
        // A late/repeated expiration must not end a completed assertion again.
        grant.expiration?()
        grant.expiration?()
        #expect(grant.ended == 1)
    }

    private struct UnavailableContextResolver: LocationContextResolving {
        func prepareCurrentContext(
            requiresFreshLocation: Bool, showsAuthorizationPrompt: Bool,
            authorizationTimeout: Double, locationTimeout: Double,
            maximumAcceptedLocationAge: TimeInterval, placemarkTimeout: Double, minimumObservationTimestamp: Date?
        ) async throws -> LocationContext { throw LocationContextError.locationUnavailable }

        func resolveContext(
            from snapshot: LocationSnapshot, maximumAcceptedLocationAge: TimeInterval?, placemarkTimeout: Double
        ) async throws -> LocationContext { throw LocationContextError.locationUnavailable }
    }

    @MainActor
    @Test("startup and token drain advertise meso preference without location or Settings")
    func mesoPreference_sessionDrainSynchronizesWithoutLocation() async throws {
        let preferences = MockPreferenceUploader()
        let snapshots = MockSnapshotUploader()
        let token = TokenBox("")
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: snapshots, preferenceUploader: preferences,
            apnsTokenProvider: { token.value() }, installationIdProvider: { "meso-install" },
            subscriptionStatusProvider: { false }, mesoNotificationEnabledProvider: { false },
            locationUploadEnabledProvider: { false }, authorizationStatusProvider: { .denied }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: store
        )
        let provider = LocationProvider(snapshotCache: NoOpLocationSnapshotCache())
        let session = LocationSession(
            locationClient: makeLocationClient(provider: provider),
            locationManager: LocationManager(onUpdate: { _ in .accepted }),
            locationContextResolver: UnavailableContextResolver(), locationUploadCoordinator: pusher
        )
        await session.drainPendingLocationUploads()
        #expect(await store.current().isEmpty)
        #expect(await preferences.uploadedPayloads().count == 1)
        token.set("token")
        await session.drainPendingLocationUploads()
        let payload = try #require(await preferences.uploadedPayloads().last)
        #expect(payload.mesoNotificationsEnabled == false)
        #expect(payload.isSubscribed == false)
        #expect(await snapshots.uploadedPayloads().isEmpty)
    }

    @Test("in-flight meso toggle round trip sends current consent last")
    func mesoPreference_inFlightRoundTrip() async throws {
        let state = TokenBox("true")
        let uploader = GateablePreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(), preferenceUploader: uploader,
            apnsTokenProvider: { "token" }, installationIdProvider: { "meso-install" },
            mesoNotificationEnabledProvider: { state.value() == "true" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )
        let first = Task {
            await pusher.enqueuePreferenceSync(
                source: .settingsPreference, requestReason: .preferenceChanged,
                forceUpload: true, detail: "meso-notification"
            )
            uploader.firstAttempt.finish()
        }
        let started = await uploader.firstAttempt.wait()
        if !started { await uploader.unblock() }
        try #require(started)
        state.set("false")
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        state.set("true")
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        await uploader.unblock()
        await first.value
        #expect(await uploader.uploadedPayloads().map(\.mesoNotificationsEnabled) == [true, true])
    }

    @Test("legacy and explicit meso pending keys stay stable across preference changes")
    func mesoPreference_legacyPendingKeysAreStable() async throws {
        let suite = "meso-legacy-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        try await store.savePendingRequests([persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10))])
        let state = TokenBox("true")
        let first = LocationSnapshotPusher(
            locationUploader: OfflineSnapshotUploader(), preferenceUploader: OfflinePreferenceUploader(),
            apnsTokenProvider: { "" }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            mesoNotificationEnabledProvider: { state.value() == "true" },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store
        )
        await first.drainPendingUploads()
        state.set("false")
        await first.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        let reopened = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let snapshots = MockSnapshotUploader()
        let second = LocationSnapshotPusher(
            locationUploader: snapshots, preferenceUploader: MockPreferenceUploader(),
            apnsTokenProvider: { "token" }, mesoNotificationEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: reopened
        )
        await second.drainPendingUploads()
        #expect(await reopened.loadPendingRequests().isEmpty)
        let payloads = await snapshots.uploadedPayloads()
        #expect(payloads.count == 1)
        #expect(payloads.allSatisfy { $0.mesoNotificationsEnabled == false })
    }

    @Test("meso preference survives a durable queue reopen and bounded drain", arguments: [false, true])
    func mesoPreference_survivesQueueReopen(enabled: Bool) async throws {
        let suite = "meso-queue-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let first = LocationSnapshotPusher(
            locationUploader: OfflineSnapshotUploader(),
            preferenceUploader: OfflinePreferenceUploader(),
            apnsTokenProvider: { "" },
            installationIdProvider: { "meso-install" },
            subscriptionStatusProvider: { false },
            mesoNotificationEnabledProvider: { enabled },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        await first.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        await first.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        let reopened = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let requests = await reopened.loadPendingRequests()
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.mesoNotificationsEnabled == enabled })
        let snapshots = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let second = LocationSnapshotPusher(
            locationUploader: snapshots, preferenceUploader: preferences,
            apnsTokenProvider: { "new-token" },
            subscriptionStatusProvider: { false },
            mesoNotificationEnabledProvider: { !enabled },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: reopened
        )
        let outcome = await second.drainPendingUploads(
            using: .init(uploadQuota: 2, deadline: .now.advanced(by: .seconds(10)))
        )
        #expect(outcome == .drained)
        let snapshot = try #require(await snapshots.uploadedPayloads().first)
        let preference = try #require(await preferences.uploadedPayloads().first)
        #expect(snapshot.mesoNotificationsEnabled == !enabled)
        #expect(preference.mesoNotificationsEnabled == !enabled)
        #expect(snapshot.isSubscribed == false)
        #expect(preference.isSubscribed == false)
    }

    @Test("meso preference change bypasses semantic deduplication")
    func mesoPreference_changeSynchronizes() async throws {
        let state = TokenBox("true")
        let uploader = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(), preferenceUploader: uploader,
            apnsTokenProvider: { "token" }, installationIdProvider: { "meso-install" },
            mesoNotificationEnabledProvider: { state.value() == "true" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: InMemoryUploadQueueStore()
        )
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        state.set("false")
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        state.set("true")
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference, requestReason: .preferenceChanged,
            forceUpload: true, detail: "meso-notification"
        )
        #expect(await uploader.uploadedPayloads().map(\.mesoNotificationsEnabled) == [true, false, true])
    }

    @Test("location context pusher carries targeting codes without optional labels")
    func locationContextPusher_includesTimestampAndApnsToken() async throws {
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        let original = makeContext()
        let context = LocationContext(snapshot: original.snapshot, h3Cell: original.h3Cell,
            grid: makeGridSnapshot(countyLabel: nil, fireZoneLabel: nil))
        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        
        let payloads = await uploader.uploadedPayloads()
        let payload = try #require(payloads.first)
        #expect(payload.capturedAt == context.snapshot.timestamp)
        #expect(payload.installationId == "install-abc-123")
        #expect(payload.apnsDeviceToken == "apns-token-123")
        #expect(payload.county == "OKC109")
        #expect(payload.zone == "OKZ025")
        #expect(payload.fireZone == "OKZ025")
        #expect(payload.countyLabel == nil && payload.fireZoneLabel == nil)
        #expect(payload.h3Cell == sampleH3Cell)
        #expect(payload.isSubscribed == false)
        #expect(payload.source == LocationUploadSource.manualRefresh.rawValue)
        #expect(payload.auth == "always")
    }

    @Test("location context pusher permits upload without APNs")
    func locationContextPusher_skipsUploadWithoutApnsToken() async {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { " " },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("location sends without an APNs token")
    func locationContextPusher_missingTokenPersistsAndDrainsOnRetry() async throws {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let tokenState = TokenBox("")
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { tokenState.value() },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        let context = makeContext()

        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        #expect(await store.current().isEmpty)
        tokenState.set("apns-token-123")
        await pusher.drainPendingUploads()

        #expect(await uploader.uploadedPayloads().count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("opt-out preference sync sends without location or APNs")
    func locationContextPusher_preferenceSyncWithoutContext_missingTokenPersists() async throws {
        let locationUploader = MockSnapshotUploader()
        let preferenceUploader = MockPreferenceUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: locationUploader,
            preferenceUploader: preferenceUploader,
            apnsTokenProvider: { "" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "location-sharing"
        )

        #expect(await locationUploader.uploadedPayloads().isEmpty)
        let payload = try #require(await preferenceUploader.uploadedPayloads().first)
        #expect(payload.isSubscribed == false)
        #expect(payload.apnsDeviceToken.isEmpty)
        #expect(await store.current().isEmpty)
    }

    @Test("opt-out preference sync without location context drains when APNs token arrives")
    func locationContextPusher_preferenceSyncWithoutContext_drainsOnTokenArrival() async throws {
        let locationUploader = MockSnapshotUploader()
        let preferenceUploader = MockPreferenceUploader()
        let store = InMemoryUploadQueueStore()
        let tokenState = TokenBox("")
        let pusher = LocationSnapshotPusher(
            locationUploader: locationUploader,
            preferenceUploader: preferenceUploader,
            apnsTokenProvider: { tokenState.value() },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        #expect(await store.current().isEmpty)

        tokenState.set("apns-token-123")
        await pusher.drainPendingUploads()

        #expect(await locationUploader.uploadedPayloads().isEmpty)
        let payload = try #require(await preferenceUploader.uploadedPayloads().first)
        #expect(payload.source == LocationUploadSource.settingsPreference.rawValue)
        #expect(payload.isSubscribed == false)
        #expect(payload.reason == LocationUploadReason.preferenceChanged.rawValue)
        #expect(await store.current().isEmpty)
    }

    @Test("reopened queues suppress revoked location on ordinary and bounded token drains",
          arguments: [false, true], [false, true])
    func consentReplay_revokedLocation(bounded: Bool, denied: Bool) async throws {
        let suite = "revoked-reopen-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try await UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
            .savePendingRequests([persistedUploadRequest(requestedAt: .now)])
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let token = TokenBox("")
        let locations = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: locations, preferenceUploader: preferences,
            apnsTokenProvider: { token.value() }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false }, locationUploadEnabledProvider: { denied },
            authorizationStatusProvider: { denied ? .denied : .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: store
        )
        await pusher.drainPendingUploads()
        #expect(await store.loadPendingRequests().isEmpty)
        token.set("new-token")
        if bounded {
            let outcome = await pusher.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now.advanced(by: .seconds(5))))
            #expect(outcome == .drained)
        } else {
            await pusher.drainPendingUploads()
        }
        #expect(await locations.uploadedPayloads().isEmpty)
        #expect(await store.loadPendingRequests().isEmpty)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "opt-out")
        let payload = try #require(await preferences.uploadedPayloads().last)
        #expect(payload.isSubscribed == false)
        #expect(payload.apnsDeviceToken == "new-token")
    }

    @Test("queued preferences use current consent and permit later re-enablement")
    func consentReplay_preferenceReenable() async throws {
        let subscribed = BoolBox(true)
        let token = TokenBox("")
        let store = InMemoryUploadQueueStore()
        let preferences = MockPreferenceUploader()
        func reopened() -> LocationSnapshotPusher {
            LocationSnapshotPusher(
                locationUploader: MockSnapshotUploader(), preferenceUploader: preferences,
                apnsTokenProvider: { token.value() }, installationIdProvider: { "install-abc-123" },
                subscriptionStatusProvider: { subscribed.value() }, mesoNotificationEnabledProvider: { false },
                locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .denied }, accuracyAuthorizationProvider: { .fullAccuracy },
                retryDelaysSeconds: [0], queueStore: store
            )
        }
        await reopened().enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                               forceUpload: true, detail: "old-opt-in")
        await store.savePendingRequests([PersistedLocationUploadRequest(
            source: .settingsPreference, reason: .preferenceChanged, forceUpload: true,
            installationId: "install-abc-123", requestedAt: .distantPast, isSubscribed: true,
            authorizationState: "always", apnsToken: "", operation: .preferenceSync)])
        subscribed.set(false)
        token.set("current-token")
        let pusher = reopened()
        await pusher.drainPendingUploads()
        let optOut = try #require(await preferences.uploadedPayloads().last)
        #expect(optOut.isSubscribed == false)
        #expect(optOut.auth == "denied")
        #expect(optOut.mesoNotificationsEnabled == false)
        subscribed.set(true)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "reenable", isSubscribedOverride: true)
        #expect(await preferences.uploadedPayloads().last?.isSubscribed == true)
    }

    @Test("revocation after handoff prevents retries and legacy-source fallback", arguments: [503, 422])
    func consentReplay_retryAndFallback(status: Int) async {
        let sharing = BoolBox(true)
        let uploader = RevokingSnapshotUploader(sharing: sharing, status: status)
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader, preferenceUploader: MockPreferenceUploader(),
            apnsTokenProvider: { "token" }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true }, locationUploadEnabledProvider: { sharing.value() },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0, 1], queueStore: store
        )
        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await uploader.attemptCount() == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("an in-flight old location cannot cause a further transfer after opt-out")
    func consentReplay_inFlightBoundary() async throws {
        let sharing = BoolBox(true)
        let subscribed = BoolBox(true)
        let locations = GateableSnapshotUploader(failFirst: true)
        let preferences = MockPreferenceUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: locations, preferenceUploader: preferences,
            apnsTokenProvider: { "token" }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() }, locationUploadEnabledProvider: { sharing.value() },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store
        )
        let old = Task { await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved) }
        await locations.waitForFirstAttempt()
        sharing.set(false)
        subscribed.set(false)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "opt-out", isSubscribedOverride: false)
        await locations.unblock()
        await old.value
        await pusher.drainPendingUploads()
        #expect(await locations.attemptCount() == 1)
        #expect(await preferences.uploadedPayloads().last?.isSubscribed == false)
        // The first request already crossed handoff. Signal #379 owns its commit ordering.
    }

    @Test("explicit subscription intent survives token delay and reversal with lagging defaults")
    func consentReplay_delayedOverride() async throws {
        let token = TokenBox("")
        let subscribed = BoolBox(true)
        let preferences = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(), preferenceUploader: preferences,
            apnsTokenProvider: { token.value() }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: InMemoryUploadQueueStore()
        )
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "opt-out", isSubscribedOverride: false)
        token.set("token")
        await pusher.drainPendingUploads()
        #expect(await preferences.uploadedPayloads().last?.isSubscribed == false)
        subscribed.set(false)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "defaults-caught-up")
        subscribed.set(true)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "reenable", isSubscribedOverride: true)
        #expect(await preferences.uploadedPayloads().map(\.isSubscribed) == [false, false, true])
    }

    @Test("changed replay consent cannot coalesce away a newer opt-out",
          arguments: ["unbounded", "bounded", "expired"])
    func consentReplay_preservesFollowup(mode: String) async throws {
        let subscribed = BoolBox(true)
        let preferences = GateablePreferenceUploader()
        let request = PersistedLocationUploadRequest(
            source: .settingsPreference, reason: .preferenceChanged, forceUpload: true,
            installationId: "install-abc-123", requestedAt: .distantPast, isSubscribed: false,
            authorizationState: "always", apnsToken: "token", operation: .preferenceSync
        )
        let store = InMemoryUploadQueueStore(seed: [request])
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(), preferenceUploader: preferences,
            apnsTokenProvider: { "token" }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store
        )
        let drain = Task { () -> PendingLocationUploadDrainOutcome? in
            defer { preferences.firstAttempt.finish() }
            if mode == "unbounded" {
                await pusher.drainPendingUploads()
                return nil
            }
            let budget = mode == "expired" ? .init(uploadQuota: 1, deadline: .now) : quotaBudget(1)
            return await pusher.drainPendingUploads(using: budget)
        }
        let started = await preferences.firstAttempt.wait()
        if mode == "expired" {
            await preferences.unblock()
            #expect(!started)
            #expect(await drain.value == .remaining)
            #expect(await preferences.uploadedPayloads().isEmpty)
            #expect(await store.current() == [request])
            return
        }
        if !started { await preferences.unblock() }
        try #require(started, "Replay completed before its first preference upload")
        subscribed.set(false)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "opt-out", isSubscribedOverride: false)
        await preferences.unblock()
        _ = await drain.value
        #expect(await store.waitForEmpty())
        #expect(await preferences.uploadedPayloads().map(\.isSubscribed) == [true, false])
    }

    @Test("consent reversals during a follow-up cannot be deduped", arguments: [false, true])
    func consentReplay_roundTrip(initial: Bool) async throws {
        let subscribed = BoolBox(initial)
        let preferences = SteppedPreferenceUploader()
        let request = PersistedLocationUploadRequest(
            source: .settingsPreference, reason: .preferenceChanged, forceUpload: true,
            installationId: "install-abc-123", requestedAt: .distantPast, isSubscribed: !initial,
            authorizationState: "always", apnsToken: "token", operation: .preferenceSync
        )
        let store = InMemoryUploadQueueStore(seed: [request])
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(), preferenceUploader: preferences,
            apnsTokenProvider: { "token" }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() }, mesoNotificationEnabledProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, osVersionProvider: { "test-os" }, retryDelaysSeconds: [0], queueStore: store
        )
        let drain = Task { await pusher.drainPendingUploads() }
        #expect(await preferences.waitForAttempt(1))
        subscribed.set(!initial)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "reverse", isSubscribedOverride: !initial)
        await preferences.release(1)
        #expect(await preferences.waitForAttempt(2))
        subscribed.set(initial)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "restore", isSubscribedOverride: initial)
        await preferences.release(2)
        #expect(await preferences.waitForAttempt(3))
        await preferences.release(3)
        await drain.value
        #expect(await preferences.subscriptions() == [initial, !initial, initial])
        #expect(await preferences.osVersions() == ["test-os", "test-os", "test-os"])
        #expect(await store.current().isEmpty)
    }

    @Test("a delayed enable callback cannot override the current opt-out", arguments: [false, true], [false, true])
    func consentReplay_outOfOrderSettingsCallbacks(delayedToken: Bool, laggingDefaults: Bool) async throws {
        let subscribed = BoolBox(laggingDefaults)
        let token = TokenBox(delayedToken ? "" : "token")
        let locations = MockSnapshotUploader()
        let preferences = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: locations, preferenceUploader: preferences,
            apnsTokenProvider: { token.value() }, installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: InMemoryUploadQueueStore()
        )
        // The user enabled, then disabled. Deliver the newer disable callback first.
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "new-disable", isSubscribedOverride: false)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "old-enable", isSubscribedOverride: true)
        token.set("token")
        await pusher.drainPendingUploads()
        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        let sentPreferences = await preferences.uploadedPayloads()
        let sentLocations = await locations.uploadedPayloads()
        #expect(!sentPreferences.isEmpty)
        #expect(!sentLocations.isEmpty)
        #expect(sentPreferences.allSatisfy { !$0.isSubscribed })
        #expect(sentLocations.allSatisfy { $0.isSubscribed == false })

        // A genuine enable may also precede its defaults write. Stay opted out
        // until the authoritative setting catches up, including future uploads.
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "lagging-enable", isSubscribedOverride: true)
        #expect(await preferences.uploadedPayloads().allSatisfy { !$0.isSubscribed })
        subscribed.set(false)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "confirmed-disable")
        subscribed.set(true)
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "confirmed-enable", isSubscribedOverride: true)
        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await preferences.uploadedPayloads().last?.isSubscribed == true)
        #expect(await locations.uploadedPayloads().last?.isSubscribed == true)
    }

    @Test("preference sync uses explicit subscription override instead of provider value")
    func preferenceSync_usesExplicitSubscriptionOverride() async throws {
        let locationUploader = MockSnapshotUploader()
        let preferenceUploader = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: locationUploader,
            preferenceUploader: preferenceUploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification",
            isSubscribedOverride: false
        )

        let payload = try #require(await preferenceUploader.uploadedPayloads().first)
        #expect(payload.isSubscribed == false)
        #expect(await locationUploader.uploadedPayloads().isEmpty)
    }

    @Test("onboarding upload survives delayed APNs token and drains deterministically")
    func locationContextPusher_onboardingDelayedToken_drainUsesOnboardingSource() async throws {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let tokenState = TokenBox("")
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { tokenState.value() },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .onboarding, reason: .locationResolved)
        #expect(await store.current().isEmpty)

        tokenState.set("apns-token-123")
        await pusher.drainPendingUploads()

        let payload = try #require(await uploader.uploadedPayloads().first)
        #expect(payload.source == LocationUploadSource.onboarding.rawValue)
        #expect(payload.auth == "whenInUse")
        #expect(await store.current().isEmpty)
    }

    @Test("snapshot pusher persists pending request when upload fails after retry budget")
    func snapshotPusher_persistsOnRetryExhaustion() async throws {
        struct AlwaysFailingUploader: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: AlwaysFailingUploader(),
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await store.current().count == 1)
    }

    @Test("snapshot pusher persists pending request when upload is cancelled")
    func snapshotPusher_persistsOnCancellation() async throws {
        struct CancellingUploader: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                throw CancellationError()
            }
        }
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: CancellingUploader(),
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await store.current().count == 1)
    }

    @Test("preference sync persists pending request when upload fails after retry budget")
    func preferenceSync_persistsOnRetryExhaustion() async throws {
        struct AlwaysFailingPreferenceUploader: DevicePreferenceSyncUploading {
            func upload(_ payload: DevicePreferenceSyncPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: AlwaysFailingPreferenceUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        #expect(await store.current().count == 1)
    }

    @Test("preference sync persists pending request when upload is cancelled")
    func preferenceSync_persistsOnCancellation() async throws {
        struct CancellingPreferenceUploader: DevicePreferenceSyncUploading {
            func upload(_ payload: DevicePreferenceSyncPayload) async throws {
                throw CancellationError()
            }
        }

        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: CancellingPreferenceUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        #expect(await store.current().count == 1)
    }

    @Test("preference sync failed upload remains pending across immediate drain inside dedupe window")
    func preferenceSync_failedUploadImmediateDrain_doesNotDropPending() async throws {
        struct AlwaysFailingPreferenceUploader: DevicePreferenceSyncUploading {
            func upload(_ payload: DevicePreferenceSyncPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        let clock = ClockBox(Date(timeIntervalSince1970: 20_000))
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: AlwaysFailingPreferenceUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        #expect(await store.current().count == 1)

        await pusher.drainPendingUploads()
        #expect(await store.current().count == 1)
    }

    @Test("snapshot failed upload remains pending across immediate drain inside dedupe window")
    func snapshotPusher_failedUploadImmediateDrain_doesNotDropPending() async throws {
        struct AlwaysFailingUploader: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }

        let clock = ClockBox(Date(timeIntervalSince1970: 21_000))
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: AlwaysFailingUploader(),
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await store.current().count == 1)

        await pusher.drainPendingUploads()
        #expect(await store.current().count == 1)
    }

    @Test("preference sync failed upload retries on immediate drain and clears pending only after success")
    func preferenceSync_failOnceThenDrainSuccess_clearsPendingAfterSuccess() async throws {
        let uploader = FailFirstThenSucceedPreferenceUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 22_000))
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        #expect(await store.current().count == 1)

        await pusher.drainPendingUploads()
        #expect(await store.current().isEmpty)
        #expect(await uploader.uploadedPayloads().count == 2)
    }

    @Test("snapshot failed upload retries on immediate drain and clears pending only after success")
    func snapshotPusher_failOnceThenDrainSuccess_clearsPendingAfterSuccess() async throws {
        let uploader = FailFirstThenSucceedSnapshotUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 23_000))
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )

        await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        #expect(await store.current().count == 1)

        await pusher.drainPendingUploads()
        #expect(await store.current().isEmpty)
        #expect(await uploader.uploadedPayloads().count == 2)
    }

    @Test("preference sync drain removes persisted request on success")
    func preferenceSync_drainRemovesPersistedRequestOnSuccess() async throws {
        let uploader = MockPreferenceUploader()
        let persisted = PersistedLocationUploadRequest(
            source: .settingsPreference,
            reason: .preferenceChanged,
            forceUpload: true,
            installationId: "install-abc-123",
            requestedAt: Date(timeIntervalSince1970: 10_000),
            isSubscribed: false,
            authorizationState: "always",
            apnsToken: "",
            operation: .preferenceSync
        )
        let store = InMemoryUploadQueueStore(seed: [persisted])
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("snapshot pusher cancels retry during backoff and preserves pending request")
    func snapshotPusher_cancellationDuringBackoffStopsRetryAndPersistsPending() async throws {
        let uploader = BackoffCancellingUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0, 30],
            queueStore: store
        )

        let enqueueTask = Task {
            defer { uploader.firstAttempt.finish() }
            await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        }
        defer { enqueueTask.cancel() }
        try #require(await uploader.firstAttempt.wait())
        enqueueTask.cancel()
        await enqueueTask.value

        #expect(await uploader.attemptCount() == 1)
        #expect(await store.current().count == 1)
    }

    @Test("drain removes persisted request on successful upload")
    func snapshotPusher_drainRemovesPersistedRequestOnSuccess() async throws {
        let uploader = MockSnapshotUploader()
        let persisted = PersistedLocationUploadRequest(
            source: .manualRefresh,
            reason: .locationResolved,
            forceUpload: false,
            installationId: "install-abc-123",
            requestedAt: Date(timeIntervalSince1970: 10_000),
            isSubscribed: true,
            authorizationState: "always",
            apnsToken: "",
            operation: .locationSnapshot(context: PersistedLocationContext(makeContext()))
        )
        let store = InMemoryUploadQueueStore(seed: [persisted])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.drainPendingUploads()
        #expect(await uploader.uploadedPayloads().count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("bounded drain reports completion after uploading durable work")
    func snapshotPusher_boundedDrainReportsCompletionAfterSuccess() async {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore(seed: [
            persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        ])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        let outcome = await pusher.drainPendingUploads(
            using: quotaBudget(1)
        )

        #expect(outcome == .drained)
        #expect(await uploader.uploadedPayloads().count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("bounded drain preserves and later drains quota remainder")
    func snapshotPusher_boundedDrainPreservesQuotaRemainder() async {
        let uploader = MockPreferenceUploader()
        let first = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000), preferenceOnly: true)
        let second = persistedUploadRequest(
            requestedAt: Date(timeIntervalSince1970: 10_001),
            isSubscribed: false, preferenceOnly: true
        )
        let third = persistedUploadRequest(
            requestedAt: Date(timeIntervalSince1970: 10_002),
            forceUpload: true, preferenceOnly: true
        )
        let store = InMemoryUploadQueueStore(seed: [first, second, third])
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        let firstOutcome = await pusher.drainPendingUploads(
            using: quotaBudget(2)
        )

        #expect(firstOutcome == .remaining)
        #expect(await uploader.uploadedPayloads().count == 2)
        #expect(await store.current() == [third])

        let secondOutcome = await pusher.drainPendingUploads(
            using: quotaBudget(1)
        )

        #expect(secondOutcome == .drained)
        #expect(await uploader.uploadedPayloads().count == 3)
        #expect(await store.current().isEmpty)
    }

    @Test("expired bounded drain starts no upload and reports durable remainder")
    func snapshotPusher_expiredBoundedDrainPreservesPendingRequest() async {
        let uploader = MockSnapshotUploader()
        let pending = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        let store = InMemoryUploadQueueStore(seed: [pending])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        let outcome = await pusher.drainPendingUploads(
            using: .init(uploadQuota: 1, deadline: .now.advanced(by: .seconds(-1)))
        )

        #expect(outcome == .remaining)
        #expect(await uploader.uploadedPayloads().isEmpty)
        #expect(await store.current() == [pending])
    }

    @Test("bounded drain permits work without APNs")
    func snapshotPusher_boundedDrainMissingTokenReportsRemaining() async {
        let uploader = MockSnapshotUploader()
        let pending = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        let store = InMemoryUploadQueueStore(seed: [pending])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { " " },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            mesoNotificationEnabledProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            osVersionProvider: { "test-os" },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        let outcome = await pusher.drainPendingUploads(
            using: .init(uploadQuota: 1, deadline: .now.advanced(by: .seconds(10)))
        )

        #expect(outcome == .drained)
        #expect(await uploader.uploadedPayloads().map(\.osVersion) == ["test-os"])
        #expect(await store.current().isEmpty)
    }

    @Test("bounded drain retains retry exhaustion and reports remaining")
    func snapshotPusher_boundedDrainRetryExhaustionReportsRemaining() async {
        struct AlwaysFailingUploader: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }
        let pending = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        let store = InMemoryUploadQueueStore(seed: [pending])
        let pusher = LocationSnapshotPusher(
            locationUploader: AlwaysFailingUploader(),
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0, 0],
            queueStore: store
        )

        let outcome = await pusher.drainPendingUploads(
            using: .init(uploadQuota: 1, deadline: .now.advanced(by: .seconds(10)))
        )

        #expect(outcome == .remaining)
        #expect(await store.current() == [pending])
    }

    @Test("bounded drain stops at its deadline during retry backoff")
    func snapshotPusher_boundedDrainDeadlineDuringBackoffPreservesPendingRequest() async {
        struct AlwaysFailingUploader: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                throw LocationPushError.invalidResponseStatus(503)
            }
        }
        let pending = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        let store = InMemoryUploadQueueStore(seed: [pending])
        let pusher = LocationSnapshotPusher(
            locationUploader: AlwaysFailingUploader(),
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0, 5],
            queueStore: store
        )

        let outcome = await pusher.drainPendingUploads(
            using: .init(uploadQuota: 1, deadline: .now.advanced(by: .milliseconds(100)))
        )

        #expect(outcome == .remaining)
        #expect(await store.current() == [pending])
    }

    @Test("bounded drain cancellation preserves current and unattempted pending work")
    func snapshotPusher_boundedDrainCancellationPreservesPendingRequests() async throws {
        let uploader = BackoffCancellingUploader()
        let first = persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        let second = persistedUploadRequest(
            requestedAt: Date(timeIntervalSince1970: 10_001),
            isSubscribed: false
        )
        let store = InMemoryUploadQueueStore(seed: [first, second])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0, 30],
            queueStore: store
        )

        let drainTask = Task {
            defer { uploader.firstAttempt.finish() }
            return await pusher.drainPendingUploads(using: quotaBudget(2))
        }
        defer { drainTask.cancel() }
        try #require(await uploader.firstAttempt.wait(), "Drain completed before its first location upload")
        drainTask.cancel()
        let outcome = await drainTask.value

        #expect(outcome == .remaining)
        #expect(await uploader.attemptCount() == 1)
        #expect(await store.current() == [first, second])
    }

    @Test("persisted queued upload encodes the current operation shape and round trips")
    func persistedQueuedUpload_currentPayloadRoundTrips() throws {
        let persisted = PersistedLocationUploadRequest(
            source: .manualRefresh,
            reason: .locationResolved,
            forceUpload: false,
            installationId: "install-abc-123",
            requestedAt: Date(timeIntervalSince1970: 1_780_358_400),
            isSubscribed: true,
            authorizationState: "always",
            apnsToken: "apns-token-123",
            operation: .locationSnapshot(context: PersistedLocationContext(makeContext()))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(persisted)

        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == [
            "source",
            "reason",
            "forceUpload",
            "installationId",
            "requestedAt",
            "isSubscribed",
            "authorizationState",
            "apnsToken",
            "operation"
        ])
        let operation = try #require(json["operation"] as? [String: Any])
        #expect(operation["kind"] as? String == "locationSnapshot")
        #expect(operation["context"] is [String: Any])
        #expect(json["context"] == nil)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(PersistedLocationUploadRequest.self, from: data) == persisted)
    }

    @Test("legacy queued upload payloads decode without a persisted operation key")
    func persistedQueuedUpload_legacyPayloadsDecodeWithoutOperationKey() throws {
        let json = #"""
        [
          {
            "source": "manualRefresh",
            "reason": "locationResolved",
            "forceUpload": false,
            "installationId": "install-abc-123",
            "requestedAt": "2026-06-02T00:00:00Z",
            "isSubscribed": true,
            "authorizationState": "always",
            "apnsToken": "apns-token-123",
            "context": {
              "capturedAt": "2026-06-02T00:00:00Z",
              "horizontalAccuracyMeters": 42,
              "h3Cell": \#(sampleH3Cell),
              "county": "OKC109",
              "fireZone": "OKZ025",
              "forecastZone": "OKZ055",
              "countyLabel": "Oklahoma County",
              "fireZoneLabel": "Central Oklahoma"
            }
          },
          {
            "source": "settingsPreference",
            "reason": "preferenceChanged",
            "forceUpload": true,
            "installationId": "install-abc-123",
            "requestedAt": "2026-06-02T00:00:00Z",
            "isSubscribed": false,
            "authorizationState": "whenInUse",
            "apnsToken": "apns-token-123"
          }
        ]
        """#

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let requests = try decoder.decode([PersistedLocationUploadRequest].self, from: Data(json.utf8))

        let snapshotRequest = try #require(requests.first)
        switch snapshotRequest.operation {
        case .locationSnapshot(let context):
            #expect(context.capturedAt == Date(timeIntervalSince1970: 1_780_358_400))
            #expect(context.horizontalAccuracyMeters == 42)
            #expect(context.h3Cell == sampleH3Cell)
            #expect(context.county == "OKC109")
            #expect(context.fireZone == "OKZ025")
            #expect(context.forecastZone == "OKZ055")
            #expect(context.countyLabel == "Oklahoma County")
            #expect(context.fireZoneLabel == "Central Oklahoma")
        case .preferenceSync:
            Issue.record("Expected legacy snapshot payload to decode as a location snapshot")
        }

        let preferenceRequest = try #require(requests.last)
        switch preferenceRequest.operation {
        case .preferenceSync:
            #expect(preferenceRequest.source == .settingsPreference)
            #expect(preferenceRequest.reason == .preferenceChanged)
            #expect(preferenceRequest.forceUpload == true)
        case .locationSnapshot:
            Issue.record("Expected legacy preference payload to decode as a preference sync")
        }
    }

    @Test("snapshot pusher skips upload when location-to-signal is disabled")
    func snapshotPusher_skipsUploadWhenLocationSharingDisabled() async {
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        let context = makeContext(
            timestamp: Date(timeIntervalSince1970: 1_234_567),
            placemark: "OKC, OK",
            h3Cell: sampleH3Cell
        )

        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.isEmpty)
    }

    @Test("forced snapshot cannot bypass revoked location sharing")
    func snapshotPusher_forceUploadWhenLocationSharingDisabled() async throws {
        let uploader = MockSnapshotUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        let context = makeContext(
            timestamp: Date(timeIntervalSince1970: 1_234_567),
            placemark: "OKC, OK",
            h3Cell: sampleH3Cell
        )

        await pusher.enqueue(context, source: .settingsPreference, reason: .preferenceChanged, forceUpload: true)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.isEmpty)
    }

    @Test("snapshot pusher syncs consent while location sharing is disabled")
    func snapshotPusher_skipsNonForcedPreferenceSyncWhenLocationSharingDisabled() async throws {
        let locationUploader = MockSnapshotUploader()
        let preferenceUploader = MockPreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: locationUploader,
            preferenceUploader: preferenceUploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            locationUploadEnabledProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: false,
            detail: "notification"
        )

        #expect(await locationUploader.uploadedPayloads().isEmpty)
        #expect(await preferenceUploader.uploadedPayloads().count == 1)
    }

    @Test("snapshot pusher dedupes identical non-forced uploads inside the dedupe window")
    func snapshotPusher_dedupesIdenticalNonForcedUploads() async throws {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let clock = ClockBox(Date(timeIntervalSince1970: 10_000))
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )
        let context = makeContext()

        await pusher.enqueue(context, source: .foregroundPrime, reason: .locationResolved)
        await pusher.enqueue(context, source: .foregroundLocationChange, reason: .locationChanged)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("snapshot pusher coalesces identical upload while first matching upload is in flight")
    func snapshotPusher_coalescesInFlightIdenticalUpload() async throws {
        let uploader = GateableSnapshotUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )
        let context = makeContext()

        let firstTask = Task {
            await pusher.enqueue(context, source: .foregroundPrime, reason: .locationResolved)
        }
        await uploader.waitForFirstAttempt()
        await pusher.enqueue(context, source: .foregroundLocationChange, reason: .locationChanged)
        await uploader.unblock()
        await firstTask.value

        #expect(await uploader.attemptCount() == 1)
    }

    @Test("bounded upload drain preserves work queued while it is processing")
    func snapshotPusher_boundedDrainPreservesQueuedWork() async throws {
        let uploader = GateableSnapshotUploader()
        let store = InMemoryUploadQueueStore(seed: [
            persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        ])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            osVersionProvider: { "test-os" },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        let secondContext = makeContext(timestamp: Date(timeIntervalSince1970: 1_234_568),
                                        h3Cell: sampleH3Cell + 1)
        let drainTask = Task {
            let outcome = await pusher.drainPendingUploads(
                using: PendingLocationUploadDrainBudget(
                    uploadQuota: 1,
                    deadline: ContinuousClock().now.advanced(by: .seconds(5))
                )
            )
            await uploader.finishFirstAttemptWait()
            return outcome
        }

        await uploader.waitForFirstAttempt()
        try #require(await uploader.attemptCount() == 1)
        await pusher.enqueue(secondContext, source: .foregroundLocationChange, reason: .locationChanged)
        await uploader.unblock()

        #expect(await drainTask.value == .remaining)
        #expect(await uploader.waitForAttemptCount(atLeast: 2))
        #expect(await store.waitForEmpty())
    }

    @Test("bounded upload drain defers to an active ordinary processor")
    func snapshotPusher_boundedDrainDefersToActiveProcessor() async throws {
        let uploader = GateableSnapshotUploader()
        let store = InMemoryUploadQueueStore(seed: [
            persistedUploadRequest(requestedAt: Date(timeIntervalSince1970: 10_000))
        ])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        let ordinaryTask = Task {
            await pusher.enqueue(makeContext(), source: .manualRefresh, reason: .locationResolved)
        }

        await uploader.waitForFirstAttempt()
        let outcome = await pusher.drainPendingUploads(
            using: PendingLocationUploadDrainBudget(
                uploadQuota: 1,
                deadline: ContinuousClock().now.advanced(by: .seconds(5))
            )
        )
        #expect(outcome == .remaining)

        await uploader.unblock()
        await ordinaryTask.value
        #expect(await uploader.attemptCount() == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("pending queue coalesces duplicate semantic keys deterministically")
    func snapshotPusher_pendingQueueCoalescesDuplicates() async throws {
        let uploader = OfflineSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        let context = makeContext()

        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)

        #expect(await store.current().count == 1)
    }

    @Test("persisted empty-token request coalesces with same semantic request after APNs token becomes available")
    func snapshotPusher_coalescesPersistedRequestAcrossApnsTokenTransition() async throws {
        let uploader = MockSnapshotUploader()
        let context = makeContext()
        let persisted = PersistedLocationUploadRequest(
            source: .manualRefresh,
            reason: .locationResolved,
            forceUpload: false,
            installationId: "install-abc-123",
            requestedAt: Date(timeIntervalSince1970: 10_000),
            isSubscribed: true,
            authorizationState: "always",
            apnsToken: "",
            operation: .locationSnapshot(context: PersistedLocationContext(context))
        )
        let store = InMemoryUploadQueueStore(seed: [persisted])
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )

        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        await pusher.drainPendingUploads()

        #expect(await uploader.uploadedPayloads().count == 1)
        #expect(await store.current().isEmpty)
    }

    @Test("pending location queue supersedes obsolete geographic keys")
    func snapshotPusher_pendingQueueSupersedesGeography() async throws {
        let uploader = OfflineSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "" },
            installationIdProvider: { "install-abc-123" },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: store
        )
        let first = makeContext(
            h3Cell: sampleH3Cell,
            grid: makeGridSnapshot(countyCode: "OKC109", fireZone: "OKZ025")
        )
        let second = makeContext(
            timestamp: Date(timeIntervalSince1970: 1_234_568),
            h3Cell: sampleH3Cell + 1,
            grid: makeGridSnapshot(countyCode: "OKC017", fireZone: "OKZ030")
        )

        await pusher.enqueue(first, source: .manualRefresh, reason: .locationResolved)
        await pusher.enqueue(second, source: .manualRefresh, reason: .locationResolved)

        #expect(await store.current().count == 1)
    }

    @Test("snapshot pusher does not dedupe when location scope changes")
    func snapshotPusher_doesNotDedupeScopeChanges() async throws {
        let uploader = MockSnapshotUploader()
        let store = InMemoryUploadQueueStore()
        let clock = ClockBox(Date(timeIntervalSince1970: 12_000))
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: store
        )

        let first = makeContext(
            h3Cell: sampleH3Cell,
            grid: makeGridSnapshot(
                countyCode: "OKC109",
                fireZone: "OKZ025"
            )
        )
        let second = makeContext(
            timestamp: Date(timeIntervalSince1970: 1_234_568),
            h3Cell: sampleH3Cell + 1,
            grid: makeGridSnapshot(
                countyCode: "OKC017",
                fireZone: "OKZ030"
            )
        )

        await pusher.enqueue(first, source: .foregroundPrime, reason: .locationResolved)
        await pusher.enqueue(second, source: .foregroundLocationChange, reason: .locationChanged)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 2)
        #expect(await store.current().isEmpty)
    }

    @Test("snapshot pusher does not dedupe preference state changes")
    func snapshotPusher_doesNotDedupePreferenceStateChanges() async throws {
        let uploader = MockPreferenceUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 13_000))
        let subscribed = BoolBox(true)
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { subscribed.value() },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        subscribed.set(false)
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 2)
        #expect(payloads.map(\.isSubscribed) == [true, false])
    }

    @Test("preference sync coalesces identical upload while first matching upload is in flight")
    func preferenceSync_coalescesInFlightIdenticalUpload() async throws {
        let uploader = GateablePreferenceUploader()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        let firstTask = Task {
            await pusher.enqueuePreferenceSync(
                source: .settingsPreference,
                requestReason: .preferenceChanged,
                forceUpload: true,
                detail: "notification"
            )
            uploader.firstAttempt.finish()
        }
        let started = await uploader.firstAttempt.wait()
        if !started { await uploader.unblock() }
        try #require(started)
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        await uploader.unblock()
        await firstTask.value

        #expect(await uploader.attemptCount() == 1)
    }

    @Test("snapshot pusher dedupes identical forced uploads inside the dedupe window")
    func snapshotPusher_dedupesIdenticalForcedUploads() async throws {
        let uploader = MockSnapshotUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 14_000))
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { false },
            authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: InMemoryUploadQueueStore()
        )
        let context = makeContext()

        await pusher.enqueue(context, source: .settingsPreference, reason: .preferenceChanged, forceUpload: true)
        await pusher.enqueue(context, source: .settingsPreference, reason: .preferenceChanged, forceUpload: true)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 1)
    }

    @Test("preference sync dedupes identical successful uploads inside the dedupe window")
    func preferenceSync_dedupesIdenticalSuccessfulUploads() async throws {
        let uploader = MockPreferenceUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 24_000))
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: uploader,
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )
        await pusher.enqueuePreferenceSync(
            source: .settingsPreference,
            requestReason: .preferenceChanged,
            forceUpload: true,
            detail: "notification"
        )

        #expect(await uploader.uploadedPayloads().count == 1)
    }

    @Test("snapshot pusher allows identical upload after dedupe window elapses")
    func snapshotPusher_allowsUploadAfterDedupeWindow() async throws {
        let uploader = MockSnapshotUploader()
        let clock = ClockBox(Date(timeIntervalSince1970: 15_000))
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            nowProvider: { clock.now() },
            retryDelaysSeconds: [0],
            dedupeWindowSeconds: 15,
            queueStore: InMemoryUploadQueueStore()
        )
        let context = makeContext()

        await pusher.enqueue(context, source: .foregroundPrime, reason: .locationResolved)
        clock.advance(by: 16)
        await pusher.enqueue(context, source: .foregroundLocationChange, reason: .locationChanged)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 2)
    }

    @Test("snapshot pusher retries with legacy source when server rejects explicit source")
    func snapshotPusher_retriesWithLegacySourceForCompatibility() async throws {
        let uploader = CompatibilitySnapshotUploader(failingStatus: 400)
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueue(makeContext(), source: .foregroundPrime, reason: .locationResolved)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 2)
        #expect(payloads.map(\.source) == [LocationUploadSource.foregroundPrime.rawValue, "unknown"])
    }

    @Test("snapshot pusher does not use legacy fallback for non-compat response statuses")
    func snapshotPusher_doesNotFallbackForNonCompatStatus() async throws {
        let uploader = CompatibilitySnapshotUploader(failingStatus: 409)
        let pusher = LocationSnapshotPusher(
            locationUploader: uploader,
            preferenceUploader: NoOpDevicePreferenceSyncUploader(),
            apnsTokenProvider: { "apns-token-123" },
            installationIdProvider: { "install-abc-123" },
            subscriptionStatusProvider: { true },
            authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0],
            queueStore: InMemoryUploadQueueStore()
        )

        await pusher.enqueue(makeContext(), source: .foregroundPrime, reason: .locationResolved)

        let payloads = await uploader.uploadedPayloads()
        #expect(payloads.count == 1)
        #expect(payloads.first?.source == LocationUploadSource.foregroundPrime.rawValue)
    }

    @Test("send suppresses rapid updates inside minSeconds window")
    func send_suppressesBurstingUpdates() async throws {
        let provider = LocationProvider()
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: t0, accuracy: 50))

        let t1 = t0.addingTimeInterval(1)
        await provider.send(update: makeUpdate(lat: 39.1, lon: -104.1, timestamp: t1, accuracy: 50))

        let snapshot = await provider.snapshot()
        let value = try #require(snapshot)
        #expect(value.coordinates.latitude == 39.0)
        #expect(value.coordinates.longitude == -104.0)
        #expect(value.timestamp == t0)
    }

    @Test("send accepts update after maxSilenceSeconds even without movement")
    func send_acceptsAfterMaxSilence() async throws {
        let provider = LocationProvider()
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: t0, accuracy: 50))

        let t1 = t0.addingTimeInterval(70)
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: t1, accuracy: 50))

        let snapshot = await provider.snapshot()
        let value = try #require(snapshot)
        #expect(value.timestamp == t1)
    }

    @Test("send accepts movement beyond distance threshold")
    func send_acceptsLargeMovement() async throws {
        let provider = LocationProvider()
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 0.0, lon: 0.0, timestamp: t0, accuracy: 50))

        let t1 = t0.addingTimeInterval(10)
        // ~2.2km move north, should exceed clamped threshold (<= 2000m)
        await provider.send(update: makeUpdate(lat: 0.02, lon: 0.0, timestamp: t1, accuracy: 50))

        let snapshot = await provider.snapshot()
        let value = try #require(snapshot)
        #expect(value.coordinates.latitude == 0.02)
        #expect(value.coordinates.longitude == 0.0)
        #expect(value.timestamp == t1)
    }

    @Test("updates stream yields last snapshot then subsequent accepted updates")
    func updates_streamYieldsSnapshots() async throws {
        let provider = LocationProvider()
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 40.0, lon: -105.0, timestamp: t0, accuracy: 50))

        let stream = await provider.updates()
        var iterator = stream.makeAsyncIterator()

        let first = await iterator.next()
        let firstSnap = try #require(first)
        #expect(firstSnap.coordinates.latitude == 40.0)
        #expect(firstSnap.coordinates.longitude == -105.0)

        let t1 = t0.addingTimeInterval(10)
        await provider.send(update: makeUpdate(lat: 40.02, lon: -105.0, timestamp: t1, accuracy: 50))

        let second = await iterator.next()
        let secondSnap = try #require(second)
        #expect(secondSnap.timestamp == t1)
        #expect(secondSnap.coordinates.latitude == 40.02)
    }

    @Test("ensurePlacemark updates placemark on success")
    func ensurePlacemark_updatesPlacemarkOnSuccess() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Denver, CO")))
        let coord = CLLocationCoordinate2D(latitude: 39.7392, longitude: -104.9903)

        await provider.send(update: makeUpdate(lat: coord.latitude, lon: coord.longitude, timestamp: Date(), accuracy: 50))
        let observation = try #require(await provider.snapshot())
        let snap = await provider.ensurePlacemark(for: observation, timeout: 1)
        #expect(snap.placemarkSummary == "Denver, CO")
    }

    @Test("ensurePlacemark returns last snapshot when geocoding fails")
    func ensurePlacemark_returnsLastSnapshotOnFailure() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)))
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: t0, accuracy: 50))

        let observation = try #require(await provider.snapshot())
        let snap = await provider.ensurePlacemark(for: observation, timeout: 1)
        #expect(snap.timestamp == t0)
        #expect(snap.placemarkSummary == nil)
    }

    @Test("ensurePlacemark falls back when timeout elapses")
    func ensurePlacemark_timesOutAndFallsBack() async throws {
        let provider = LocationProvider(
            geocoder: MockGeocoder(mode: .delay(seconds: 10.0, then: .success("Late City")))
        )
        let coord = CLLocationCoordinate2D(latitude: 39.0, longitude: -104.0)

        await provider.send(update: makeUpdate(lat: coord.latitude, lon: coord.longitude,
                                              timestamp: Date(), accuracy: 50))
        let observation = try #require(await provider.snapshot())
        let snap = await provider.ensurePlacemark(for: observation, timeout: 0.1)
        #expect(snap == observation)
        #expect(await provider.snapshot() == observation)
    }

    @Test("placemark requests cannot replace accepted coordinates or observation time")
    func ensurePlacemark_preservesAcceptedObservation() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)))
        let t0 = Date(timeIntervalSince1970: 1_000)
        await provider.send(update: makeUpdate(lat: 39, lon: -104, timestamp: t0, accuracy: 50))
        let original = try #require(await provider.snapshot())
        let unrelated = LocationSnapshot(coordinates: .init(latitude: 35.506, longitude: -97.762),
                                         timestamp: t0, accuracy: 50, placemarkSummary: nil, h3Cell: sampleH3Cell)
        let snap = await provider.ensurePlacemark(for: unrelated, timeout: 1)
        #expect(snap == unrelated)
        #expect(await provider.snapshot() == original)
        #expect(snap.timestamp == t0)
    }

    @Test("ensurePlacemark preserves timestamp when coordinate does not change")
    func ensurePlacemark_preservesTimestampWhenCoordinateUnchanged() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Bennett, CO")))
        let coord = CLLocationCoordinate2D(latitude: 39.7529, longitude: -104.4489)
        let t0 = Date(timeIntervalSince1970: 2_000)

        await provider.send(update: makeUpdate(lat: coord.latitude, lon: coord.longitude, timestamp: t0, accuracy: 50))

        let observation = try #require(await provider.snapshot())
        let snap = await provider.ensurePlacemark(for: observation, timeout: 1)
        #expect(snap.coordinates.latitude == coord.latitude)
        #expect(snap.coordinates.longitude == coord.longitude)
        #expect(snap.timestamp == t0)
        #expect(snap.accuracy == observation.accuracy)
        #expect(snap.h3Cell == observation.h3Cell)
        #expect(snap.placemarkSummary == "Bennett, CO")
    }

    @Test("ensurePlacemark does not rewrite an unchanged snapshot")
    func ensurePlacemark_doesNotRewriteUnchangedSnapshot() async {
        let coord = CLLocationCoordinate2D(latitude: 39.7392, longitude: -104.9903)
        let timestamp = Date()
        let snapshot = LocationSnapshot(
            coordinates: coord,
            timestamp: timestamp,
            accuracy: 25,
            placemarkSummary: "Denver, CO",
            h3Cell: sampleH3Cell
        )
        let cache = MockSnapshotCache(storedSnapshot: snapshot)
        let geocoder = CountingGeocoder()
        let provider = LocationProvider(
            geocoder: geocoder,
            hasher: MockHasher(mode: .success(sampleH3Cell)),
            snapshotCache: cache,
            nowProvider: { timestamp }
        )

        let resolved = await provider.ensurePlacemark(for: snapshot, timeout: 1)

        #expect(resolved == snapshot)
        #expect(cache.saveCount == 0)
        #expect(await geocoder.callCount() == 0)
    }

    @Test("Nearby place-name handoff settles on matching geocode completion", arguments: ["A City", "B City", "", nil as String?])
    @MainActor func sameCellPlacemarkHandoff(replacement: String?) async throws {
        let coordA = CLLocationCoordinate2D(latitude: 39.51, longitude: -104.9999)
        let coordB = CLLocationCoordinate2D(latitude: 39.51, longitude: -105.0001)
        let hasher = SwiftyH3Hasher()
        let cell = try hasher.h3Cell(for: coordA)
        let nextCell = try hasher.h3Cell(for: coordB)
        try #require(cell == nextCell)
        let timestamp = Date.now - 2
        let cached = LocationSnapshot(
            coordinates: coordA,
            timestamp: timestamp,
            accuracy: 25,
            placemarkSummary: "A City",
            h3Cell: cell
        )
        let geocoder = CoordinateGateGeocoder(initialName: "A City")
        let provider = LocationProvider(
            geocoder: geocoder,
            hasher: hasher,
            snapshotCache: MockSnapshotCache(storedSnapshot: cached)
        )

        await provider.updatePlacemarkIfNeeded(for: cached)
        await provider.send(update: makeUpdate(
            lat: coordB.latitude,
            lon: coordB.longitude,
            timestamp: timestamp.addingTimeInterval(1),
            accuracy: 25,
            forceAcceptance: true
        ))
        await geocoder.waitForFirstCall()

        let pending = await provider.snapshot()
        await geocoder.releaseFirst(with: replacement)
        let accepted = try #require(pending)
        let completed = await waitUntilLocationSnapshot {
            guard let latest = await provider.snapshot() else { return false }
            return latest.hasSameObservation(as: accepted) && latest.previousPlacemarkWhileResolving == nil
        }
        #expect(completed)
        #expect(accepted.coordinates.latitude == coordB.latitude)
        #expect(accepted.coordinates.longitude == coordB.longitude)
        #expect(accepted.placemarkSummary == nil)
        func presentation(_ observation: LocationSnapshot?, cutoff: Date?, at time: Date)
            -> HomeView.HomePresentationSnapshot {
            HomeView.presentationSnapshot(
                now: time, visibleRevision: nil, startupProjection: nil, currentContext: nil,
                pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: observation,
                historicalCutoff: cutoff
            )
        }
        let refreshing = presentation(accepted, cutoff: accepted.reassessmentCellSince, at: .now)
        #expect(refreshing.locationDisplayName == "A City")
        #expect(refreshing.isLocationNameUpdating)
        #expect(refreshing.locationSnapshot?.placemarkSummary == nil)

        let invalidated = presentation(accepted, cutoff: nil, at: .now)
        #expect(invalidated.locationDisplayName == "Current location")
        #expect(!invalidated.isLocationNameUpdating)

        let expired = presentation(
            accepted, cutoff: timestamp, at: timestamp + LocationSession.foregroundMaximumAcceptedLocationAge
        )
        #expect(expired.locationDisplayName == "Current location")
        #expect(!expired.isLocationNameUpdating)

        let resolved = try #require(await provider.snapshot())
        let settled = presentation(resolved, cutoff: timestamp, at: .now)
        #expect(settled.locationDisplayName == (replacement?.isEmpty == false ? replacement : "Current location"))
        #expect(!settled.isLocationNameUpdating)
        #expect(await geocoder.callCountValue() == 1)
    }

    @Test("Cumulative same-cell movement retires place history relative to the named point")
    func placeHistoryUsesOriginalNamedPoint() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let named = LocationSnapshot(
            coordinates: .init(latitude: 39.51, longitude: -105),
            timestamp: now - 3, accuracy: 25, placemarkSummary: "A City", h3Cell: sampleH3Cell
        )
        let geocoder = CoordinateGateGeocoder(initialName: "A City", laterName: "")
        let provider = LocationProvider(
            geocoder: geocoder, hasher: MockHasher(mode: .success(sampleH3Cell)),
            snapshotCache: MockSnapshotCache(storedSnapshot: named), nowProvider: { now }
        )
        func accept(latitude: Double, at time: Date) async {
            let result = await provider.send(update: makeUpdate(
                lat: latitude, lon: -105, timestamp: time, accuracy: 25, forceAcceptance: true
            ))
            #expect(result == .accepted)
        }

        await provider.updatePlacemarkIfNeeded(for: named)
        // Each step is about 111 m. The second is about 222 m from the named fix.
        await accept(latitude: 39.511, at: now - 2)
        await geocoder.waitForFirstCall()
        let nearby = await provider.snapshot()
        #expect(nearby?.previousPlacemarkWhileResolving?.observedAt == named.timestamp)
        func acceptedEvent(latitude: Double, at time: Date) async -> LocationSnapshot? {
            let updates = await provider.updates()
            await accept(latitude: latitude, at: time)
            return await updates.first { $0.timestamp == time }
        }

        // Read the first publication before geocoding can erase any invalid history.
        let outside = await acceptedEvent(latitude: 39.512, at: now - 1)
        #expect(outside?.placemarkSummary == nil)
        #expect(outside?.previousPlacemarkWhileResolving == nil)
        let returned = await acceptedEvent(latitude: 39.511, at: now)
        await geocoder.releaseFirst(with: "Old City")
        #expect(returned?.timestamp == now)
        #expect(returned?.placemarkSummary == nil)
        #expect(returned?.previousPlacemarkWhileResolving == nil)
    }

    @Test("Exact-coordinate reuse cannot restamp nearby historical name provenance",
          arguments: [false, true], [299.0, 301.0])
    @MainActor func exactPointReuseDoesNotRenewNameHistory(provesCachedName: Bool, sourceAge: TimeInterval) async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let named = LocationSnapshot(
            coordinates: .init(latitude: 39.51, longitude: -105), timestamp: now - sourceAge,
            accuracy: 25, placemarkSummary: "A City", h3Cell: sampleH3Cell
        )
        let geocoder = CoordinateGateGeocoder(initialName: provesCachedName ? "A City" : nil)
        let provider = LocationProvider(
            geocoder: geocoder, hasher: MockHasher(mode: .success(sampleH3Cell)),
            snapshotCache: MockSnapshotCache(storedSnapshot: named), nowProvider: { now }
        )
        if provesCachedName { await provider.updatePlacemarkIfNeeded(for: named) }
        await provider.send(update: makeUpdate(
            lat: 39.51, lon: -105, timestamp: now - 1, accuracy: 25, forceAcceptance: true
        ))
        #expect(await provider.snapshot()?.placemarkSummary == "A City")
        await provider.send(update: makeUpdate(
            lat: 39.5101, lon: -105, timestamp: now, accuracy: 25, forceAcceptance: true
        ))
        await geocoder.waitForFirstCall()
        let pending = await provider.snapshot()
        await geocoder.releaseFirst()
        #expect(pending?.previousPlacemarkWhileResolving?.observedAt == (provesCachedName ? named.timestamp : nil))
        func presentation(now: Date, cutoff: Date) -> HomeView.HomePresentationSnapshot {
            HomeView.presentationSnapshot(
                now: now, visibleRevision: nil, startupProjection: nil, currentContext: nil,
                pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: pending,
                historicalCutoff: cutoff
            )
        }
        let eligible = provesCachedName && sourceAge < LocationSession.foregroundMaximumAcceptedLocationAge
        let pendingName = presentation(now: now, cutoff: named.timestamp)
        #expect(pendingName.locationDisplayName == (eligible ? "A City" : "Current location"))
        #expect(pendingName.isLocationNameUpdating == eligible)
        let expiration = named.timestamp + LocationSession.foregroundMaximumAcceptedLocationAge
        let expired = presentation(now: max(now, expiration), cutoff: named.timestamp)
        #expect(expired.locationDisplayName == "Current location")
        #expect(!expired.isLocationNameUpdating)
        let invalidated = presentation(now: now, cutoff: now - 1)
        #expect(invalidated.locationDisplayName == "Current location")
        #expect(!invalidated.isLocationNameUpdating)
    }

    @Test("updatePlacemarkIfNeeded updates snapshot when summary changes")
    func updatePlacemark_updatesWhenSummaryChanges() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Boulder, CO")))
        let stream = await provider.updates()
        var iterator = stream.makeAsyncIterator()

        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 40.0, lon: -105.0, timestamp: t0, accuracy: 50))

        let first = await iterator.next()
        let firstSnap = try #require(first)
        #expect(firstSnap.placemarkSummary == nil)

        let second = await iterator.next()
        let secondSnap = try #require(second)
        #expect(secondSnap.placemarkSummary == "Boulder, CO")
    }

    @Test("updatePlacemarkIfNeeded does not change summary when it matches")
    func updatePlacemark_noChangeWhenSameSummary() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .success("Denver, CO")))
        let coord = CLLocationCoordinate2D(latitude: 39.7392, longitude: -104.9903)
        await provider.send(update: makeUpdate(lat: coord.latitude, lon: coord.longitude,
                                              timestamp: Date(timeIntervalSince1970: 2_000), accuracy: 50))
        let observation = try #require(await provider.snapshot())
        let seeded = await provider.ensurePlacemark(for: observation, timeout: 1)

        let stream = await provider.updates()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()

        // Force acceptance via maxSilenceSeconds by advancing time past 60s.
        let t1 = seeded.timestamp.addingTimeInterval(70)
        await provider.send(update: makeUpdate(lat: 39.7392, lon: -104.9903, timestamp: t1, accuracy: 50))

        let next = await iterator.next()
        let snap = try #require(next)
        #expect(snap.placemarkSummary == "Denver, CO")

        let afterReady = await waitUntilLocationSnapshot(timeout: .seconds(1)) {
            if let snapshot = await provider.snapshot() {
                snapshot.placemarkSummary == "Denver, CO"
            } else {
                false
            }
        }
        #expect(afterReady == true)
        let after = await provider.snapshot()
        #expect(after?.placemarkSummary == "Denver, CO")
    }

    @Test("updatePlacemarkIfNeeded ignores geocoding failures")
    func updatePlacemark_handlesFailure() async throws {
        let provider = LocationProvider(geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)))
        let t0 = Date().addingTimeInterval(-120)
        await provider.send(update: makeUpdate(lat: 40.0, lon: -105.0, timestamp: t0, accuracy: 50))

        let snapshotReady = await waitUntilLocationSnapshot(timeout: .seconds(1)) {
            if let snapshot = await provider.snapshot() {
                snapshot.placemarkSummary == nil
            } else {
                false
            }
        }
        #expect(snapshotReady == true)
        let snap = await provider.snapshot()
        #expect(snap?.placemarkSummary == nil)
    }

    @Test("newer forced same-cell evidence refreshes the observation")
    func send_skipsRedundantForcedUpdate() async throws {
        let provider = LocationProvider(
            geocoder: MockGeocoder(mode: .failure(GeocodeError.noResults)),
            hasher: MockHasher(mode: .success(sampleH3Cell))
        )
        let t0 = Date(timeIntervalSince1970: 4_000)
        let t1 = t0.addingTimeInterval(1)

        await provider.send(update: makeUpdate(lat: 39.7392, lon: -104.9903, timestamp: t0, accuracy: 25))
        let first = try #require(await provider.snapshot())

        await provider.send(
            update: makeUpdate(
                lat: 39.73925,
                lon: -104.99025,
                timestamp: t1,
                accuracy: 20,
                forceAcceptance: true
            )
        )

        let final = try #require(await provider.snapshot())
        #expect(final.timestamp == t1)
        #expect(final.h3Cell == first.h3Cell)
        #expect(final.accuracy == 20)
    }

    @Test("completed background enrichment preserves cached display on empty response or failure",
          arguments: ["", "   ", "failure"])
    func backgroundEnrichment_preservesCachedDisplay(response: String) async throws {
        let original = LocationSnapshot(coordinates: .init(latitude: 39, longitude: -104),
                                        timestamp: Date(), accuracy: 25,
                                        placemarkSummary: "Cached City", h3Cell: sampleH3Cell)
        let cache = MockSnapshotCache(storedSnapshot: original)
        let geocoder = RacingGeocoder()
        let provider = LocationProvider(geocoder: geocoder, hasher: MockHasher(mode: .success(sampleH3Cell)),
                                        snapshotCache: cache)
        let enrichment = Task { await provider.updatePlacemarkIfNeeded(for: original) }
        await geocoder.waitForStart()
        await geocoder.resolveFirst(with: response, fails: response == "failure")
        await enrichment.value
        #expect(await provider.snapshot() == original)
        #expect(cache.storedSnapshot == original)
        #expect(cache.saveCount == 0)
    }

    @Test("late geocode completion does not regress snapshot recency")
    func lateGeocodeCompletion_doesNotRegressSnapshotRecency() async throws {
        let geocoder = RacingGeocoder()
        let t0 = Date().addingTimeInterval(-120)
        let t1 = t0.addingTimeInterval(70)
        let original = LocationSnapshot(coordinates: .init(latitude: 39, longitude: -104),
                                        timestamp: t0, accuracy: 50, placemarkSummary: nil, h3Cell: sampleH3Cell)
        let cache = MockSnapshotCache(storedSnapshot: original)
        let provider = LocationProvider(geocoder: geocoder, hasher: MockHasher(mode: .success(sampleH3Cell)),
                                        snapshotCache: cache)
        let enrichment = Task { await provider.updatePlacemarkIfNeeded(for: original) }
        await geocoder.waitForStart()

        await provider.send(update: makeUpdate(lat: 39.0, lon: -104.0, timestamp: t1, accuracy: 50))

        let afterSecondReady = await waitUntilLocationSnapshot(timeout: .seconds(1)) {
            if let snapshot = await provider.snapshot() {
                snapshot.timestamp == t1 && snapshot.placemarkSummary == "Latest City"
            } else {
                false
            }
        }
        #expect(afterSecondReady == true)

        let afterSecond = try #require(await provider.snapshot())
        #expect(afterSecond.timestamp == t1)
        #expect(afterSecond.placemarkSummary == "Latest City")

        await geocoder.resolveFirst(with: "Old City")

        await enrichment.value

        let final = try #require(await provider.snapshot())
        #expect(final.timestamp == t1)
        #expect(final.placemarkSummary == "Latest City")
        #expect(cache.storedSnapshot == final)
    }
}

private func waitUntilLocationSnapshot(
    timeout: Duration = .seconds(1),
    interval: Duration = .milliseconds(10),
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}

extension LocationProviderTests {
    @Test("only accepted V3/V4 presence establishes exact-capture and complete cadence baselines",
          arguments: ["accepted", "ignored", "stale"], [false, true])
    func presenceAcknowledgment(status: String, v4: Bool) async throws {
        let http = ConsentHTTP()
        await http.presenceResponse(status)
        let consent = isolatedConsentStore()
        let enrollment = enrolledTestCoordinator()
        let base = URL(string: "https://arcus.example.com")!
        let pending = InMemoryUploadQueueStore()
        let pusher = LocationSnapshotPusher(
            locationUploader: HTTPLocationSnapshotUploader(baseURL: base, http: http, enrollment: enrollment,
                consent: consent, protocolVersion: v4 ? .geographyInvalidatingV4 : .legacyV3),
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: base, http: http, enrollment: enrollment, consent: consent),
            apnsTokenProvider: { "" }, installationIdProvider: { "f0465f55-f0a2-48a0-aac0-6a5c48a95891" },
            subscriptionStatusProvider: { true }, mesoNotificationEnabledProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], dedupeWindowSeconds: 60, queueStore: pending
        )
        let capturedAt = Date.now.addingTimeInterval(-10)
        let context = makeContext(timestamp: capturedAt)
        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        #expect(await pending.current().isEmpty)
        await pusher.enqueue(context, source: .manualRefresh, reason: .locationResolved)
        #expect(await pending.current().isEmpty)
        await pusher.enqueue(makeContext(timestamp: capturedAt + 1), source: .manualRefresh, reason: .locationResolved)
        let presence = await http.recorded().filter { $0.path == (v4 ? "/v4" : "/v3") + "/devices/location-snapshots" }
        #expect(presence.count == (status == "accepted" ? 1 : 3))
        #expect(await pending.current().isEmpty)
    }
}

extension LocationProviderTests {
    @MainActor
    @Test("captured settings intents preserve rapid reversal despite inverted transport callbacks",
          arguments: [true, false])
    func orderedNotificationIntents(finalEnabled: Bool) async throws {
        let suite = "ordered-subscription-intents-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        // Model both defaults writes completing before either async callback can sample
        // the intermediate value. Only the synchronous captures retain intent order.
        let consent = InstallationConsentStore(suiteName: suite, settings: {
            .init(isSubscribed: finalEnabled, mesoNotificationsEnabled: true,
                  locationSharingEnabled: true, locationAuthorization: .always)
        }, markerExists: { false }, createMarker: {}, accuracy: { .fullAccuracy }, now: { .distantPast })
        #expect(try await consent.current(installationId: id).revision == 1)
        let http = ConsentHTTP()
        let pusher = LocationSnapshotPusher(
            locationUploader: MockSnapshotUploader(),
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: URL(string: "https://arcus.example.com")!,
                http: http, enrollment: enrolledTestCoordinator(), consent: consent),
            apnsTokenProvider: { "" }, installationIdProvider: { id },
            subscriptionStatusProvider: { finalEnabled }, mesoNotificationEnabledProvider: { true },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { .fullAccuracy },
            retryDelaysSeconds: [0], queueStore: InMemoryUploadQueueStore()
        )
        let provider = LocationProvider(snapshotCache: NoOpLocationSnapshotCache())
        let session = LocationSession(locationClient: makeLocationClient(provider: provider),
            locationManager: LocationManager(onUpdate: { _ in .accepted }), locationContextResolver: UnavailableContextResolver(),
            locationUploadCoordinator: pusher)
        let older = session.captureNotificationPreferenceChange(enabled: !finalEnabled)
        let newer = session.captureNotificationPreferenceChange(enabled: finalEnabled)
        await session.syncNotificationPreference(after: newer)
        await session.syncNotificationPreference(after: older)
        let current = try await consent.current(installationId: id)
        #expect(current.revision == 3)
        #expect(current.consent.isSubscribed == finalEnabled)
        let sent = try await http.recorded().map { try JSONDecoder().decode(DevicePreferencesV3Payload.self, from: $0.body!) }
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { $0.consentRevision == 3 && $0.consent.isSubscribed == finalEnabled })
    }
}

extension LocationProviderTests {
    @Test("v3 consent conflict preserves queued work and blocks ordinary/budgeted replay across reopen",
          arguments: [false, true])
    func consentConflictBlocksAutomaticReplay(bounded: Bool) async throws {
        let suite = "consent-conflict-queue-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let id = "f0465f55-f0a2-48a0-aac0-6a5c48a95891"
        let http = ConsentHTTP()
        await http.reject(409)
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        func reopened() -> LocationSnapshotPusher {
            let consent = isolatedConsentStore(suiteName: suite)
            let base = URL(string: "https://arcus.example.com")!
            let enrollment = enrolledTestCoordinator()
            return LocationSnapshotPusher(
                locationUploader: HTTPLocationSnapshotUploader(baseURL: base, http: http, enrollment: enrollment, consent: consent),
                preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: base, http: http, enrollment: enrollment, consent: consent),
                apnsTokenProvider: { "" }, installationIdProvider: { id },
                subscriptionStatusProvider: { true }, mesoNotificationEnabledProvider: { true },
                locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedWhenInUse }, accuracyAuthorizationProvider: { .fullAccuracy },
                retryDelaysSeconds: [0, 0, 0], queueStore: queue
            )
        }
        let pusher = reopened()
        await pusher.enqueuePreferenceSync(source: .settingsPreference, requestReason: .preferenceChanged,
                                           forceUpload: true, detail: "initial-consent")
        let original = await queue.loadPendingRequests()
        #expect(original.count == 1)
        for coordinator in [pusher, reopened()] {
            if bounded {
                let outcome = await coordinator.drainPendingUploads(using: .init(uploadQuota: 3, deadline: .now.advanced(by: .seconds(5))))
                #expect(outcome == .remaining)
            } else {
                await coordinator.drainPendingUploads()
            }
            #expect(await queue.loadPendingRequests() == original)
        }
        #expect(await http.recorded().map(\.path) == ["/v3/devices/preferences"])
    }
}
