//
//  LocationProvider.swift
//  SkyAware
//
//  Created by Justin Rooks on 10/6/25.
//

import Foundation
import CoreLocation
import OSLog
import Synchronization

// MARK: Supporting Structs
struct LocationUpdate: Sendable {
    let coordinates: CLLocationCoordinate2D
    let timestamp: Date
    let accuracy: CLLocationAccuracy
    let forceAcceptance: Bool
    let foregroundActivation: ForegroundLocationActivation?

    init(
        coordinates: CLLocationCoordinate2D,
        timestamp: Date,
        accuracy: CLLocationAccuracy,
        forceAcceptance: Bool = false,
        foregroundActivation: ForegroundLocationActivation? = nil
    ) {
        self.coordinates = coordinates
        self.timestamp = timestamp
        self.accuracy = accuracy
        self.forceAcceptance = forceAcceptance
        self.foregroundActivation = foregroundActivation
    }
}

/// Serializes retirement of a foreground activation with acceptance of an already queued fix.
final class ForegroundLocationActivation: Sendable {
    let startedAt: Date
    let evidenceNotBefore: Date?
    private let active = Mutex(true)

    init(startedAt: Date, evidenceNotBefore: Date?) {
        self.startedAt = startedAt
        self.evidenceNotBefore = evidenceNotBefore
    }

    func retire() {
        active.withLock { $0 = false }
    }

    fileprivate func admits(capturedAt: Date) -> Bool {
        active.withLock { $0 && (evidenceNotBefore.map { capturedAt >= $0 } ?? true) }
    }

    fileprivate func commitIfActive(_ commit: () -> Void) -> Bool {
        active.withLock { active in
            guard active else { return false }
            commit()
            return true
        }
    }
}

struct LocationSnapshot: Sendable, Equatable {
    struct ResolvedPlacemark: Sendable, Equatable {
        let name: String
        let observedAt: Date
        let latitude: Double
        let longitude: Double

        var coordinates: CLLocationCoordinate2D {
            .init(latitude: latitude, longitude: longitude)
        }

        // 0.1 statute mile, for interim Today presentation only.
        static let presentationRadiusMeters = 160.9344
    }

    let coordinates: CLLocationCoordinate2D
    let timestamp: Date
    let accuracy: CLLocationAccuracy
    /// “City, ST” or “County, ST” etc. Keep it short and cached.
    var placemarkSummary: String?
    /// Hex-encoded H3 cell id used for coarse server-side location bucketing.
    var h3Cell: Int64?
    /// Process-local continuity from accepted captures. Excluded from observation identity and persistence.
    fileprivate(set) var stationarySince: Date? = nil
    /// Process-local bounds for display history. Cell continuity never establishes point applicability.
    fileprivate(set) var reassessmentCellSince: Date? = nil
    fileprivate(set) var previousPlacemarkWhileResolving: ResolvedPlacemark? = nil
    /// Only a matching process-local resolution can establish the source capture for historical display.
    fileprivate var placemarkSourceCapture: Date? = nil

    var withoutPlacemark: Self {
        var observation = self
        observation.placemarkSummary = nil
        observation.previousPlacemarkWhileResolving = nil
        observation.placemarkSourceCapture = nil
        return observation
    }

    func hasSamePoint(as other: LocationSnapshot) -> Bool {
        coordinates.latitude == other.coordinates.latitude &&
        coordinates.longitude == other.coordinates.longitude && h3Cell == other.h3Cell
    }

    /// Derived display metadata is deliberately excluded from observation identity.
    func hasSameObservation(as other: LocationSnapshot) -> Bool {
        hasSamePoint(as: other) && timestamp == other.timestamp && accuracy == other.accuracy
    }

    static func == (lhs: LocationSnapshot, rhs: LocationSnapshot) -> Bool {
        lhs.coordinates.latitude == rhs.coordinates.latitude &&
        lhs.coordinates.longitude == rhs.coordinates.longitude &&
        lhs.timestamp == rhs.timestamp &&
        lhs.accuracy == rhs.accuracy &&
        lhs.placemarkSummary == rhs.placemarkSummary &&
        lhs.h3Cell == rhs.h3Cell &&
        lhs.previousPlacemarkWhileResolving == rhs.previousPlacemarkWhileResolving
    }
}

enum LocationAcceptance: Sendable, Equatable {
    case accepted
    /// Duplicate or intentionally throttled by the movement/time policy; no new evidence was stored.
    case redundant
    case rejected
}

typealias LocationSink = @Sendable (LocationUpdate) async -> LocationAcceptance

struct LocationClient: Sendable {
    let snapshot: @Sendable () async -> LocationSnapshot?
    let updates: @Sendable () async-> AsyncStream<LocationSnapshot>
    let observationAuthority: LocationObservationAuthority?

    init(
        snapshot: @escaping @Sendable () async -> LocationSnapshot?,
        updates: @escaping @Sendable () async -> AsyncStream<LocationSnapshot>,
        observationAuthority: LocationObservationAuthority? = nil
    ) {
        self.snapshot = snapshot
        self.updates = updates
        self.observationAuthority = observationAuthority
    }
}

/// Serializes accepting an observation with a dependent synchronous commit.
final class LocationObservationAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: LocationSnapshot?

    init(_ latest: LocationSnapshot?) {
        self.latest = latest
    }

    @discardableResult
    fileprivate func accept(_ snapshot: LocationSnapshot, during activation: ForegroundLocationActivation? = nil) -> Bool {
        lock.withLock {
            if let activation {
                // Take the observation lock first so retiring foreground work never waits for a dependent commit.
                return activation.commitIfActive { latest = snapshot }
            }
            latest = snapshot
            return true
        }
    }

    func withLatest<T>(_ body: (LocationSnapshot?) throws -> T) rethrows -> T {
        try lock.withLock { try body(latest) }
    }
}

func makeLocationClient(provider: LocationProvider) -> LocationClient {
    .init(
        snapshot: { await provider.snapshot() },
        updates: { await provider.updates() },
        observationAuthority: provider.observationAuthority
    )
}

// MARK: LocationProvider Actor

actor LocationProvider {
    private static let cachedSnapshotMaxAge: TimeInterval = 60 * 60
    private static let foregroundActivationReuseAge: TimeInterval = 15

    nonisolated let observationAuthority: LocationObservationAuthority
    private var lastSnapshot: LocationSnapshot? { observationAuthority.withLatest { $0 } }
    private var lastFreshLiveCaptureAt: Date?
    private var continuations: [UUID: AsyncStream<LocationSnapshot>.Continuation] = [:]

    private var placemarkWork: (id: UUID, observation: LocationSnapshot, task: Task<String, Error>)?
    private let geocoder: LocationGeocoding
    private let hasher: LocationHashing
    private let snapshotCache: LocationSnapshotCaching
    private let nowProvider: @Sendable () -> Date
    private let logger = Logger.locationProvider
    
    // Throttling
    private let throttle = LocationThrottleConfig()
    private lazy var distancePolicy = DistancePolicy(baseMeters: throttle.baseMeters)
    
    // Throttle metrics
    private var totalStreamEvents = 0
    private var acceptedCount = 0
    private var suppressedCount = 0
    
    init(
        geocoder: LocationGeocoding = CoreLocationGeocoder(),
        hasher: LocationHashing = SwiftyH3Hasher(),
        snapshotCache: LocationSnapshotCaching = NoOpLocationSnapshotCache(),
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.geocoder = geocoder
        self.hasher = hasher
        self.snapshotCache = snapshotCache
        self.nowProvider = nowProvider
        observationAuthority = LocationObservationAuthority(
            Self.restoredSnapshotIfFresh(snapshotCache.load(), hasher: hasher, nowProvider: nowProvider)
        )
    }

    func snapshot() async -> LocationSnapshot? { lastSnapshot }

    func updates() -> AsyncStream<LocationSnapshot> {
        AsyncStream { cont in
            if let lastSnapshot { cont.yield(lastSnapshot) }
            let id = UUID()
            continuations[id] = cont
            cont.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.removeContinuation(id: id)
                }
            }
        }
    }
    
    /// Consumes both streaming and SLC delegate events
    @discardableResult
    func send(update: LocationUpdate) -> LocationAcceptance {
        logger.debug("Presence stage=received")
        var outcome = "rejected"
        var reason = "invalid_or_out_of_order_observation"
        defer {
            logger.debug("Presence stage=\(outcome, privacy: .public) reason=\(reason, privacy: .public)")
        }
        totalStreamEvents &+= 1
        let receivedAt = nowProvider()
        // Force bypasses throttling only; it never bypasses observation validity or ordering.
        guard !Task.isCancelled, CLLocationCoordinate2DIsValid(update.coordinates),
              update.accuracy.isFinite, update.accuracy > 0,
              update.accuracy <= throttle.minAccuracy,
              update.timestamp.timeIntervalSince1970.isFinite,
              update.timestamp <= receivedAt,
              update.foregroundActivation?.admits(capturedAt: update.timestamp) ?? true,
              lastSnapshot.map({ update.timestamp >= $0.timestamp }) ?? true,
              let resolvedH3Cell = resolveH3Cell(for: update.coordinates) else {
            suppressedCount &+= 1
            return .rejected
        }
        if let lastSnapshot, update.timestamp == lastSnapshot.timestamp {
            suppressedCount &+= 1
            let identical = update.coordinates.latitude == lastSnapshot.coordinates.latitude &&
                update.coordinates.longitude == lastSnapshot.coordinates.longitude &&
                update.accuracy == lastSnapshot.accuracy
            outcome = identical ? "suppressed" : "rejected"
            reason = identical ? "duplicate_observation" : "conflicting_timestamp"
            return identical ? .redundant : .rejected
        }

        let oldestFreshCapture = receivedAt.addingTimeInterval(-Self.foregroundActivationReuseAge)
        if update.forceAcceptance || shouldAccept(update, oldestFreshCapture: oldestFreshCapture) {
            let previous = lastSnapshot
            var snap = LocationSnapshot(coordinates: update.coordinates,
                                        timestamp: update.timestamp,
                                        accuracy: update.accuracy,
                                        placemarkSummary: previous?.coordinates.latitude == update.coordinates.latitude &&
                                            previous?.coordinates.longitude == update.coordinates.longitude
                                            ? previous?.placemarkSummary
                                            : nil,
                                        h3Cell: resolvedH3Cell)
            // Reset on every movement, including fixes a presentation consumer has yet to observe.
            let stationarySince = previous?.hasSamePoint(as: snap) == true ? previous?.stationarySince : nil
            snap.stationarySince = stationarySince ?? snap.timestamp
            if let previous, previous.h3Cell == resolvedH3Cell {
                snap.reassessmentCellSince = previous.reassessmentCellSince ?? previous.timestamp
                if snap.placemarkSummary != nil {
                    snap.placemarkSourceCapture = previous.placemarkSourceCapture
                } else {
                    let history: LocationSnapshot.ResolvedPlacemark?
                    if let name = previous.placemarkSummary, let sourceCapture = previous.placemarkSourceCapture {
                        history = .init(name: name, observedAt: sourceCapture,
                                        latitude: previous.coordinates.latitude, longitude: previous.coordinates.longitude)
                    } else {
                        history = previous.previousPlacemarkWhileResolving
                    }
                    if let history, haversine(history.coordinates, snap.coordinates)
                        < LocationSnapshot.ResolvedPlacemark.presentationRadiusMeters {
                        snap.previousPlacemarkWhileResolving = history
                    }
                }
            } else {
                snap.reassessmentCellSince = snap.timestamp
            }
            guard observationAuthority.accept(snap, during: update.foregroundActivation) else {
                reason = "retired_foreground_activation"
                suppressedCount &+= 1
                return .rejected
            }
            outcome = "accepted"
            reason = "canonical_observation"
            acceptedCount &+= 1
            // Ordinary throttling can admit an older capture for continuity. Keep the fresh evidence separately.
            if update.timestamp >= oldestFreshCapture {
                lastFreshLiveCaptureAt = update.timestamp
            }
            LocationEnrichmentDiagnostics.begin(snap)
            persistAndYieldSnapshot(snap, reason: "accepted-update")
            
            // 3) Reverse geocode – fire-and-forget
            Task { _ = await ensurePlacemark(for: snap) }
            return .accepted
        } else {
            outcome = "suppressed"
            reason = "observation_throttle"
            suppressedCount &+= 1
            return .redundant
        }
    }
    
    // MARK: - Placemark/Geocoding
    
    /// Enrich only the supplied observation; a newer accepted fix remains independently owned.
    func ensurePlacemark(for observation: LocationSnapshot, timeout: Double = 8, refreshDisplay: Bool = false) async -> LocationSnapshot {
        guard let current = lastSnapshot, current.hasSameObservation(as: observation) else {
            return observation
        }
        if !refreshDisplay, current.placemarkSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return current
        }

        let work: (id: UUID, observation: LocationSnapshot, task: Task<String, Error>)
        if let pending = placemarkWork, pending.observation.hasSameObservation(as: observation) {
            work = pending
        } else {
            placemarkWork?.task.cancel()
            let geocoder = self.geocoder
            work = (UUID(), observation, Task {
                try await withTimeout(timeout: timeout) {
                    try await geocoder.reverseGeocode(observation.coordinates)
                }
            })
            placemarkWork = work
        }
        let place = try? await work.task.value
        if placemarkWork?.id == work.id {
            placemarkWork = nil
            if let place { applyPlacemark(place, to: observation) }
            retirePreviousPlacemark(for: observation)
        }
        return lastSnapshot.flatMap { $0.hasSameObservation(as: observation) ? $0 : nil } ?? observation
    }

    // MARK: Placemark Helpers
    func updatePlacemarkIfNeeded(for observation: LocationSnapshot) async {
        _ = await ensurePlacemark(for: observation, refreshDisplay: true)
    }

    private func applyPlacemark(_ summary: String, to observation: LocationSnapshot) {
        guard var current = lastSnapshot, current.hasSameObservation(as: observation) else {
            return
        }
        // An empty response is not useful enrichment and must not erase a known display name.
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let changed = current.placemarkSummary != summary
        current.placemarkSummary = summary
        current.placemarkSourceCapture = observation.timestamp
        current.previousPlacemarkWhileResolving = nil
        observationAuthority.accept(current)
        if changed { persistAndYieldSnapshot(current, reason: "placemark-enriched") }
    }

    private func retirePreviousPlacemark(for observation: LocationSnapshot) {
        guard var current = lastSnapshot, current.hasSameObservation(as: observation),
              current.previousPlacemarkWhileResolving != nil else { return }
        current.previousPlacemarkWhileResolving = nil
        observationAuthority.accept(current)
        continuations.values.forEach { $0.yield(current) }
    }

    private func resolveH3Cell(for coord: CLLocationCoordinate2D) -> Int64? {
        do {
            return try hasher.h3Cell(for: coord)
        } catch {
            logger.error("Presence stage=rejected reason=spatial_index_failure")
            return nil
        }
    }

    private static func restoredSnapshotIfFresh(
        _ snapshot: LocationSnapshot?,
        hasher: LocationHashing,
        nowProvider: @Sendable () -> Date
    ) -> LocationSnapshot? {
        guard let snapshot,
              CLLocationCoordinate2DIsValid(snapshot.coordinates),
              snapshot.accuracy.isFinite, snapshot.accuracy > 0,
              snapshot.accuracy <= LocationThrottleConfig().minAccuracy,
              let storedCell = snapshot.h3Cell,
              let derivedCell = try? hasher.h3Cell(for: snapshot.coordinates),
              storedCell == derivedCell else { return nil }

        let age = nowProvider().timeIntervalSince(snapshot.timestamp)
        guard age >= 0, age <= Self.cachedSnapshotMaxAge else {
            Logger.locationProvider.notice("Ignoring stale cached location snapshot with age \(age, privacy: .public)s")
            return nil
        }

        var restored = snapshot
        restored.stationarySince = nil
        restored.placemarkSourceCapture = nil
        return restored
    }
    
    // MARK: Snapshot Validation
    private func shouldAccept(_ update: LocationUpdate, oldestFreshCapture: Date) -> Bool {
        guard let last = lastSnapshot else { return true }

        if let activation = update.foregroundActivation {
            let oldestReusable = max(activation.evidenceNotBefore ?? .distantPast,
                                     activation.startedAt.addingTimeInterval(-Self.foregroundActivationReuseAge))
            let activationSatisfied = lastFreshLiveCaptureAt.map { $0 >= oldestReusable } ?? false
            if !activationSatisfied, update.timestamp >= max(oldestReusable, oldestFreshCapture) {
                return true
            }
        }

        let interval = update.timestamp.timeIntervalSince(last.timestamp)
        guard interval >= throttle.minSeconds else { return false }
        if interval >= throttle.maxSilenceSeconds { return true }

        let distance = haversine(last.coordinates, update.coordinates)
        let threshold = distancePolicy.thresholdMeters(speedMps: distance / interval)
        let range = throttle.clampForeground
        return distance >= min(max(threshold, range.lowerBound), range.upperBound)
    }

    // Simple haversine (meters)
    private func haversine(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let R = 6_371_000.0
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let x = sin(dLat/2) * sin(dLat/2) + cos(lat1) * cos(lat2) * sin(dLon/2) * sin(dLon/2)
        let c = 2 * atan2(sqrt(x), sqrt(1 - x))
        return R * c
    }
    
    // MARK: Helpers
    private func persistAndYieldSnapshot(_ snap: LocationSnapshot, reason: String) {
        snapshotCache.save(snap)
        logger.debug(
            "Saved location snapshot reason=\(reason, privacy: .public) hasPlacemark=\((snap.placemarkSummary != nil), privacy: .public) hasH3=\((snap.h3Cell != nil), privacy: .public)"
        )
        continuations.values.forEach { $0.yield(snap) }
    }
    
    private func removeContinuation(id: UUID) {
        continuations[id] = nil
    }
}
