import ArcusCore
import CoreLocation
import UIKit
import OSLog

/// Process-lifetime location authority, available before the weather store can open.
@MainActor
final class LocationPresenceRuntime: PendingLocationUploadDraining {
    static let shared = LocationPresenceRuntime()

    let provider: LocationProvider
    let pusher: LocationSnapshotPusher
    let manager: LocationManager
    let enrichment: LocationPresenceEnrichment
    let contextResolver: LocationContextResolver
    private let admission: LocationPresenceAdmission
    private let protectedDataAvailable: @MainActor @Sendable () -> Bool
    private let waitForScheduledDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void

    private convenience init() {
        let provider = LocationProvider(snapshotCache: LocationSnapshotCache())
        let http = URLSessionHTTPClient(observer: LastGlobalSuccessHTTPObserver(), urlCache: .skyAwareCache)
        let client = NwsHttpClient(http: http)
        let baseURL = ArcusSignalConfiguration.baseURL()
        let pusher = LocationSnapshotPusher(
            locationUploader: HTTPLocationSnapshotUploader(
                baseURL: baseURL, http: http, protocolVersion: .geographyInvalidatingV4
            ),
            preferenceUploader: HTTPDevicePreferenceSyncUploader(baseURL: baseURL, http: http)
        )
        self.init(provider: provider, nwsClient: client, pusher: pusher, contextCache: DurableLocationContextCache())
    }

    init(provider: LocationProvider, nwsClient: any NwsClient, pusher: LocationSnapshotPusher,
         contextCache: any DurableLocationContextCaching = NoOpDurableLocationContextCache(),
         manager coreLocation: CLLocationManager = CLLocationManager(),
         foregroundUpdates: @escaping LocationManager.ForegroundUpdates = LocationManager.liveForegroundUpdates,
         admissionNow: @escaping @MainActor @Sendable () -> Date = { .now },
         waitForScheduledDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
             try await ContinuousClock().sleep(until: $0)
         },
         protectedDataAvailable: @escaping @MainActor @Sendable () -> Bool = {
             LocationPresenceRuntime.canAccessLocationStorage()
         }) {
        self.protectedDataAvailable = protectedDataAvailable
        self.waitForScheduledDeadline = waitForScheduledDeadline
        self.provider = provider
        self.pusher = pusher
        let client = makeLocationClient(provider: provider)
        let fence = LocationEnrichmentFence()
        let grid = GridPointProvider(client: nwsClient, repo: NwsMetadataRepo(),
                                     observationAuthority: provider.observationAuthority, fence: fence)
        let enrichment = LocationPresenceEnrichment(client: client, uploader: pusher, cache: contextCache,
                                                   grid: grid, fence: fence)
        self.enrichment = enrichment
        let admission = LocationPresenceAdmission(
            provider: provider, foreground: BackgroundPresenceEnqueuer(pusher: pusher),
            background: BackgroundPresenceEnqueuer(pusher: pusher), now: admissionNow,
            evidenceCutoff: { pusher.minimumLocationObservationTimestamp }
        )
        self.admission = admission
        pusher.setPresenceApplicability { context in
            guard fence.permitsLocalEvidence(capturedAt: context.capturedAt) else { return false }
            let authority = provider.observationAuthority
            guard let latest = authority.withLatest({ $0 }), latest.timestamp > context.capturedAt else { return true }
            guard latest.h3Cell == context.h3Cell else { return false }
            let known = await grid.acceptedGrid(for: latest)
            guard fence.permitsLocalEvidence(capturedAt: context.capturedAt) else { return false }
            return authority.withLatest { current in
                guard let current, current.timestamp > context.capturedAt else { return true }
                guard current.h3Cell == context.h3Cell else { return false }
                guard current.hasSameObservation(as: latest), let known else { return true }
                return (context.county == nil || known.countyCode == nil || context.county == known.countyCode)
                    && (context.forecastZone == nil || known.forecastZone == nil || context.forecastZone == known.forecastZone)
                    && (context.fireZone == nil || known.fireZone == nil || context.fireZone == known.fireZone)
            }
        }
        let manager = LocationManager(
            manager: coreLocation,
            onUpdate: { await admission.accept($0, source: .foregroundLocationChange).acceptance },
            onBackgroundUpdate: {
                guard await protectedDataAvailable(), !Task.isCancelled else { return .rejected }
                let source: LocationUploadSource = BackgroundRefreshExecutionContext.current == nil
                    ? .backgroundLocationChange : .backgroundRefresh
                return await admission.accept($0, source: source).acceptance
            },
            foregroundUpdates: foregroundUpdates,
            foregroundEvidenceNotBefore: { fence.localEvidenceNotBefore }
        )
        self.manager = manager
        enrichment.observeAuthorization(manager.authStatus, manager.accuracyAuthorization)
        manager.onOperationalAuthorizationChange = { status, accuracy in
            enrichment.observeAuthorization(status, accuracy)
        }
        contextResolver = LocationContextResolver(
            locationClient: client, locationProvider: provider, gridPointProvider: grid,
            authorizationStatusProvider: { await manager.authStatus },
            authorizationRequester: { await manager.checkLocationAuthorization(isActive: $0) },
            refreshCurrentLocation: { await manager.refreshCurrentLocation(timeout: $0) }
        )
        manager.onForegroundRecovery = { [weak self] eligible in
            guard let self else { return }
            _ = await self.reconcile(source: .foregroundLocationChange, isEligible: eligible)
        }
        manager.setForegroundLocationSink { [weak self] update in
            guard let self else { return .rejected }
            return await self.acceptForegroundUpdate(update)
        }
        manager.onForegroundRetirement = { enrichment.retireForegroundWork() }
        manager.onBackgroundRecovery = { [weak self] in
            guard let self else { return }
            _ = await self.reconcile(source: .backgroundLocationChange, isEligible: {
                self.manager.permitsPresenceRecovery(backgroundFix: true)
            })
        }
    }

    private func acceptForegroundUpdate(_ update: LocationUpdate) async -> LocationAcceptance {
        let revision = manager.foregroundWorkRevision
        let result = await admission.accept(update, source: .foregroundLocationChange)
        guard result.acceptance == .accepted || result.retention == .retained else { return result.acceptance }
        let eligible: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.protectedDataAvailable()
                && self.manager.permitsForegroundWork(revision: revision)
        }
        if let snapshot = await provider.snapshot(), eligible(), !Task.isCancelled {
            enrichment.offer(snapshot, source: .foregroundLocationChange,
                             eligibleForDelivery: admission.canEnrich(snapshot), drain: { [pusher] in
                await LocationSnapshotPusher.$executionIsEligible.withValue(eligible) {
                    await pusher.drainPendingUploads()
                }
            })
        }
        return result.acceptance
    }

    static func canAccessLocationStorage(
        deviceUnlocked: () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        existingIdentityReadable: () -> Bool = InstallationIdentityStore.hasReadableExistingIdentity
    ) -> Bool {
        // An ordinary relock does not withdraw after-first-unlock storage access.
        deviceUnlocked() || existingIdentityReadable()
    }

    func evaluateScheduledWatch(using engine: WatchEngine, snapshot: LocationSnapshot, alerts: [AlertDTO]) async -> Bool {
        await BackgroundLocationChangeHandler.evaluateWatch(using: engine, snapshot: snapshot, alerts: alerts,
                                                           allowsDelivery: {
            await self.permitsScheduledWatch(at: snapshot)
        })
    }

    private func permitsScheduledWatch(at snapshot: LocationSnapshot) -> Bool {
        manager.permitsPresenceRecovery(backgroundFix: true) && enrichment.canUseObservation(snapshot)
            && provider.observationAuthority.withLatest { $0?.hasSameObservation(as: snapshot) == true }
    }

    func restoreBackgroundMonitoring() {
        manager.updateMode(for: .background)
    }

    private func reconcile(
        source: LocationUploadSource,
        budget: PendingLocationUploadDrainBudget? = nil,
        isEligible: @escaping @MainActor @Sendable () -> Bool
    ) async -> PendingLocationUploadDrainOutcome {
        let grantAvailable: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.protectedDataAvailable()
                && (budget.map { ContinuousClock.now < $0.deadline } ?? true)
        }
        let eligible: @MainActor @Sendable () -> Bool = { grantAvailable() && isEligible() }
        guard grantAvailable() else { return .remaining }
        // Scheduled preference reconciliation must still publish revocation. The pusher
        // independently checks authorization before admitting any location transport.
        guard isEligible() else {
            return await LocationSnapshotPusher.$executionIsEligible.withValue(grantAvailable) {
                await drainPresence(if: budget != nil, budget: budget, eligible: grantAvailable) ?? .remaining
            }
        }
        return await LocationSnapshotPusher.$executionIsEligible.withValue(eligible) {
            let snapshot = await provider.snapshot()
            guard eligible() else { return .remaining }
            let maximumAge = source == .backgroundRefresh
                ? BackgroundLocationContextReusePolicy.maximumReuseAge : 60 * 60
            if let snapshot, enrichment.canUseObservation(snapshot),
               (0...maximumAge).contains(Date.now.timeIntervalSince(snapshot.timestamp)) {
                _ = await admission.admit(snapshot, source: source, isEligible: eligible)
            }

            guard eligible() else { return .remaining }
            // Spend at most one scheduled quota. Applicable durable work must
            // not wait for the independent /points lookup to return.
            let hasBudget = budget != nil
            let shouldDrainImmediately = hasBudget ? await pusher.hasRecoverableUploads() : true
            async let immediate = drainPresence(if: shouldDrainImmediately, budget: budget, eligible: eligible)
            let upgraded = await enrichment.reconcile(snapshot, source: source,
                                                       eligibleForDelivery: snapshot.map(admission.canEnrich) ?? false,
                                                       maximumAge: maximumAge, isEligible: eligible)
            let firstOutcome = await immediate
            guard eligible() else { return .remaining }
            if let budget {
                if let firstOutcome {
                    return await pusher.hasRecoverableUploads() ? .remaining : firstOutcome
                }
                return await drainPresence(if: true, budget: budget, eligible: eligible) ?? .remaining
            }
            if upgraded { await pusher.drainPendingUploads() }
            return .drained
        }
    }

    private func drainPresence(
        if allowed: Bool, budget: PendingLocationUploadDrainBudget?,
        eligible: @MainActor @Sendable () -> Bool
    ) async -> PendingLocationUploadDrainOutcome? {
        guard allowed, eligible() else { return nil }
        if let budget {
            guard budget.uploadQuota > 0 else { return .remaining }
            guard await pusher.hasRecoverableUploads() else { return .drained }
            guard eligible() else { return .remaining }
            return await pusher.drainPendingUploads(using: budget)
        }
        await pusher.drainPendingUploads()
        return .drained
    }

    func drainPendingUploads() async {
        _ = await drainPendingUploads(using: .init(uploadQuota: 1, deadline: .now + .seconds(5)))
    }

    func drainPendingUploads(using budget: PendingLocationUploadDrainBudget) async -> PendingLocationUploadDrainOutcome {
        await Self.withScheduledGrant(protectedDataAvailable: protectedDataAvailable, budget: budget,
                                      waitForDeadline: waitForScheduledDeadline) {
            await self.reconcile(source: .backgroundRefresh, budget: budget, isEligible: {
                self.manager.permitsPresenceRecovery(backgroundFix: false)
            })
        }
    }

    static func drainScheduledPresence(
        using drainer: any PendingLocationUploadDraining,
        protectedDataAvailable: @MainActor @Sendable () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        budget: PendingLocationUploadDrainBudget = .init(uploadQuota: 1, deadline: .now + .seconds(5)),
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) async -> PendingLocationUploadDrainOutcome {
        await withScheduledGrant(protectedDataAvailable: protectedDataAvailable, budget: budget,
                                 waitForDeadline: waitForDeadline) {
            await drainer.drainPendingUploads(using: budget)
        }
    }

    private static func withScheduledGrant(
        protectedDataAvailable: @MainActor @Sendable () -> Bool,
        budget: PendingLocationUploadDrainBudget,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        },
        operation: @escaping @Sendable () async -> PendingLocationUploadDrainOutcome
    ) async -> PendingLocationUploadDrainOutcome {
        guard !Task.isCancelled, protectedDataAvailable(), ContinuousClock.now < budget.deadline else {
            return .remaining
        }
        return await withTaskGroup(of: PendingLocationUploadDrainOutcome.self) { group in
            group.addTask {
                await InstallationEnrollmentCoordinator.$requiresExistingEnrollment.withValue(true) {
                    await LocationSnapshotPusher.$callerOwnsDrain.withValue(true) { await operation() }
                }
            }
            group.addTask {
                try? await waitForDeadline(budget.deadline)
                return .remaining
            }
            let outcome = await group.next() ?? .remaining
            group.cancelAll()
            return outcome
        }
    }

    /// No weather context or Home ingestion is needed for admission.
    static func acceptBackgroundUpdate(
        _ update: LocationUpdate,
        provider: LocationProvider,
        enqueuer: any LocationPresenceEnqueuing,
        now: Date = .now
    ) async -> LocationAcceptance {
        await LocationPresenceAdmission(provider: provider, foreground: enqueuer, background: enqueuer,
            now: { now }).accept(update, source: .backgroundLocationChange).acceptance
    }
}

/// One process-owned cadence authority. The pusher remains the durable consent authority.
@MainActor
final class LocationPresenceAdmission {
    enum Retention: Equatable { case notAttempted, retained, failed }
    struct Result {
        let acceptance: LocationAcceptance
        let retention: Retention
    }
    private let logger = Logger.locationPushPusher
    private let provider: LocationProvider
    private let foreground: any LocationPresenceEnqueuing
    private let background: any LocationPresenceEnqueuing
    private let now: @MainActor @Sendable () -> Date
    private var attempt: (snapshot: LocationSnapshot, at: Date, failed: Bool)?
    private var inFlight: Set<Date> = []
    private let evidenceCutoff: @MainActor @Sendable () -> Date?
    private var previousCutoff: Date?
    private let onObservation: @MainActor @Sendable (LocationSnapshot, LocationUploadSource, Bool) -> Void

    init(provider: LocationProvider, foreground: any LocationPresenceEnqueuing,
         background: any LocationPresenceEnqueuing,
         now: @escaping @MainActor @Sendable () -> Date = { .now },
         evidenceCutoff: @escaping @MainActor @Sendable () -> Date? = { nil },
         onObservation: @escaping @MainActor @Sendable (LocationSnapshot, LocationUploadSource, Bool) -> Void = { _, _, _ in }) {
        self.provider = provider
        self.foreground = foreground
        self.background = background
        self.now = now
        self.evidenceCutoff = evidenceCutoff
        self.onObservation = onObservation
    }

    func accept(_ update: LocationUpdate, source: LocationUploadSource) async -> Result {
        guard await LocationSnapshotPusher.executionIsEligible(), !Task.isCancelled else {
            return .init(acceptance: .rejected, retention: .notAttempted)
        }
        if source == .backgroundLocationChange || source == .backgroundRefresh {
            let age = now().timeIntervalSince(update.timestamp)
            guard age >= 0, age <= 300 else {
                logger.debug("Presence stage=rejected reason=background_freshness")
                return .init(acceptance: .rejected, retention: .notAttempted)
            }
        }
        let acceptance = await provider.send(update: update)
        guard await LocationSnapshotPusher.executionIsEligible(), !Task.isCancelled,
              acceptance == .accepted || (acceptance == .redundant && attempt?.failed == true),
              let snapshot = await provider.snapshot(),
              snapshot.timestamp == update.timestamp || (acceptance == .redundant && attempt?.failed == true) else {
            return .init(acceptance: acceptance, retention: .notAttempted)
        }
        LocationEnrichmentDiagnostics.record("admission_started",
            token: LocationEnrichmentDiagnostics.token(h3: snapshot.h3Cell, capturedAt: snapshot.timestamp),
            source: source.rawValue)
        let retention = await admit(snapshot, source: source)
        let eligible = retention != .failed && (evidenceCutoff().map { snapshot.timestamp >= $0 } ?? true)
        onObservation(snapshot, source, eligible)
        return .init(acceptance: acceptance, retention: retention)
    }

    func retryForegroundAdmission(
        isEligible: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async {
        guard isEligible(), let snapshot = await provider.snapshot(), isEligible() else { return }
        let retention = await admit(snapshot, source: .foregroundLocationChange, isEligible: isEligible)
        if isEligible() {
            let eligible = retention != .failed && (evidenceCutoff().map { snapshot.timestamp >= $0 } ?? true)
            onObservation(snapshot, .foregroundLocationChange, eligible)
        }
    }

    func canEnrich(_ snapshot: LocationSnapshot) -> Bool {
        !(attempt?.snapshot.hasSameObservation(as: snapshot) == true && attempt?.failed == true)
            && (evidenceCutoff().map { snapshot.timestamp >= $0 } ?? true)
    }

    func admit(_ snapshot: LocationSnapshot, source: LocationUploadSource,
               isEligible: (@MainActor @Sendable () -> Bool)? = nil) async -> Retention {
        var reason = "ineligible_execution"
        defer {
            logger.debug("Presence stage=admission_result reason=\(reason, privacy: .public) source=\(source.rawValue, privacy: .public)")
        }
        guard isEligible?() ?? true else { return .notAttempted }
        let time = now()
        let cutoff = evidenceCutoff()
        if cutoff != previousCutoff { attempt = nil; previousCutoff = cutoff }
        reason = "evidence_cutoff"
        guard cutoff.map({ snapshot.timestamp >= $0 }) ?? true else { return .notAttempted }
        reason = "missing_spatial_identity_or_in_flight"
        guard snapshot.h3Cell != nil, !inFlight.contains(snapshot.timestamp) else { return .notAttempted }
        if let previous = attempt {
            reason = "older_than_admission"
            guard snapshot.timestamp >= previous.snapshot.timestamp else { return .notAttempted }
            if snapshot.h3Cell == previous.snapshot.h3Cell {
                let elapsed = time.timeIntervalSince(previous.at)
                reason = previous.failed ? "retry_cadence" : "same_cell_cadence"
                guard previous.failed ? elapsed >= 30 :
                    (snapshot.timestamp > previous.snapshot.timestamp && elapsed >= 300) else { return .notAttempted }
            }
        }
        attempt = (snapshot, time, false)
        inFlight.insert(snapshot.timestamp)
        defer { inFlight.remove(snapshot.timestamp) }
        let enqueuer = source == .foregroundLocationChange ? foreground : background
        let retained: Bool
        if source == .foregroundLocationChange, let isEligible {
            retained = await enqueuer.enqueueForegroundPresence(snapshot, isEligible: isEligible)
        } else {
            retained = await enqueuer.enqueuePresence(snapshot, source: source, reason: .locationChanged)
        }
        if attempt?.snapshot.hasSameObservation(as: snapshot) == true, attempt?.at == time {
            attempt?.failed = !retained
        }
        reason = retained ? "durably_retained" : "retention_failed"
        return retained ? .retained : .failed
    }
}

struct ForegroundPresenceEnqueuer: LocationPresenceEnqueuing {
    let pusher: LocationSnapshotPusher
    func enqueuePresence(_ observation: LocationSnapshot, source: LocationUploadSource,
                         reason: LocationUploadReason) async -> Bool {
        let retained = await pusher.retainPresence(observation, source: source)
        if retained { Task { await pusher.drainPendingUploads() } }
        return retained
    }
    /// Activation owns its drain task so phase retirement cancels preparation and transport.
    func enqueueForegroundPresence(_ observation: LocationSnapshot,
        isEligible: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard await isEligible() else { return false }
        return await pusher.retainPresence(observation, source: .foregroundLocationChange)
    }
}

struct BackgroundPresenceEnqueuer: LocationPresenceEnqueuing {
    let pusher: LocationSnapshotPusher
    func enqueuePresence(_ observation: LocationSnapshot, source: LocationUploadSource,
                         reason: LocationUploadReason) async -> Bool {
        await pusher.retainPresence(observation, source: source)
    }
}

/// Bounds the delivery to the OS grant. Expiration cancels work; the outbox retains intent.
@MainActor
final class BackgroundPresenceDelivery {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var task: Task<LocationAcceptance, Never>?
    private var expired = false
    private let end: @MainActor (UIBackgroundTaskIdentifier) -> Void

    private init(end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void) { self.end = end }

    static func run(
        begin: @MainActor (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { expire in
            UIApplication.shared.beginBackgroundTask(withName: "Location presence", expirationHandler: expire)
        },
        end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) },
        operation: @escaping @Sendable () async -> LocationAcceptance
    ) async -> LocationAcceptance {
        let delivery = BackgroundPresenceDelivery(end: end)
        delivery.identifier = begin {
            delivery.expired = true
            delivery.task?.cancel()
            delivery.finish()
        }
        guard delivery.identifier != .invalid, !delivery.expired, !Task.isCancelled else {
            delivery.finish()
            return .rejected
        }
        let task = Task {
            let result = await operation()
            return Task.isCancelled ? LocationAcceptance.rejected : result
        }
        delivery.task = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        delivery.finish()
        return result
    }

    private func finish() {
        guard identifier != .invalid else { return }
        end(identifier)
        identifier = .invalid
    }
}
