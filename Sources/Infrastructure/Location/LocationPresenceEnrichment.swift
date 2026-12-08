import ArcusCore
import CoreLocation
import Foundation
import Synchronization

/// Transport reuse and durable admission share the same authorization/consent revision.
final class LocationEnrichmentFence: Sendable {
    struct Revision: Equatable, Sendable {
        var operational: UInt64 = 0
        var precision: UInt64 = 0
    }

    private struct State {
        var revision = Revision()
        var precisionNotBefore: Date?
    }

    private let state = Mutex(State())
    var current: Revision { state.withLock { $0.revision } }
    var localEvidenceNotBefore: Date? { state.withLock { $0.precisionNotBefore } }

    func permitsTransport(revision: Revision, capturedAt: Date?) -> Bool {
        state.withLock { state in
            state.revision == revision &&
                (state.precisionNotBefore.map { cutoff in capturedAt.map { $0 >= cutoff } ?? false } ?? true)
        }
    }

    func permitsLocalEvidence(capturedAt: Date) -> Bool {
        state.withLock { $0.precisionNotBefore.map { capturedAt >= $0 } ?? true }
    }

    func advance(at date: Date, invalidatingPrecision: Bool) {
        state.withLock {
            $0.revision.operational &+= 1
            if invalidatingPrecision {
                $0.revision.precision &+= 1
                $0.precisionNotBefore = max($0.precisionNotBefore ?? .distantPast, date)
            }
        }
    }
}

/// Joins accepted observations with applicable NWS evidence and the existing outbox.
@MainActor
final class LocationPresenceEnrichment {
    private struct Offer {
        let id = UUID()
        let snapshot: LocationSnapshot
        let source: LocationUploadSource
        let mayDeliver: Bool
        let revision: LocationEnrichmentFence.Revision
    }

    private let client: LocationClient
    private let uploader: any LocationUploadCoordinating
    private let cache: any DurableLocationContextCaching
    private let grid: GridPointProvider?
    private var authorization: (CLAuthorizationStatus, CLAccuracyAuthorization?)?
    var isResolving: Bool { worker != nil }
    private var sharingSuppressed = false
    private let fence: LocationEnrichmentFence
    private var revision: LocationEnrichmentFence.Revision { fence.current }
    private var pending: Offer?
    private var worker: Task<Void, Never>?
    private var workerID: UUID?
    private var foregroundDrain: Task<Void, Never>?
    private var pendingForegroundDrain: (@Sendable () async -> Void)?
    private var retained: LocationContext?
    private var retaining: (id: UUID, context: LocationContext)?

    init(client: LocationClient, uploader: any LocationUploadCoordinating, cache: any DurableLocationContextCaching,
         grid: GridPointProvider? = nil, fence: LocationEnrichmentFence = LocationEnrichmentFence()) {
        self.client = client
        self.uploader = uploader
        self.cache = cache
        self.grid = grid
        self.fence = fence
    }

    func observeAuthorization(_ status: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization?) {
        let changed = authorization.map { $0.0 != status || $0.1 != accuracy } ?? false
        authorization = (status, accuracy)
        if changed {
            invalidate(at: .now)
        }
    }

    func captureSharingChange(enabled: Bool, at date: Date) {
        sharingSuppressed = !enabled
        invalidate(at: date, invalidatingPrecision: false)
    }

    func invalidate(at date: Date, invalidatingPrecision: Bool = true) {
        fence.advance(at: date, invalidatingPrecision: invalidatingPrecision)
        pending = nil
        retained = nil
        retaining = nil
        if invalidatingPrecision {
            cache.invalidate()
        } else {
            cache.completePresenceEnrichment(matching: nil)
        }
        uploader.invalidateLocationEvidence(at: date)
    }

    func offer(_ snapshot: LocationSnapshot, source: LocationUploadSource, eligibleForDelivery: Bool = true,
               drain: (@Sendable () async -> Void)? = nil) {
        guard let grid, isCurrent(snapshot), allowsLocalEvidence(snapshot),
              pending.map({ snapshot.timestamp >= $0.snapshot.timestamp }) ?? true else { return }
        pending = Offer(snapshot: snapshot, source: source,
                        mayDeliver: eligibleForDelivery && allowsPresence(snapshot), revision: revision)
        requestForegroundDrain(drain)
        guard worker == nil else { return }
        let id = UUID()
        workerID = id
        worker = Task {
            defer {
                if self.workerID == id { self.worker = nil; self.workerID = nil }
            }
            while !Task.isCancelled, let offer = self.pending {
                self.pending = nil
                let upgraded = await self.resolve(
                    offer, using: grid, ownsDelivery: drain != nil, coalescesForegroundOffers: true
                )
                if upgraded, !Task.isCancelled { self.requestForegroundDrain(drain) }
            }
        }
    }

    private func requestForegroundDrain(_ drain: (@Sendable () async -> Void)?) {
        guard let drain else { return }
        pendingForegroundDrain = drain
        guard foregroundDrain == nil else { return }
        foregroundDrain = Task {
            while !Task.isCancelled, let next = self.pendingForegroundDrain {
                self.pendingForegroundDrain = nil
                await next()
            }
            self.foregroundDrain = nil
            // A foreground return can request work while the canceled transport unwinds.
            self.requestForegroundDrain(self.pendingForegroundDrain)
        }
    }

    func retireForegroundWork() {
        pendingForegroundDrain = nil
        foregroundDrain?.cancel()
        pending = nil
        workerID = nil
        worker?.cancel()
        worker = nil
    }

    /// Runs within the caller's grant. A canceled lookup can be reconstructed from accepted evidence.
    func reconcile(_ snapshot: LocationSnapshot?, source: LocationUploadSource,
                   eligibleForDelivery: Bool, maximumAge: TimeInterval,
                   isEligible: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard isEligible() else { return false }
        if let context = cache.loadPendingEnrichment(),
           snapshot.map({ $0.hasSameObservation(as: context.snapshot) }) ?? true,
           (0...maximumAge).contains(Date.now.timeIntervalSince(context.snapshot.timestamp)) {
            return await retain(context, source: source, reason: .locationResolved,
                                waitForDelivery: false, ownsDelivery: true)
        }
        guard let snapshot, let grid, (0...maximumAge).contains(Date.now.timeIntervalSince(snapshot.timestamp)) else {
            return false
        }
        return await resolve(Offer(snapshot: snapshot, source: source, mayDeliver: eligibleForDelivery, revision: revision),
                      using: grid, ownsDelivery: true, isEligible: isEligible)
    }

    private func resolve(_ offer: Offer, using grid: GridPointProvider, ownsDelivery: Bool,
                         coalescesForegroundOffers: Bool = false,
                         isEligible: @MainActor @Sendable () -> Bool = { true }) async -> Bool {
        let snapshot = offer.snapshot
        guard !Task.isCancelled, isEligible(), isCurrent(snapshot), allowsLocalEvidence(snapshot), offer.revision == revision else { return false }
        let metadata = await grid.resolveGridPoint(for: snapshot.coordinates, capturedAt: snapshot.timestamp,
                                                   expectedRevision: offer.revision)
        // A newer equivalent foreground offer can use the response, but not the prior capture.
        let candidate = (coalescesForegroundOffers ? pending : nil) ?? offer
        let selected = candidate.snapshot
        guard !Task.isCancelled, isEligible(), candidate.revision == revision, offer.revision == candidate.revision,
              isCurrent(selected), allowsLocalEvidence(selected) else { return false }
        let resolved = selected.hasSameObservation(as: snapshot) ? metadata : await grid.acceptedGrid(for: selected)
        guard !Task.isCancelled, isEligible(), let resolved, let h3 = selected.h3Cell, isCurrent(selected),
              candidate.revision == revision else { return false }
        if pending?.id == candidate.id { pending = nil }
        let context = LocationContext(snapshot: selected, h3Cell: h3, grid: resolved)
        if allowsPresence(selected), resolved.countyCode?.isEmpty == false, resolved.fireZone?.isEmpty == false {
            recordWeatherContext(context, needsPresenceEnrichment: true)
        }
        if candidate.mayDeliver {
            return await retain(context, source: candidate.source, reason: .locationChanged, waitForDelivery: false,
                         ownsDelivery: ownsDelivery)
        }
        return false
    }

    /// Non-starting read surface. The lookup and both checks are observation-scoped.
    func acceptedContext(maximumAge: TimeInterval = 5 * 60) async -> LocationContext? {
        guard let grid, let snapshot = await client.snapshot(), let h3 = snapshot.h3Cell,
              allowsLocalEvidence(snapshot), Date.now.timeIntervalSince(snapshot.timestamp) <= maximumAge else { return nil }
        let expectedRevision = revision
        guard let metadata = await grid.acceptedGrid(for: snapshot), isCurrent(snapshot),
              expectedRevision.precision == revision.precision, allowsLocalEvidence(snapshot),
              Date.now.timeIntervalSince(snapshot.timestamp) <= maximumAge else { return nil }
        return .init(snapshot: snapshot, h3Cell: h3, grid: metadata)
    }

    func recordWeatherContext(_ context: LocationContext, needsPresenceEnrichment: Bool) {
        guard isCurrent(context.snapshot), allowsLocalEvidence(context.snapshot) else { return }
        if needsPresenceEnrichment, allowsPresence(context.snapshot), !matchesEnrichment(context, retained) {
            cache.saveForPresenceEnrichment(context)
        } else {
            cache.save(context)
        }
    }

    func recoverCachedIntent(_ context: LocationContext, isPersistedObservation: Bool,
                             source: LocationUploadSource, reason: LocationUploadReason) async {
        if cache.requiresPresenceEnrichment || !isPersistedObservation {
            await retain(context, source: source, reason: reason)
        } else {
            await uploader.drainPendingUploads()
        }
    }

    @discardableResult
    func retain(_ context: LocationContext, source: LocationUploadSource, reason: LocationUploadReason,
                waitForDelivery: Bool = true, ownsDelivery: Bool = false) async -> Bool {
        let snapshot = context.snapshot
        let expectedRevision = revision
        guard !Task.isCancelled, allowsPresence(snapshot), isCurrent(snapshot) else { return false }
        // Explicit recovery can join the outbox's existing persistence/retry ordering.
        if !waitForDelivery, matchesEnrichment(context, retained) || matchesEnrichment(context, retaining?.context) {
            return false
        }
        let id = UUID()
        retaining = (id, context)
        defer { if retaining?.id == id { retaining = nil } }
        let authority = client.observationAuthority
        let didRetain = await LocationSnapshotPusher.$callerOwnsDrain.withValue(ownsDelivery) {
            await uploader.enqueueEnrichment(context, source: source, reason: reason,
                waitForDelivery: waitForDelivery, isCurrent: { [fence] in
                    fence.current == expectedRevision
                        && (authority?.withLatest { $0?.hasSameObservation(as: snapshot) ?? true } ?? true)
                })
        }
        guard didRetain, retaining?.id == id, expectedRevision == revision,
              allowsPresence(snapshot), isCurrent(snapshot) else { return false }
        retained = context
        cache.completePresenceEnrichment(matching: context)
        return true
    }

    private func matchesEnrichment(_ context: LocationContext, _ other: LocationContext?) -> Bool {
        other.map { $0.snapshot.hasSameObservation(as: context.snapshot) && $0.grid == context.grid } ?? false
    }

    private func isCurrent(_ snapshot: LocationSnapshot) -> Bool {
        client.observationAuthority?.withLatest { $0?.hasSameObservation(as: snapshot) ?? true } ?? true
    }

    func canUseObservation(_ snapshot: LocationSnapshot) -> Bool {
        isCurrent(snapshot) && allowsLocalEvidence(snapshot)
    }

    private func allowsLocalEvidence(_ snapshot: LocationSnapshot) -> Bool {
        guard let (status, accuracy) = authorization else { return true }
        return status.isLocationAuthorized && accuracy == .fullAccuracy
            && fence.permitsLocalEvidence(capturedAt: snapshot.timestamp)
    }

    private func allowsPresence(_ snapshot: LocationSnapshot) -> Bool {
        !sharingSuppressed && uploader.isLocationSharingEnabled
            && (authorization.map { $0.0.isLocationAuthorized && $0.1 == .fullAccuracy } ?? true)
            && fence.permitsLocalEvidence(capturedAt: snapshot.timestamp)
            && (uploader.minimumLocationObservationTimestamp.map { snapshot.timestamp >= $0 } ?? true)
    }
}
