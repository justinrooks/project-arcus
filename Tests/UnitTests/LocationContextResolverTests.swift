import Foundation
import CoreLocation
import UIKit
import Testing
import Synchronization
import ArcusCore
@testable import SkyAware

@Suite("LocationContextResolver", .serialized)
struct LocationContextResolverTests {
    private let sampleH3Cell: Int64 = 0x882681b485fffff

    private enum TestError: Error, Sendable {
        case geocodeFailed
    }

    private actor AuthorizationState {
        private var status: CLAuthorizationStatus

        init(status: CLAuthorizationStatus) {
            self.status = status
        }

        func current() -> CLAuthorizationStatus {
            status
        }

        func set(_ status: CLAuthorizationStatus) {
            self.status = status
        }
    }

    private actor AuthorizationRequestState {
        private var requested = false

        func markRequested() {
            requested = true
        }

        func wasRequested() -> Bool {
            requested
        }
    }

    private struct TestGeocoder: LocationGeocoding {
        let result: Result<String, TestError>

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            switch result {
            case .success(let summary):
                return summary
            case .failure(let error):
                throw error
            }
        }
    }

    private actor MovementGeocoder: LocationGeocoding {
        private var continuation: CheckedContinuation<String, any Error>?
        private let start = AsyncStream<Void>.makeStream()
        private var completion: Result<String, TestError>?

        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String {
            if coord.latitude != 35.2226 { return "New City" }
            if let completion { return try completion.get() }
            return try await withCheckedThrowingContinuation {
                continuation = $0
                start.continuation.yield(())
            }
        }

        var isSuspended: Bool { continuation != nil }

        func waitForStart() async -> Bool {
            for await _ in start.stream { return true }
            return false
        }

        func finishStartWait() { start.continuation.finish() }

        func finish(fails: Bool) {
            completion = fails ? .failure(.geocodeFailed) : .success("Norman, OK")
            if fails { continuation?.resume(throwing: TestError.geocodeFailed) }
            else { continuation?.resume(returning: "Norman, OK") }
            continuation = nil
        }
    }

    private struct TestHasher: LocationHashing {
        let h3Cell: Int64?

        func h3Cell(for coord: CLLocationCoordinate2D) throws -> Int64 {
            guard let h3Cell else {
                throw TestError.geocodeFailed
            }
            return h3Cell
        }
    }

    private func waitUntil(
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

    private actor RefreshRequestTracker {
        private var count = 0

        func record() {
            count += 1
        }

        func value() -> Int {
            count
        }
    }

    private final class MockSnapshotCache: @unchecked Sendable, LocationSnapshotCaching {
        private(set) var storedSnapshot: LocationSnapshot?

        init(storedSnapshot: LocationSnapshot? = nil) {
            self.storedSnapshot = storedSnapshot
        }

        func load() -> LocationSnapshot? {
            storedSnapshot
        }

        func save(_ snapshot: LocationSnapshot) {
            storedSnapshot = snapshot
        }
    }

    private actor ResolverNwsClient: NwsClient {
        let pointPayload: Data
        let countyName: String?
        let fireZoneName: String?
        var failedZones: Set<String>
        var completedZones = 0

        init(pointPayload: Data, countyName: String?, fireZoneName: String?, failedZones: Set<String> = []) {
            self.pointPayload = pointPayload
            self.countyName = countyName
            self.fireZoneName = fireZoneName
            self.failedZones = failedZones
        }

        func fetchActiveAlertsJsonData(for location: Coordinate2D) async throws -> Data {
            Data()
        }

        func setFailedZones(_ zones: Set<String>) { failedZones = zones }

        func fetchPointMetadata(for location: Coordinate2D) async throws -> Data {
            pointPayload
        }

        func fetchZoneMetadata(for zoneType: NwsZoneType, and zone: String) async throws -> Data {
            defer { completedZones += 1 }
            if failedZones.contains("slow") && zoneType == .fire {
                try await Task.sleep(for: .seconds(30))
            }
            if failedZones.contains(zone) {
                if zoneType == .county { throw TestError.geocodeFailed }
                return Data("invalid JSON".utf8)
            }
            let name = switch zoneType {
            case .county:
                countyName ?? ""
            case .fire:
                fireZoneName ?? ""
            }
            let type = switch zoneType {
            case .county:
                "county"
            case .fire:
                "fire"
            }
            return Data(
                """
                {
                  "properties": {
                    "type": "\(type)",
                    "name": "\(name)"
                  }
                }
                """.utf8
            )
        }
    }

    private actor SuspendedLabelsNwsClient: NwsClient {
        private var countyRequestStarted = false
        private var fireZoneRequestStarted = false
        private var requestsReleased = false
        private var countyContinuation: CheckedContinuation<Data, Never>?
        private var fireZoneContinuation: CheckedContinuation<Data, Never>?

        func fetchActiveAlertsJsonData(for location: Coordinate2D) async throws -> Data {
            Data()
        }

        func fetchPointMetadata(for location: Coordinate2D) async throws -> Data {
            Data()
        }

        func fetchZoneMetadata(for zoneType: NwsZoneType, and zone: String) async throws -> Data {
            if requestsReleased {
                return Self.zoneMetadata(for: zoneType)
            }

            return await withCheckedContinuation { continuation in
                switch zoneType {
                case .county:
                    countyRequestStarted = true
                    countyContinuation = continuation
                case .fire:
                    fireZoneRequestStarted = true
                    fireZoneContinuation = continuation
                }
            }
        }

        func bothZoneRequestsStarted() -> Bool {
            countyRequestStarted && fireZoneRequestStarted
        }

        func resumeRequests() {
            requestsReleased = true
            countyContinuation?.resume(returning: Self.zoneMetadata(for: .county))
            fireZoneContinuation?.resume(returning: Self.zoneMetadata(for: .fire))
            countyContinuation = nil
            fireZoneContinuation = nil
        }

        private static func zoneMetadata(for zoneType: NwsZoneType) -> Data {
            let name = switch zoneType {
            case .county: "Oklahoma"
            case .fire: "Central Oklahoma"
            }
            let type = switch zoneType {
            case .county: "county"
            case .fire: "fire"
            }
            return Data(
                """
                {
                  "properties": {
                    "type": "\(type)",
                    "name": "\(name)"
                  }
                }
                """.utf8
            )
        }
    }

    private actor StalledLabelClient: NwsClient {
        let pointPayload: Data
        private var waiters: [CheckedContinuation<Data, Never>] = []
        private(set) var starts = 0

        init(pointPayload: Data) { self.pointPayload = pointPayload }
        func fetchActiveAlertsJsonData(for location: Coordinate2D) async throws -> Data { Data() }
        func fetchPointMetadata(for location: Coordinate2D) async throws -> Data { pointPayload }
        func fetchZoneMetadata(for zoneType: NwsZoneType, and zone: String) async throws -> Data {
            starts += 1
            return await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            for waiter in waiters { waiter.resume(returning: Data("invalid".utf8)) }
            waiters.removeAll()
        }
    }

    actor PointGateClient: NwsClient {
        private let start = AsyncStream<Void>.makeStream()
        var payload: Data
        var fails = false
        var starts = 0
        var requested: [Coordinate2D] = []
        var requestModes: [HTTPExecutionMode] = []
        var waiters: [CheckedContinuation<Void, Never>] = []
        private nonisolated let cancellationCount = Mutex(0)
        var cancellations: Int { cancellationCount.withLock { $0 } }
        var blocked = true
        init(payload: Data) { self.payload = payload }
        func fetchPointMetadata(for location: Coordinate2D) async throws -> Data {
            starts += 1
            requested.append(location)
            requestModes.append(HTTPExecutionMode.current)
            let response = payload
            let shouldFail = fails
            if blocked {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { waiters.append($0); start.continuation.yield(()) }
                } onCancel: { [self] in cancellationCount.withLock { $0 += 1 } }
            } else { start.continuation.yield(()) }
            try Task.checkCancellation()
            if shouldFail { throw TestError.geocodeFailed }
            return response
        }
        func waitForStart() async {
            for await _ in start.stream { return }
        }
        func releaseActive() { waiters.removeFirst().resume() }
        func setPayload(_ data: Data, fails: Bool = false) { payload = data; self.fails = fails }
        func release() {
            blocked = false
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        func fetchZoneMetadata(for zoneType: NwsZoneType, and zone: String) async throws -> Data { Data() }
        func fetchActiveAlertsJsonData(for location: Coordinate2D) async throws -> Data { Data() }
    }

    @Test("same observation shares points work while newer captures resolve independently")
    func coalescesObservationWork() async throws {
        let client = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let provider = GridPointProvider(client: client, repo: NwsMetadataRepo())
        let point = CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395)
        let timestamp = Date()
        let first = Task { await provider.resolveGridPoint(for: point, capturedAt: timestamp) }
        await client.waitForStart()
        let second = Task { await provider.resolveGridPoint(for: point, capturedAt: timestamp) }
        #expect(await waitUntil(timeout: .seconds(10)) { await provider.coalescedRequestCount == 1 })
        await client.release()
        let grid = try #require(await first.value)
        #expect(await second.value == grid)
        #expect(grid.hasCompleteTargetingSignature)
        #expect(await client.starts == 1)
        _ = await provider.resolveGridPoint(for: point, capturedAt: timestamp.addingTimeInterval(1))
        #expect(await client.starts == 2)
    }

    enum PointsCompletionScenario: CaseIterable {
        case unchanged, newerSameRequest, newerDifferentRequest
    }

    @Test("points completion retains metadata only for an applicable fix", arguments: PointsCompletionScenario.allCases)
    func pointsCompletionUsesLatestApplicableFix(scenario: PointsCompletionScenario) async throws {
        let initialPoint = CLLocationCoordinate2D(latitude: 35.22261, longitude: -97.43951)
        let capturedAt = Date()
        let newerCapture = capturedAt.addingTimeInterval(1)
        let locations = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell),
            nowProvider: { newerCapture }
        )
        let initialAcceptance = await locations.send(update: .init(
            coordinates: initialPoint, timestamp: capturedAt, accuracy: 15
        ))
        try #require(initialAcceptance == .accepted)
        let initial = try #require(await locations.snapshot())
        let client = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let points = GridPointProvider(
            client: client, repo: NwsMetadataRepo(), observationAuthority: locations.observationAuthority
        )
        let request = Task { await points.resolveGridPoint(for: initialPoint, capturedAt: capturedAt) }
        var latest = initial
        do {
            let started = await waitUntil(timeout: .seconds(3)) { await client.starts == 1 }
            try #require(started)
            if scenario != .unchanged {
                let nextPoint = CLLocationCoordinate2D(
                    latitude: scenario == .newerSameRequest ? 35.22262 : 36, longitude: initialPoint.longitude
                )
                let acceptance = await locations.send(update: .init(
                    coordinates: nextPoint, timestamp: newerCapture, accuracy: 15, forceAcceptance: true
                ))
                try #require(acceptance == .accepted)
                latest = try #require(await locations.snapshot())
            }
        } catch {
            request.cancel()
            await client.release()
            _ = await request.value
            throw error
        }
        await client.release()

        let originalResult = try #require(await request.value)
        #expect(originalResult.latitude == initialPoint.latitude)
        let accepted = await points.acceptedGrid(for: latest)
        if scenario == .newerDifferentRequest {
            #expect(accepted == nil)
        } else {
            #expect(accepted?.latitude == latest.coordinates.latitude)
            #expect(accepted?.hasCompleteTargetingSignature == true)
        }
        if scenario != .unchanged {
            #expect(await points.acceptedGrid(for: initial) == nil)
        }
        #expect(await client.starts == 1)
    }

    @Test("one active request and one latest pending request preserve observation provenance")
    func pointsWorkIsBounded() async throws {
        let payload = makePointPayload(includeCounty: true, includeFireZone: true)
        let client = PointGateClient(payload: payload)
        let grid = GridPointProvider(client: client, repo: NwsMetadataRepo())
        let now = Date.now
        let a = Task { await grid.resolveGridPoint(for: .init(latitude: 35, longitude: -97), capturedAt: now) }
        let started = await waitUntil(timeout: .seconds(3)) { await client.starts == 1 }
        guard started else { await client.release(); Issue.record("First lookup did not start"); return }
        let b = Task { await grid.resolveGridPoint(for: .init(latitude: 36, longitude: -97), capturedAt: now + 1) }
        #expect(await waitUntil(timeout: .seconds(3)) { await grid.pendingCapturedAt == now + 1 })
        let c = Task { await grid.resolveGridPoint(for: .init(latitude: 37, longitude: -97), capturedAt: now + 2) }
        #expect(await waitUntil(timeout: .seconds(3)) { await grid.pendingCapturedAt == now + 2 })
        let d = Task {
            await HTTPExecutionMode.$current.withValue(.foreground) {
                await grid.resolveGridPoint(for: .init(latitude: 38, longitude: -97), capturedAt: now + 3)
            }
        }
        // B and C must be dismissed before the active lookup is released.
        #expect(await waitUntil(timeout: .seconds(3)) { await grid.pendingCapturedAt == now + 3 })
        #expect(await client.starts == 1)
        await client.release()
        #expect(await b.value == nil)
        #expect(await c.value == nil)
        #expect(await a.value?.latitude == 35)
        #expect(await d.value?.latitude == 38)
        #expect(await client.requested.map(\.latitude) == [35, 38])
        #expect(await client.requestModes == [.background, .foreground])
    }

    @Test("a delayed pre-transition offer cannot start points under the new authority")
    func pointsAdmissionKeepsTheSubmittingRevision() async throws {
        let client = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        await client.release()
        let fence = LocationEnrichmentFence()
        let grid = GridPointProvider(client: client, repo: NwsMetadataRepo(), fence: fence)
        let point = CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395)
        let old = fence.current
        let cutoff = Date.now
        fence.advance(at: cutoff, invalidatingPrecision: true)
        #expect(await grid.resolveGridPoint(for: point, capturedAt: cutoff - 1, expectedRevision: old) == nil)
        #expect(await grid.resolveGridPoint(for: point, capturedAt: cutoff - 1) == nil)
        #expect(await client.starts == 0)
        let fresh = try #require(await grid.resolveGridPoint(for: point, capturedAt: cutoff, expectedRevision: fence.current))
        #expect(fresh.countyCode == "OKC109")
        #expect(await client.starts == 1)
    }

    @Test("pending points work does not change authority behind a different active request")
    func pendingPointsKeepTheirRevision() async throws {
        let client = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let fence = LocationEnrichmentFence()
        let grid = GridPointProvider(client: client, repo: NwsMetadataRepo(), fence: fence)
        let now = Date.now
        let revision = fence.current
        let active = Task {
            await grid.resolveGridPoint(for: .init(latitude: 40, longitude: -105),
                                       capturedAt: now - 2, expectedRevision: revision)
        }
        #expect(await waitUntil(timeout: .seconds(3)) { await client.starts == 1 })
        let queued = Task {
            await grid.resolveGridPoint(for: .init(latitude: 35.22261, longitude: -97.43951),
                                       capturedAt: now - 1, expectedRevision: revision)
        }
        #expect(await waitUntil(timeout: .seconds(3)) { await grid.pendingCapturedAt == now - 1 })
        fence.advance(at: now, invalidatingPrecision: false)
        fence.advance(at: now, invalidatingPrecision: false)
        await client.release()
        #expect(await active.value?.latitude == 40)
        #expect(await queued.value == nil)
        #expect(await client.starts == 1)

        let newFix = try #require(await grid.resolveGridPoint(for: .init(latitude: 35.22265, longitude: -97.43955),
                                                              capturedAt: now, expectedRevision: fence.current))
        #expect(newFix.latitude == 35.22265)
        #expect(await client.starts == 2)
    }

    private actor PresenceUploads: LocationSnapshotUploading {
        var payloads: [LocationSnapshotPushPayload] = []
        var offlineAttempts: [LocationSnapshotPushPayload] = []
        var online = false
        private var blockNextDelivery = false
        private(set) var deliveryStarted = false
        private(set) var deliveryCancelled = false
        func restoreConnectivity() { online = true }
        func suspendNextDelivery() { blockNextDelivery = true }
        func upload(_ payload: LocationSnapshotPushPayload) async throws {
            if blockNextDelivery {
                blockNextDelivery = false
                deliveryStarted = true
                let gate = AsyncStream<Void>.makeStream()
                for await _ in gate.stream {}
                deliveryCancelled = Task.isCancelled
                try Task.checkCancellation()
            }
            guard online else {
                offlineAttempts.append(payload)
                throw URLError(.notConnectedToInternet)
            }
            payloads.append(payload)
        }
    }
    private struct PreferenceUploads: DevicePreferenceSyncUploading {
        func upload(_ payload: DevicePreferenceSyncPayload) async throws {}
    }

    @Test("expired significant-change points recover through each eligible lifecycle path",
          arguments: [
              "foreground", "significantChange", "scheduled", "locked", "downgraded", "superseded", "delivery",
              "scheduledExpiry", "retiredStream", "sameCellCodes"
          ])
    @MainActor
    func lifecycleRecoversInterruptedPoints(opportunity: String) async throws {
        let suite = "process-recovery-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let now = Date.now - 2
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "outbox")
        let uploads = PresenceUploads()
        let vaultAvailable = Mutex(true)
        let existingIdentityReadable = Mutex(false)
        let authorization = Mutex(CLAuthorizationStatus.authorizedAlways)
        let blockPreparation = Mutex(false)
        let preparationStarted = AsyncStream<Void>.makeStream()
        let continuePreparation = AsyncStream<Void>.makeStream()
        let pusher = LocationSnapshotPusher(locationUploader: uploads, preferenceUploader: PreferenceUploads(),
            apnsTokenProvider: { "token" }, installationIdProvider: { "install-1052" },
            subscriptionStatusProvider: { true }, locationUploadEnabledProvider: { true },
            authorizationStatusProvider: { authorization.withLock { $0 } },
            accuracyAuthorizationProvider: { .fullAccuracy }, osVersionProvider: {
                let blockThisAttempt = blockPreparation.withLock { blocked in
                    defer { blocked = false }
                    return blocked
                }
                if blockThisAttempt {
                    preparationStarted.continuation.yield(())
                    for await _ in continuePreparation.stream { break }
                }
                return "test"
            }, retryDelaysSeconds: [0], queueStore: queue)
        let core = LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways)
        let provider = LocationProvider(geocoder: MovementGeocoder(), snapshotCache: LocationSnapshotCache(suiteName: suite))
        let client = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let updates = AsyncStream<CLLocation>.makeStream()
        let scheduledExpiration = AsyncStream<Void>.makeStream()
        let controlFirstDeadline = Mutex(opportunity == "scheduledExpiry")
        let runtime = LocationPresenceRuntime(provider: provider, nwsClient: client, pusher: pusher,
            contextCache: DurableLocationContextCache(suiteName: suite), manager: core,
            foregroundUpdates: { receive in for await location in updates.stream { await receive(location) } },
            waitForScheduledDeadline: { deadline in
                let controlled = controlFirstDeadline.withLock { enabled in
                    defer { enabled = false }
                    return enabled
                }
                if controlled { for await _ in scheduledExpiration.stream { break } }
                else { try await ContinuousClock().sleep(until: deadline) }
            },
            protectedDataAvailable: {
                LocationPresenceRuntime.canAccessLocationStorage(deviceUnlocked: { vaultAvailable.withLock { $0 } },
                    existingIdentityReadable: { existingIdentityReadable.withLock { $0 } })
            })
        var expiration: (@MainActor @Sendable () -> Void)?
        let completed = AsyncStream<Void>.makeStream()
        runtime.manager.runBackgroundPresence = { operation in
            let result = await BackgroundPresenceDelivery.run(begin: { expire in
                expiration = expire
                return UIBackgroundTaskIdentifier(rawValue: 42)
            }, end: { _ in }, operation: operation)
            completed.continuation.yield(())
            return result
        }
        defer {
            expiration?()
            runtime.manager.updateMode(for: .inactive)
            completed.continuation.finish()
            updates.continuation.finish()
            scheduledExpiration.continuation.finish()
            preparationStarted.continuation.finish()
            continuePreparation.continuation.finish()
            Task { await client.release() }
        }
        runtime.restoreBackgroundMonitoring()
        func location(at timestamp: Date) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 35.22261, longitude: -97.43951),
                       altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 0, timestamp: timestamp)
        }
        func signalSignificantChange(at timestamp: Date) {
            runtime.manager.locationManager(core, didUpdateLocations: [location(at: timestamp)])
        }
        if opportunity == "delivery" { await uploads.suspendNextDelivery() }
        let scheduledAttempt: Task<PendingLocationUploadDrainOutcome, Never>?
        switch opportunity {
        case "retiredStream":
            scheduledAttempt = nil
            runtime.manager.updateMode(for: .active)
            updates.continuation.yield(location(at: now))
        case "scheduledExpiry":
            await provider.send(update: .init(coordinates: location(at: now).coordinate, timestamp: now, accuracy: 15))
            let snapshot = try #require(await provider.snapshot())
            #expect(await pusher.retainPresence(snapshot, source: .foregroundLocationChange))
            await uploads.restoreConnectivity()
            scheduledAttempt = Task {
                await runtime.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(10)))
            }
        default:
            scheduledAttempt = nil
            signalSignificantChange(at: now)
        }
        defer { scheduledAttempt?.cancel() }
        try #require(await waitUntil(timeout: .seconds(3)) { await client.starts == 1 })
        if opportunity == "delivery" {
            try #require(await waitUntil(timeout: .seconds(3)) { await uploads.deliveryStarted })
        }
        if let scheduledAttempt {
            // Durable H3 delivery may use the single scheduled quota before points comes back.
            try #require(await waitUntil(timeout: .seconds(3)) { await uploads.payloads.count == 1 })
            #expect(await uploads.payloads.first?.county == nil)
            scheduledExpiration.continuation.yield(())
            #expect(await scheduledAttempt.value == .remaining)
        } else if opportunity == "retiredStream" {
            runtime.manager.updateMode(for: .inactive)
        } else {
            let expire = try #require(expiration)
            expire()
            let ended = try await withTimeout(timeout: 3) {
                var iterator = completed.stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            #expect(ended)
        }
        try #require(await waitUntil(timeout: .seconds(3)) { await client.cancellations == 1 })
        if opportunity == "delivery" { #expect(await uploads.deliveryCancelled) }
        #expect(await runtime.enrichment.acceptedContext() == nil)
        if opportunity != "scheduledExpiry" {
            #expect(await queue.loadPendingRequests().contains {
                if case .locationSnapshot(let context) = $0.operation { return context.capturedAt == now && context.county == nil }
                return false
            })
        }
        if opportunity == "locked" {
            // Clear the expired request without letting the next lookup run ahead
            // of the protected-data transition while upload preparation is held.
            await client.releaseActive()
        } else {
            await client.release()
        }
        await uploads.restoreConnectivity()
        if opportunity == "locked" {
            vaultAvailable.withLock { $0 = false }
            #expect(await runtime.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(3))) == .remaining)
            #expect(await client.starts == 1)
            #expect(await uploads.payloads.isEmpty)
            #expect(!((await queue.loadPendingRequests()).isEmpty))
            vaultAvailable.withLock { $0 = true }

            blockPreparation.withLock { $0 = true }
            let interruptedSend = Task {
                await runtime.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(20)))
            }
            defer { interruptedSend.cancel() }
            let began = try await withTimeout(timeout: 3) {
                var iterator = preparationStarted.stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            try #require(began)
            try #require(await waitUntil(timeout: .seconds(10)) { await client.starts == 2 })
            vaultAvailable.withLock { $0 = false }
            continuePreparation.continuation.yield(())
            await client.release()
            #expect(await interruptedSend.value == .remaining)
            #expect(await uploads.payloads.isEmpty)
            #expect(!(await queue.loadPendingRequests()).isEmpty)
            // This still-locked device now has evidence of after-first-unlock access.
            existingIdentityReadable.withLock { $0 = true }
        }
        if opportunity == "downgraded" {
            authorization.withLock { $0 = .authorizedWhenInUse }
            core.stubStatus = .authorizedWhenInUse
            runtime.manager.checkLocationAuthorization(isActive: false)
            signalSignificantChange(at: now + 1)
            _ = await runtime.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(3)))
            #expect(await client.starts == 1)
            #expect(await uploads.payloads.isEmpty)
            #expect(await provider.snapshot()?.timestamp == now)
            return
        }
        let sameCell = opportunity == "sameCellCodes"
        let hasMoved = opportunity == "superseded" || sameCell
        let expectedCapture = hasMoved ? now + 1 : now
        let expectedCounty = sameCell ? "COC031" : "OKC109"
        if hasMoved {
            let previous = try #require(await provider.snapshot())
            if sameCell {
                let original = try await runtime.contextResolver.resolveContext(from: previous)
                await LocationSnapshotPusher.$callerOwnsDrain.withValue(true) {
                    _ = await pusher.enqueueEnrichment(original, source: .backgroundLocationChange,
                        reason: .locationResolved, waitForDelivery: false, isCurrent: { true })
                }
                let changed = String(decoding: makePointPayload(includeCounty: true, includeFireZone: true), as: UTF8.self)
                    .replacingOccurrences(of: "OKC109", with: expectedCounty)
                await client.setPayload(Data(changed.utf8))
            }
            let coordinate = sameCell ? CLLocationCoordinate2D(latitude: 35.22275, longitude: -97.43951)
                : CLLocationCoordinate2D(latitude: 40, longitude: -105)
            await provider.send(update: .init(coordinates: coordinate, timestamp: expectedCapture,
                                               accuracy: 15, forceAcceptance: true))
            if sameCell {
                let latest = try #require(await provider.snapshot())
                #expect(latest.h3Cell == previous.h3Cell)
                let known = try await runtime.contextResolver.resolveContext(from: latest)
                #expect(known.grid.countyCode == expectedCounty)
            }
            // Leave only the old durable request in the outbox. The applicability
            // check, rather than queue replacement, must prevent its transport.
            await pusher.drainPendingUploads()
            #expect(await uploads.payloads.isEmpty)
        }
        switch opportunity {
        case "foreground": runtime.manager.updateMode(for: .active)
        case "significantChange": signalSignificantChange(at: now) // No new accepted fix.
        default:
            // Each call stands for a distinct scheduled grant with its own deadline.
            func recoverOnce() async -> PendingLocationUploadDrainOutcome {
                await runtime.drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(10)))
            }
            let before = await uploads.payloads.count
            let outcome = await recoverOnce()
            #expect(await uploads.payloads.count <= before + 1)
            if outcome == .remaining {
                _ = await recoverOnce()
            }
        }
        try #require(await waitUntil(timeout: .seconds(3)) {
            await uploads.payloads.contains { $0.capturedAt == expectedCapture && $0.county == expectedCounty }
        })
        #expect(await client.starts == (sameCell ? 3 : 2))
        #expect(await provider.snapshot()?.timestamp == expectedCapture)
        #expect(await uploads.payloads.allSatisfy { $0.capturedAt == expectedCapture })
    }

    private final class FailingPresenceStore: LocationUploadQueueStoring {
        let backing: UserDefaultsLocationUploadQueueStore
        let failsH3: Bool
        let failureEnabled = Mutex(true)

        init(backing: UserDefaultsLocationUploadQueueStore, failsH3: Bool) {
            self.backing = backing
            self.failsH3 = failsH3
        }

        func loadPendingRequests() async -> [PersistedLocationUploadRequest] { await backing.loadPendingRequests() }
        func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
            if failureEnabled.withLock({ $0 }), requests.contains(where: {
                if case .locationSnapshot(let context) = $0.operation { return failsH3 || context.county != nil }
                return false
            }) {
                throw CocoaError(.fileWriteUnknown)
            }
            try await backing.savePendingRequests(requests)
        }
    }

    @Test("fresh scheduled one-shot reconciles under the original grant and shares its upload quota",
          arguments: [false, true])
    @MainActor
    func freshScheduledFixSharesPresenceQuota(quotaUsedByPredrain: Bool) async throws {
        let now = Date.now - 2
        let suite = "scheduled-fix-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let provider = LocationProvider(geocoder: MovementGeocoder())
        let points = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let uploads = PresenceUploads()
        if !quotaUsedByPredrain { await points.release() }
        defer { Task { await points.release() } }
        await uploads.restoreConnectivity()
        let core = LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways)
        let pusher = LocationSnapshotPusher(locationUploader: uploads, preferenceUploader: PreferenceUploads(),
            apnsTokenProvider: { "token" }, installationIdProvider: { "installation" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        let runtime = LocationPresenceRuntime(provider: provider, nwsClient: points, pusher: pusher, manager: core)
        runtime.restoreBackgroundMonitoring()
        var uikitGrants = 0
        runtime.manager.runBackgroundPresence = { _ in uikitGrants += 1; return .rejected }
        if quotaUsedByPredrain {
            await provider.send(update: .init(coordinates: .init(latitude: 40, longitude: -105),
                                               timestamp: now - 1, accuracy: 15))
        }
        let grant = BackgroundRefreshExecutionContext(budget: .standard(start: .now))
        let budget = PendingLocationUploadDrainBudget(uploadQuota: 1, deadline: .now + .seconds(5))
        try await BackgroundRefreshExecutionContext.$current.withValue(grant) {
            let predrain = Task { await runtime.drainPendingUploads(using: budget) }
            defer { predrain.cancel() }
            if quotaUsedByPredrain {
                // Keep the older points upgrade from racing this admission. The existing
                // H3 intent must consume the quota while enrichment is held.
                try #require(await waitUntil(timeout: .seconds(3)) { await uploads.payloads.count == 1 })
                await points.release()
            }
            _ = await predrain.value
            #expect(await uploads.payloads.count == (quotaUsedByPredrain ? 1 : 0))
            let fix = Task { await runtime.manager.refreshCurrentLocation(timeout: 3) }
            defer { fix.cancel(); grant.finishRecordingScheduledFixes() }
            let requestDeadline = ContinuousClock.now + .seconds(3)
            while core.requestLocationCount == 0, ContinuousClock.now < requestDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(core.requestLocationCount == 1)
            await runtime.manager.receiveLocation(
                CLLocation(coordinate: .init(latitude: 35.22261, longitude: -97.43951),
                           altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 0, timestamp: now)
            )
            try #require(await fix.value)
            let snapshot = try #require(await provider.snapshot())
            try #require(grant.matchesScheduledFix(snapshot))
            let admitted = try #require(await store.loadPendingRequests().first)
            #expect(admitted.source == .backgroundRefresh)
            try #require(await grant.waitForScheduledFix())
            _ = await runtime.drainPendingUploads(using: budget)
            #expect(await uploads.payloads.map(\.capturedAt) == [quotaUsedByPredrain ? now - 1 : now])
            #expect(await uploads.payloads.allSatisfy { $0.source == LocationUploadSource.backgroundRefresh.rawValue })
            #expect(await runtime.enrichment.acceptedContext()?.grid.countyCode == "OKC109")
            if quotaUsedByPredrain {
                let retained = try #require(await store.loadPendingRequests().first)
                if case .locationSnapshot(let context) = retained.operation {
                    #expect(context.capturedAt == now && context.county == "OKC109")
                } else { Issue.record("Expected the upgraded fresh capture to remain pending") }
            }
        }
        #expect(uikitGrants == 0)
    }

    @Test("a retained redundant foreground fix restarts delivery without another activation")
    @MainActor
    func redundantForegroundFixRecoversAdmission() async throws {
        let now = Date.now - 2
        let clock = Mutex(now)
        let suite = "foreground-retention-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "pending")
        let store = FailingPresenceStore(backing: queue, failsH3: true)
        let provider = LocationProvider(geocoder: MovementGeocoder())
        let points = PointGateClient(payload: makePointPayload(includeCounty: true, includeFireZone: true))
        let uploads = PresenceUploads()
        let pusher = LocationSnapshotPusher(locationUploader: uploads, preferenceUploader: PreferenceUploads(),
            apnsTokenProvider: { "token" }, installationIdProvider: { "installation" },
            locationUploadEnabledProvider: { true }, authorizationStatusProvider: { .authorizedAlways },
            accuracyAuthorizationProvider: { .fullAccuracy }, retryDelaysSeconds: [0], queueStore: store)
        let runtime = LocationPresenceRuntime(provider: provider, nwsClient: points, pusher: pusher,
            manager: LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways),
            foregroundUpdates: { _ in }, admissionNow: { clock.withLock { $0 } })
        defer {
            runtime.manager.updateMode(for: .inactive)
            Task { await points.release() }
        }
        runtime.manager.updateMode(for: .active)
        let location = CLLocation(coordinate: .init(latitude: 35.22261, longitude: -97.43951),
                                  altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 0, timestamp: now)
        await runtime.manager.receiveLocation(location)
        try #require(await waitUntil(timeout: .seconds(3)) { await points.starts == 1 })
        #expect(await queue.loadPendingRequests().isEmpty)
        #expect(await uploads.payloads.isEmpty)
        store.failureEnabled.withLock { $0 = false }
        clock.withLock { $0 = now + 31 }
        await runtime.manager.receiveLocation(location)
        let admitted = try #require(await queue.loadPendingRequests().first)
        #expect(admitted.source == .foregroundLocationChange)
        await uploads.restoreConnectivity()
        await points.release()
        try #require(await waitUntil(timeout: .seconds(3)) {
            await uploads.payloads.contains { $0.capturedAt == now && $0.source == LocationUploadSource.foregroundLocationChange.rawValue }
        })
        #expect(await provider.snapshot()?.timestamp == now)
    }

    @Test("process accepts and enriches independently of weather startup", arguments: [
        "complete", "partial", "failure", "move", "revoke", "precision", "equivalent", "localOnly",
        "sharingRecovery", "precisionRecovery", "displayPending", "failedH3", "failedEnrichment"
    ])
    @MainActor
    func processEnrichmentReachesOutbox(scenario: String) async throws {
        let now = Date.now - 2
        let geocoder = MovementGeocoder()
        defer { Task { await geocoder.finish(fails: true) } }
        let suite = "process-enrichment-\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let provider = LocationProvider(geocoder: geocoder, snapshotCache: LocationSnapshotCache(suiteName: suite))
        let cache = DurableLocationContextCache(suiteName: suite)
        let queue = UserDefaultsLocationUploadQueueStore(suiteName: suite, key: "outbox")
        let storageFailure = ["failedH3", "failedEnrichment"].contains(scenario)
        let uploads = PresenceUploads()
        let sharing = Mutex(scenario != "localOnly")
        let token = Mutex("eligible-token")
        let accuracy = Mutex(CLAccuracyAuthorization.fullAccuracy)
        func makePusher(store: any LocationUploadQueueStoring) -> LocationSnapshotPusher {
            LocationSnapshotPusher(locationUploader: uploads, preferenceUploader: PreferenceUploads(),
                apnsTokenProvider: { token.withLock { $0 } }, installationIdProvider: { "install-1051" },
                subscriptionStatusProvider: { true }, locationUploadEnabledProvider: { sharing.withLock { $0 } },
                authorizationStatusProvider: { .authorizedAlways }, accuracyAuthorizationProvider: { accuracy.withLock { $0 } },
                retryDelaysSeconds: [0], queueStore: store)
        }
        let pusher = makePusher(store: storageFailure
            ? FailingPresenceStore(backing: queue, failsH3: scenario == "failedH3")
            : queue)
        let client = PointGateClient(payload: makePointPayload(includeCounty: scenario != "partial", includeFireZone: true))
        if scenario == "failure" { await client.setPayload(Data(), fails: true) }
        let core = LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways)
        let runtime = LocationPresenceRuntime(provider: provider, nwsClient: client, pusher: pusher,
                                              contextCache: cache, manager: core, foregroundUpdates: { _ in })
        runtime.manager.updateMode(for: .active)
        defer { runtime.manager.updateMode(for: .inactive) }

        func ingest(latitude: Double, longitude: Double, timestamp: Date) async -> Bool {
            let previous = core.requestLocationCount
            let request = Task { await runtime.manager.refreshCurrentLocation(timeout: 3) }
            let deadline = ContinuousClock.now + .seconds(2)
            while core.requestLocationCount == previous, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard core.requestLocationCount > previous else { request.cancel(); return await request.value }
            runtime.manager.locationManager(core, didUpdateLocations: [
                CLLocation(coordinate: .init(latitude: latitude, longitude: longitude),
                           altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 0, timestamp: timestamp)
            ])
            return await request.value
        }

        let firstLatitude = scenario == "displayPending" ? 35.2226 : 35.22261
        let first = await ingest(latitude: firstLatitude, longitude: -97.43951, timestamp: now)
        #expect(first)
        guard await waitUntil(timeout: .seconds(3), { await client.starts == 1 }) else {
            await client.release()
            Issue.record("Process did not initiate points lookup")
            return
        }
        let retained = await queue.loadPendingRequests()
        #expect(retained.count == (["localOnly", "failedH3"].contains(scenario) ? 0 : 1))
        if let request = retained.first, case .locationSnapshot(let context) = request.operation {
            #expect(context.capturedAt == now && context.county == nil)
        }
        if scenario == "move" {
            // Simulate an accepted fix whose admission still has not reached the enrichment owner.
            await provider.send(update: .init(coordinates: .init(latitude: 40, longitude: -105),
                timestamp: now + 1, accuracy: 15, forceAcceptance: true))
        }
        if scenario == "equivalent" {
            #expect(await ingest(latitude: 35.22265, longitude: -97.43955, timestamp: now + 1))
        }
        let authorityRestored = ["sharingRecovery", "precisionRecovery"].contains(scenario)
        if ["revoke", "sharingRecovery"].contains(scenario) {
            sharing.withLock { $0 = false }
            runtime.enrichment.captureSharingChange(enabled: false, at: .now)
            if authorityRestored {
                sharing.withLock { $0 = true }
                runtime.enrichment.captureSharingChange(enabled: true, at: .now)
            }
        }
        if ["precision", "precisionRecovery"].contains(scenario) {
            accuracy.withLock { $0 = .reducedAccuracy }
            core.stubAccuracy = .reducedAccuracy
            runtime.manager.checkLocationAuthorization(isActive: false)
            if authorityRestored {
                accuracy.withLock { $0 = .fullAccuracy }
                core.stubAccuracy = .fullAccuracy
                runtime.manager.checkLocationAuthorization(isActive: false)
            }
        }
        var expectedCapture = scenario == "equivalent" ? now + 1 : now
        var expectedCounty = "OKC109"
        var weatherRead: Task<LocationContext, any Error>?
        if authorityRestored || scenario == "displayPending" {
            if authorityRestored {
                expectedCapture = .now
                expectedCounty = "COC031"
                #expect(await ingest(latitude: 35.22265, longitude: -97.43955, timestamp: expectedCapture))
                let original = makePointPayload(includeCounty: true, includeFireZone: true)
                let replacement = String(decoding: original, as: UTF8.self)
                    .replacingOccurrences(of: "OKC109", with: expectedCounty)
                await client.setPayload(Data(replacement.utf8))
            } else {
                #expect(await waitUntil(timeout: .seconds(3)) { await geocoder.isSuspended })
            }
            if let snapshot = await provider.snapshot() {
                weatherRead = Task {
                    try await runtime.contextResolver.resolveContext(from: snapshot)
                }
            }
            if authorityRestored {
                await client.releaseActive()
                #expect(await waitUntil(timeout: .seconds(3)) { await client.starts == 2 })
                let interim = await queue.loadPendingRequests()
                #expect(interim.allSatisfy {
                    if case .locationSnapshot(let context) = $0.operation { return context.county == nil }
                    return true
                })
            }
        }
        await client.release()
        try #require(await waitUntil(timeout: .seconds(3)) { await MainActor.run { !runtime.enrichment.isResolving } })
        if ["failure", "partial"].contains(scenario) {
            let beforeRetry = try #require(await queue.loadPendingRequests().first)
            if case .locationSnapshot(let context) = beforeRetry.operation {
                #expect(context.county == nil)
                #expect(context.fireZone == (scenario == "partial" ? "OKZ025" : nil))
                #expect(context.forecastZone == (scenario == "partial" ? "OKZ025" : nil))
                #expect(context.capturedAt == now)
            } else {
                Issue.record("Expected retained location before retry")
            }
            await client.setPayload(makePointPayload(includeCounty: true, includeFireZone: true))
            runtime.enrichment.offer(try #require(await provider.snapshot()), source: .foregroundLocationChange)
            try #require(await waitUntil(timeout: .seconds(3)) { await MainActor.run { !runtime.enrichment.isResolving } })
            #expect(await client.starts == 2)
        }
        if storageFailure {
            let diskCache = DurableLocationContextCache(suiteName: suite)
            let recoveredContext = try #require(diskCache.load())
            #expect(diskCache.requiresPresenceEnrichment)
            #expect(recoveredContext.snapshot.timestamp == now)
            #expect(recoveredContext.grid.countyCode == "OKC109")
            #expect(await uploads.payloads.isEmpty)

            let reopenedProvider = LocationProvider(geocoder: geocoder, snapshotCache: LocationSnapshotCache(suiteName: suite))
            let reopened = LocationPresenceRuntime(provider: reopenedProvider, nwsClient: client,
                pusher: makePusher(store: queue), contextCache: diskCache,
                manager: LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways))
            #expect(await reopenedProvider.snapshot()?.hasSameObservation(as: recoveredContext.snapshot) == true)
            token.withLock { $0 = "eligible-token" }
            await uploads.restoreConnectivity()
            await reopened.enrichment.recoverCachedIntent(recoveredContext, isPersistedObservation: true,
                source: .backgroundRefresh, reason: .locationResolved)
            #expect(!diskCache.requiresPresenceEnrichment)
            let sent = await uploads.payloads
            #expect(sent.map(\.capturedAt) == [now])
            #expect(sent.map(\.county) == ["OKC109"])
            return
        }
        if scenario == "revoke" {
            #expect(await runtime.enrichment.acceptedContext() == nil)
            let snapshot = try #require(await provider.snapshot())
            let local = try await runtime.contextResolver.resolveContext(from: snapshot)
            #expect(local.grid.countyCode == "OKC109")
            #expect(await client.starts == 2)
        }
        let evidence = await runtime.enrichment.acceptedContext()
        if ["move", "precision"].contains(scenario) { #expect(evidence == nil) }
        else {
            let snapshot = try #require(await provider.snapshot())
            #expect(evidence?.snapshot.hasSameObservation(as: snapshot) == true)
            #expect(evidence?.grid.latitude == snapshot.coordinates.latitude)
            #expect(evidence?.grid.countyCode == expectedCounty)
        }
        if let weatherRead {
            let weather = try await weatherRead.value
            #expect(weather.snapshot.timestamp == expectedCapture)
            #expect(weather.grid.latitude == evidence?.grid.latitude)
            #expect(weather.grid.countyCode == expectedCounty)
        }
        if scenario == "displayPending" {
            #expect(await geocoder.isSuspended)
            #expect(await client.starts == 1)
        }
        if scenario == "equivalent" { #expect(await client.starts == 1) }
        let intent = await queue.loadPendingRequests()
        guard scenario != "localOnly" else { #expect(intent.isEmpty); return }
        if ["move", "revoke", "precision"].contains(scenario) {
            #expect(intent.allSatisfy {
                if case .locationSnapshot(let context) = $0.operation { return context.county == nil }
                return true
            })
            return
        }
        if let pending = intent.first, case .locationSnapshot(let context) = pending.operation {
            #expect(context.county == expectedCounty)
        }
        if scenario == "complete" {
            #expect(await waitUntil(timeout: .seconds(3)) {
                let failed = await uploads.offlineAttempts.contains { $0.county == "OKC109" }
                let processing = await pusher.isProcessing
                return failed && !processing
            })
        }
        await uploads.restoreConnectivity()
        if scenario == "complete", let evidence {
            await runtime.enrichment.retain(evidence, source: .manualRefresh, reason: .locationResolved)
            await runtime.enrichment.retain(evidence, source: .manualRefresh, reason: .locationResolved)
        } else {
            await pusher.drainPendingUploads()
        }
        let county = expectedCounty
        #expect(await waitUntil(timeout: .seconds(3)) { await uploads.payloads.last?.county == county })
        let sent = await uploads.payloads
        let latest = try #require(sent.last)
        #expect(latest.county == expectedCounty && latest.zone == "OKZ025" && latest.fireZone == "OKZ025")
        #expect(latest.capturedAt == expectedCapture)
        let attempts = await uploads.offlineAttempts + sent
        #expect(attempts.allSatisfy { payload in
            let hasGeography = payload.county != nil || payload.zone != nil || payload.fireZone != nil
            if !hasGeography { return true }
            if scenario == "partial", payload.county == nil {
                return payload.capturedAt == expectedCapture && payload.zone == "OKZ025" && payload.fireZone == "OKZ025"
            }
            return payload.capturedAt == expectedCapture && payload.county == expectedCounty
                && payload.zone == "OKZ025" && payload.fireZone == "OKZ025"
        })
        if scenario == "complete" { #expect(sent.filter { $0.county != nil }.count == 1) }
    }

    @Test("targeting completeness requires every operational identifier", arguments: ["county", "fire", "forecast"])
    func partialSignature(missing: String) async throws {
        let payload = makePointPayload(includeCounty: missing != "county", includeFireZone: missing != "fire")
        var object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        if missing == "forecast", var properties = object["properties"] as? [String: Any] {
            properties.removeValue(forKey: "forecastZone")
            object["properties"] = properties
        }
        let provider = GridPointProvider(client: ResolverNwsClient(
            pointPayload: try JSONSerialization.data(withJSONObject: object),
            countyName: nil, fireZoneName: nil), repo: NwsMetadataRepo())
        let grid = try #require(await provider.resolveGridPoint(for: .init(latitude: 35, longitude: -97)))
        #expect(!grid.hasCompleteTargetingSignature)
    }

    @Test("late enrichment keeps context and NWS metadata tied to the requested observation", arguments: [false, true])
    func movedObservationDuringEnrichment(fails: Bool) async throws {
        let original = LocationSnapshot(coordinates: .init(latitude: 35.2226, longitude: -97.4395),
                                        timestamp: Date().addingTimeInterval(-10), accuracy: 15,
                                        placemarkSummary: nil, h3Cell: sampleH3Cell)
        let geocoder = MovementGeocoder()
        let provider = LocationProvider(geocoder: geocoder, hasher: TestHasher(h3Cell: sampleH3Cell),
                                        snapshotCache: MockSnapshotCache(storedSnapshot: original))
        let gridProvider = GridPointProvider(client: ResolverNwsClient(
            pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
            countyName: "Oklahoma County", fireZoneName: "Central Oklahoma"), repo: NwsMetadataRepo())
        let resolver = LocationContextResolver(locationClient: makeLocationClient(provider: provider),
            locationProvider: provider, gridPointProvider: gridProvider,
            authorizationStatusProvider: { .authorizedWhenInUse }, authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false })
        let display = Task { await provider.updatePlacemarkIfNeeded(for: original) }
        let resolution = Task {
            let result: Result<LocationContext, any Error>
            do { result = .success(try await resolver.resolveContext(from: original)) }
            catch { result = .failure(error) }
            return result
        }
        do {
            try #require(try await withTimeout(timeout: 10) { await geocoder.waitForStart() })
            let updates = await provider.updates()
            await provider.send(update: .init(coordinates: .init(latitude: 40, longitude: -105),
                                             timestamp: Date(), accuracy: 25, forceAcceptance: true))
            let newer = try await withTimeout(timeout: 10) {
                for await snapshot in updates where snapshot.placemarkSummary == "New City" { return snapshot }
                throw CancellationError()
            }
            let watchdog = Task {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await geocoder.finish(fails: fails)
            }
            let readyStart = ContinuousClock.now
            let context = try await resolution.value.get()
            #expect(ContinuousClock.now - readyStart < .seconds(1))
            await geocoder.finish(fails: fails)
            watchdog.cancel()
            await watchdog.value
            #expect(context.snapshot == original)
            #expect(context.grid.latitude == original.coordinates.latitude)
            #expect(context.grid.longitude == original.coordinates.longitude)
            #expect(await provider.snapshot() == newer)
            await display.value
        } catch {
            await geocoder.finish(fails: true)
            _ = await resolution.value
            throw error
        }
    }

    @Test("cached placemark identity cannot replace a supplied observation's provenance")
    func cachedMetadataPreservesObservationIdentity() async throws {
        let original = LocationSnapshot(coordinates: .init(latitude: 35.2226, longitude: -97.4395),
                                        timestamp: Date().addingTimeInterval(-10), accuracy: 15,
                                        placemarkSummary: "Cached City", h3Cell: sampleH3Cell)
        let provider = LocationProvider(geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell), snapshotCache: MockSnapshotCache(storedSnapshot: original))
        let newer = LocationSnapshot(coordinates: original.coordinates, timestamp: Date(), accuracy: 20,
                                     placemarkSummary: "Newer City", h3Cell: sampleH3Cell)
        await provider.send(update: .init(coordinates: newer.coordinates, timestamp: newer.timestamp,
                                         accuracy: newer.accuracy, forceAcceptance: true))
        let enriched = await provider.ensurePlacemark(for: original)
        #expect(enriched == original)
        let current = try #require(await provider.snapshot())
        #expect(current.hasSameObservation(as: newer))
        #expect(current.placemarkSummary == "Cached City")
    }

    @Test("resolves county and fire-zone labels concurrently")
    func resolvesLocationLabelsConcurrently() async throws {
        let client = SuspendedLabelsNwsClient()
        let repo = NwsMetadataRepo()

        async let labels = repo.getLocationLabels(using: client, for: "OKC109", and: "OKZ025")

        #expect(await waitUntil(timeout: .seconds(5)) { await client.bothZoneRequestsStarted() })
        await client.resumeRequests()

        let (countyLabel, fireZoneLabel) = try await labels
        #expect(countyLabel == "Oklahoma County")
        #expect(fireZoneLabel == "Central Oklahoma")
    }

    @Test("point identifiers survive independently failing optional labels", arguments: [
        Set<String>(), ["OKC109"], ["OKZ025"], ["OKC109", "OKZ025"]
    ])
    func optionalLabelFailures(failedZones: Set<String>) async throws {
        let snapshot = LocationSnapshot(coordinates: .init(latitude: 35.2226, longitude: -97.4395),
                                        timestamp: Date(), accuracy: 15, placemarkSummary: "Norman, OK",
                                        h3Cell: sampleH3Cell)
        let provider = LocationProvider(geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
                                        hasher: TestHasher(h3Cell: sampleH3Cell))
        let repo = NwsMetadataRepo()
        let client = ResolverNwsClient(
            pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
            countyName: "Oklahoma", fireZoneName: "Central Oklahoma", failedZones: failedZones)
        let gridProvider = GridPointProvider(client: client, repo: repo)
        let resolver = LocationContextResolver(locationClient: makeLocationClient(provider: provider),
            locationProvider: provider, gridPointProvider: gridProvider,
            authorizationStatusProvider: { .authorizedWhenInUse }, authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false })

        let context = try await resolver.resolveContext(from: snapshot)
        #expect(context.grid.countyCode == "OKC109")
        #expect(context.grid.forecastZone == "OKZ025")
        #expect(context.grid.fireZone == "OKZ025")
        #expect(context.grid.countyLabel == nil)
        #expect(context.grid.fireZoneLabel == nil)
        #expect(await client.completedZones == 0)
        // Explicit label callers still get independent optional-label failure handling.
        let (county, fire) = try await repo.getLocationLabels(using: client, for: "OKC109", and: "OKZ025")
        #expect(county == (failedZones.contains("OKC109") ? nil : "Oklahoma County"))
        #expect(fire == (failedZones.contains("OKZ025") ? nil : "Central Oklahoma"))
    }

    @Test("slow optional label times out without withholding the other label")
    func slowOptionalLabel() async throws {
        let repo = NwsMetadataRepo()
        let client = ResolverNwsClient(pointPayload: Data(), countyName: "Oklahoma",
                                       fireZoneName: "Central Oklahoma", failedZones: ["slow"])
        let (county, fire) = try await repo.getLocationLabels(using: client, for: "OKC109", and: "OKZ025")
        #expect(county == "Oklahoma County")
        #expect(fire == nil)
    }

    @Test("targeting resolution never starts unused zone-label requests")
    func stalledLabelsDoNotBlockContext() async throws {
        let client = StalledLabelClient(pointPayload: makePointPayload(includeCounty: true, includeFireZone: true))
        let repo = NwsMetadataRepo(labelTimeout: .seconds(30))
        let gridProvider = GridPointProvider(client: client, repo: repo)
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            await client.release()
        }
        let start = ContinuousClock.now
        let grid = await gridProvider.resolveGridPoint(for: .init(latitude: 35.2226, longitude: -97.4395))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(1))
        #expect(grid?.countyCode == "OKC109")
        #expect(grid?.forecastZone == "OKZ025")
        #expect(grid?.fireZone == "OKZ025")
        #expect(grid?.countyLabel == nil && grid?.fireZoneLabel == nil)
        _ = await gridProvider.resolveGridPoint(for: .init(latitude: 35.2226, longitude: -97.4395))
        #expect(await client.starts == 0)
        await client.release()
        watchdog.cancel()
        await watchdog.value
    }

    @Test("cancellation releases the label waiter even when the client does not cooperate")
    func stalledLabelsRespectCancellation() async throws {
        let client = StalledLabelClient(pointPayload: Data())
        let repo = NwsMetadataRepo(labelTimeout: .seconds(30))
        let task = Task { try await repo.getLocationLabels(using: client, for: "OKC109", and: "OKZ025") }
        #expect(await waitUntil { await client.starts == 2 })
        task.cancel()
        let watchdog = Task { try? await Task.sleep(for: .seconds(2)); await client.release() }
        let start = ContinuousClock.now
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(ContinuousClock.now - start < .seconds(1))
        await client.release()
        watchdog.cancel()
        await watchdog.value
    }

    @Test("waits for authorization result before preparing a ready context")
    func waitsForAuthorizationResult() async throws {
        let authorizationState = AuthorizationState(status: .notDetermined)
        let requestState = AuthorizationRequestState()
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .success("Norman, OK")),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in
                await requestState.markRequested()
                await authorizationState.set(.authorizedWhenInUse)
            },
            refreshCurrentLocation: { _ in
                await locationProvider.send(update: .init(
                    coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
                    timestamp: Date(),
                    accuracy: 15,
                    forceAcceptance: true
                ))
                return true
            }
        )

        let contextTask = Task {
            try await resolver.prepareCurrentContext(
                requiresFreshLocation: true,
                showsAuthorizationPrompt: true,
                authorizationTimeout: 3,
                locationTimeout: 2,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
        }

        let authorizationRequested = await waitUntil(timeout: .seconds(1)) {
            await requestState.wasRequested()
        }
        #expect(authorizationRequested)

        let context = try await contextTask.value

        #expect(context.h3Cell == sampleH3Cell)
        #expect(context.grid.countyCode == "OKC109")
        #expect(context.grid.fireZone == "OKZ025")
    }

    @Test("uses the current snapshot immediately when one is already available")
    func usesCurrentSnapshotImmediatelyWhenAvailable() async throws {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let timestamp = Date()
        let cached = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
            timestamp: timestamp,
            accuracy: 15,
            placemarkSummary: "Norman, OK",
            h3Cell: sampleH3Cell
        )
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell),
            snapshotCache: MockSnapshotCache(storedSnapshot: cached)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false }
        )

        let context = try await resolver.prepareCurrentContext(
            requiresFreshLocation: false,
            showsAuthorizationPrompt: false,
            authorizationTimeout: 0.1,
            locationTimeout: 0.1,
            maximumAcceptedLocationAge: 300,
            placemarkTimeout: 0.1
        )

        #expect(context.snapshot.timestamp == timestamp)
        #expect(context.h3Cell == sampleH3Cell)
        #expect(context.grid.countyCode == "OKC109")
    }

    @Test("reuses a recent snapshot when fresh location is requested")
    func reusesRecentSnapshotWhenFreshLocationIsRequested() async throws {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let refreshTracker = RefreshRequestTracker()
        let timestamp = Date()
        let cached = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
            timestamp: timestamp,
            accuracy: 15,
            placemarkSummary: "Norman, OK",
            h3Cell: sampleH3Cell
        )
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell),
            snapshotCache: MockSnapshotCache(storedSnapshot: cached)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in
                await refreshTracker.record()
                return false
            }
        )

        let context = try await resolver.prepareCurrentContext(
            requiresFreshLocation: true,
            showsAuthorizationPrompt: false,
            authorizationTimeout: 0.1,
            locationTimeout: 0.1,
            maximumAcceptedLocationAge: 300,
            placemarkTimeout: 0.1
        )

        #expect(context.snapshot.timestamp == timestamp)
        #expect(context.h3Cell == sampleH3Cell)
        #expect(await refreshTracker.value() == 0)
    }

    @Test("requests evidence newer than the reuse window or permission transition", arguments: [false, true])
    func requestsFreshLocationWhenAvailableSnapshotIsOlderThanReuseWindow(afterTransition: Bool) async throws {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let refreshTracker = RefreshRequestTracker()
        let staleTimestamp = Date().addingTimeInterval(afterTransition ? -1 : -60)
        let refreshedTimestamp = Date()
        let cached = LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
            timestamp: staleTimestamp,
            accuracy: 15,
            placemarkSummary: "Norman, OK",
            h3Cell: sampleH3Cell
        )
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell),
            snapshotCache: MockSnapshotCache(storedSnapshot: cached)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in
                await refreshTracker.record()
                await locationProvider.send(update: .init(
                    coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
                    timestamp: refreshedTimestamp,
                    accuracy: 15,
                    forceAcceptance: true
                ))
                return true
            }
        )

        let context = try await resolver.prepareCurrentContext(
            requiresFreshLocation: true,
            showsAuthorizationPrompt: false,
            authorizationTimeout: 0.1,
            locationTimeout: 0.5,
            maximumAcceptedLocationAge: 300,
            placemarkTimeout: 0.1,
            minimumObservationTimestamp: afterTransition ? refreshedTimestamp : nil
        )

        #expect(context.snapshot.timestamp == refreshedTimestamp)
        #expect(await refreshTracker.value() == 1)
    }

    @Test("waits for a streamed snapshot when none is immediately available")
    func waitsForStreamedSnapshotWhenUnavailable() async throws {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false }
        )

        let timestamp = Date()
        let contextTask = Task {
            try await resolver.prepareCurrentContext(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: false,
                authorizationTimeout: 0.1,
                locationTimeout: 2,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
        }

        try await Task.sleep(for: .milliseconds(50))
        await locationProvider.send(update: .init(
            coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
            timestamp: timestamp,
            accuracy: 15,
            forceAcceptance: true
        ))

        let context = try await contextTask.value
        #expect(context.snapshot.timestamp == timestamp)
        #expect(context.h3Cell == sampleH3Cell)
    }

    @Test("times out cleanly while waiting for authorization resolution")
    func authorizationTimeoutIsReported() async {
        let authorizationState = AuthorizationState(status: .notDetermined)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .success("Norman, OK")),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false }
        )

        do {
            _ = try await resolver.prepareCurrentContext(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: true,
                authorizationTimeout: 0.01,
                locationTimeout: 0.01,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
            Issue.record("Expected authorization timeout")
        } catch {
            #expect((error as? LocationContextError) == .authorizationTimeout)
        }
    }

    @Test("times out when no accepted snapshot becomes available")
    func locationTimeoutIsReported() async {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .success("Norman, OK")),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in false }
        )

        do {
            _ = try await resolver.prepareCurrentContext(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: false,
                authorizationTimeout: 0.1,
                locationTimeout: 0.01,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
            Issue.record("Expected locationTimeout")
        } catch {
            #expect((error as? LocationContextError) == .locationTimeout)
        }
    }

    @Test("does not produce a ready context without h3")
    func missingH3PreventsReadyContext() async {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .success("Norman, OK")),
            hasher: TestHasher(h3Cell: nil)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in
                await locationProvider.send(update: .init(
                    coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
                    timestamp: Date(),
                    accuracy: 15,
                    forceAcceptance: true
                ))
                return true
            }
        )

        do {
            _ = try await resolver.prepareCurrentContext(
                requiresFreshLocation: true,
                showsAuthorizationPrompt: false,
                authorizationTimeout: 0.1,
                locationTimeout: 0.5,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
            Issue.record("Expected locationTimeout because the unresolvable fix was rejected")
        } catch {
            #expect((error as? LocationContextError) == .locationTimeout)
        }
        #expect(await locationProvider.snapshot() == nil)
    }

    @Test("does not produce a ready context without county and fire zone")
    func missingRegionMetadataPreventsReadyContext() async {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .success("Norman, OK")),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: false, includeFireZone: false),
                countyName: nil,
                fireZoneName: nil
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in
                await locationProvider.send(update: .init(
                    coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
                    timestamp: Date(),
                    accuracy: 15,
                    forceAcceptance: true
                ))
                return true
            }
        )

        do {
            _ = try await resolver.prepareCurrentContext(
                requiresFreshLocation: true,
                showsAuthorizationPrompt: false,
                authorizationTimeout: 0.1,
                locationTimeout: 0.5,
                maximumAcceptedLocationAge: 300,
                placemarkTimeout: 0.1
            )
            Issue.record("Expected missingRegionContext")
        } catch {
            #expect((error as? LocationContextError) == .missingRegionContext)
        }
    }

    @Test("allows a ready context when placemark resolution fails")
    func missingPlacemarkDoesNotBlockReadyContext() async throws {
        let authorizationState = AuthorizationState(status: .authorizedWhenInUse)
        let locationProvider = LocationProvider(
            geocoder: TestGeocoder(result: .failure(.geocodeFailed)),
            hasher: TestHasher(h3Cell: sampleH3Cell)
        )
        let gridPointProvider = GridPointProvider(
            client: ResolverNwsClient(
                pointPayload: makePointPayload(includeCounty: true, includeFireZone: true),
                countyName: "Oklahoma County",
                fireZoneName: "Central Oklahoma"
            ),
            repo: NwsMetadataRepo()
        )
        let resolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridPointProvider,
            authorizationStatusProvider: { await authorizationState.current() },
            authorizationRequester: { _ in },
            refreshCurrentLocation: { _ in
                await locationProvider.send(update: .init(
                    coordinates: CLLocationCoordinate2D(latitude: 35.2226, longitude: -97.4395),
                    timestamp: Date(),
                    accuracy: 15,
                    forceAcceptance: true
                ))
                return true
            }
        )

        let context = try await resolver.prepareCurrentContext(
            requiresFreshLocation: true,
            showsAuthorizationPrompt: false,
            authorizationTimeout: 0.1,
            locationTimeout: 0.5,
            maximumAcceptedLocationAge: 300,
            placemarkTimeout: 0.1
        )

        #expect(context.snapshot.placemarkSummary == nil)
    }

    func makePointPayload(includeCounty: Bool, includeFireZone: Bool) -> Data {
        let countyEntry = includeCounty
            ? #""county": "https://api.weather.gov/zones/county/OKC109","#
            : ""
        let fireZoneEntry = includeFireZone
            ? #""fireWeatherZone": "https://api.weather.gov/zones/fire/OKZ025","#
            : ""

        return Data(
            """
            {
              "id": "https://api.weather.gov/points/35.2226,-97.4395",
              "type": "Feature",
              "geometry": null,
              "properties": {
                "@id": "https://api.weather.gov/points/35.2226,-97.4395",
                "gridId": "OUN",
                "gridX": 34,
                "gridY": 74,
                "forecast": "https://api.weather.gov/gridpoints/OUN/34,74/forecast",
                "forecastHourly": "https://api.weather.gov/gridpoints/OUN/34,74/forecast/hourly",
                "forecastGridData": "https://api.weather.gov/gridpoints/OUN/34,74",
                "observationStations": "https://api.weather.gov/gridpoints/OUN/34,74/stations",
                "relativeLocation": {
                  "type": "Feature",
                  "geometry": null,
                  "properties": {
                    "city": "Norman",
                    "state": "OK"
                  }
                },
                "forecastZone": "https://api.weather.gov/zones/forecast/OKZ025",
                \(countyEntry)
                \(fireZoneEntry)
                "timeZone": "America/Chicago",
                "radarStation": "KTLX"
              }
            }
            """.utf8
        )
    }
}

@Suite("DurableLocationContextCache")
struct DurableLocationContextCacheTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("restores a complete context through a new cache instance without display labels")
    func restoresAcrossCacheInstances() {
        let suiteName = "DurableLocationContextCacheTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let cache = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        var accepted = makeContext().snapshot
        accepted.placemarkSummary = nil
        LocationSnapshotCache(suiteName: suiteName).save(accepted)
        cache.save(makeContext())

        let restored = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now }).load()
        #expect(restored?.snapshot.placemarkSummary == nil)
        #expect(restored?.grid.city == nil)
        #expect(restored?.grid.state == nil)
        #expect(restored?.grid.countyLabel == nil)
        #expect(restored?.grid.fireZoneLabel == nil)
        #expect(restored?.grid.countyCode == "COC031")
        #expect(restored?.grid.fireZone == "COZ246")
    }

    @Test("restores the name from the accepted snapshot without adding durable fields")
    func restoresAcceptedNameAcrossCacheInstances() throws {
        let suiteName = "DurableLocationContextCacheTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let context = makeContext()
        LocationSnapshotCache(suiteName: suiteName).save(context.snapshot)
        DurableLocationContextCache(suiteName: suiteName, nowProvider: { now }).save(context)

        let restored = try #require(DurableLocationContextCache(suiteName: suiteName, nowProvider: { now }).load())
        #expect(restored.snapshot == context.snapshot)
        let data = try #require(UserDefaults(suiteName: suiteName)?.data(forKey: "location.durableContext.v1"))
        #expect(String(decoding: data, as: UTF8.self).contains("placemarkSummary") == false)
    }

    @Test("shipped metadata and pending enrichment require the exact accepted observation")
    func legacyRecordsRequireAcceptedObservation() throws {
        let suiteName = "DurableLocationContextCacheTests.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let cache = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        let acceptedCache = LocationSnapshotCache(suiteName: suiteName)
        defaults.set(Data(recordJSON(latitude: 39.7392, timestamp: now).utf8), forKey: "location.durableContext.v1")
        defaults.set(true, forKey: "location.durableContext.v1.presenceEnrichmentPending")
        #expect(cache.load() == nil && cache.loadPendingEnrichment() == nil)

        let accepted = makeContext().snapshot
        acceptedCache.save(accepted)
        let restored = try #require(cache.loadPendingEnrichment())
        #expect(restored.snapshot == accepted)
        #expect(restored.grid.countyCode == "COC031")

        for variant in ["coordinates", "cell", "older", "future", "accuracy"] {
            acceptedCache.save(.init(
                coordinates: .init(latitude: variant == "coordinates" ? 40 : accepted.coordinates.latitude,
                                   longitude: accepted.coordinates.longitude),
                timestamp: now.addingTimeInterval(variant == "older" ? -1 : (variant == "future" ? 1 : 0)),
                accuracy: variant == "accuracy" ? 21 : accepted.accuracy,
                h3Cell: variant == "cell" ? 2 : accepted.h3Cell
            ))
            #expect(cache.load() == nil && cache.loadPendingEnrichment() == nil)
        }
    }

    @Test("reopening never associates an interrupted enrichment update with the wrong capture")
    func pendingEnrichmentSurvivesOnlyForLatestCapture() throws {
        let suiteName = "DurableLocationContextCacheTests.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let cache = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        let acceptedCache = LocationSnapshotCache(suiteName: suiteName)
        let older = makeContext(at: now - 1)
        let latest = makeContext()
        acceptedCache.save(older.snapshot)
        cache.saveForPresenceEnrichment(older)

        // Interruption between accepting B and retaining its geography must never replay A.
        acceptedCache.save(latest.snapshot)
        let reopened = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        #expect(reopened.load() == nil && reopened.loadPendingEnrichment() == nil)
        reopened.saveForPresenceEnrichment(latest)
        reopened.completePresenceEnrichment(matching: older)
        #expect(reopened.loadPendingEnrichment()?.snapshot == latest.snapshot)
        let otherGeography = makeContext(countyCode: "COC005")
        reopened.save(otherGeography)
        reopened.completePresenceEnrichment(matching: otherGeography)
        #expect(reopened.loadPendingEnrichment()?.grid.countyCode == "COC031")
        reopened.completePresenceEnrichment(matching: latest)
        let afterCompletion = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        #expect(afterCompletion.loadPendingEnrichment() == nil)
        #expect(afterCompletion.load()?.snapshot == latest.snapshot)
    }

    @Test("persists no display labels or unrelated upload fields")
    func persistedDataExcludesDisplayAndUploadFields() throws {
        let suiteName = "DurableLocationContextCacheTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let cache = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })
        LocationSnapshotCache(suiteName: suiteName).save(makeContext().snapshot)
        cache.save(makeContext())
        let data = try #require(UserDefaults(suiteName: suiteName)?.data(forKey: "location.durableContext.v1"))
        let raw = try #require(String(data: data, encoding: .utf8))

        #expect(raw.contains("Denver County") == false)
        #expect(raw.contains("East Central Colorado") == false)
        #expect(raw.contains("Denver, CO") == false)
        #expect(raw.contains("apnsToken") == false)
        #expect(raw.contains("installationId") == false)
    }

    @Test("corrupt partial future invalid-coordinate and incomplete-region records fail closed")
    func invalidRecordsFailClosed() throws {
        let suiteName = "DurableLocationContextCacheTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let cache = DurableLocationContextCache(suiteName: suiteName, nowProvider: { now })

        LocationSnapshotCache(suiteName: suiteName).save(makeContext().snapshot)
        for raw in [
            "{not-json}",
            "{\"version\":1}",
            recordJSON(latitude: 100, timestamp: now),
            recordJSON(latitude: 39.7392, timestamp: now.addingTimeInterval(1)),
            recordJSON(latitude: 39.7392, timestamp: now, countyCode: "")
        ] {
            defaults.set(Data(raw.utf8), forKey: "location.durableContext.v1")
            #expect(cache.load() == nil)
        }
    }

    private func makeContext(at timestamp: Date? = nil, countyCode: String = "COC031") -> LocationContext {
        LocationContext(
            snapshot: .init(
                coordinates: .init(latitude: 39.7392, longitude: -104.9903), timestamp: timestamp ?? now, accuracy: 20,
                placemarkSummary: "Denver, CO", h3Cell: 0x882681b485fffff
            ),
            h3Cell: 0x882681b485fffff,
            grid: .init(
                nwsId: "https://api.weather.gov/points/39.7392,-104.9903", latitude: 39.7392, longitude: -104.9903,
                gridId: "BOU", gridX: 56, gridY: 66, forecastURL: nil, forecastHourlyURL: nil,
                forecastGridDataURL: nil, observationStationsURL: nil, city: "Denver", state: "CO",
                timeZoneId: "America/Denver", radarStationId: "KFTG", forecastZone: "COZ039", countyCode: countyCode,
                fireZone: "COZ246", countyLabel: "Denver County", fireZoneLabel: "East Central Colorado"
            )
        )
    }

    private func recordJSON(latitude: Double, timestamp: Date, countyCode: String = "COC031") -> String {
        """
        {"version":1,"latitude":\(latitude),"longitude":-104.9903,"timestamp":"\(ISO8601DateFormatter().string(from: timestamp))","accuracy":20,"h3Cell":613166965663465471,"nwsId":"id","gridId":"BOU","gridX":56,"gridY":66,"countyCode":"\(countyCode)","fireZone":"COZ246"}
        """
    }
}
