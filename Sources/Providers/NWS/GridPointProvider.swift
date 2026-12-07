import CoreLocation
import Foundation
import OSLog

/// A request identity only. Neither H3 nor the accepted observation is rounded.
struct NwsPointsRequestKey: Equatable, Sendable {
    let pathComponent: String

    init(_ point: Coordinate2D) {
        pathComponent = "\(point.latitude.truncated(to: 4)),\(point.longitude.truncated(to: 4))"
    }
}

/// The process's single /points loader. Keep one request running and only the latest
/// distinct request waiting. Consumers can join matching transport without sharing identity.
actor GridPointProvider {
    private struct Observation: Equatable {
        let coordinate: Coordinate2D
        let capturedAt: Date?
        let revision: LocationEnrichmentFence.Revision
        var key: NwsPointsRequestKey { .init(coordinate) }

        func sharesRequest(with other: Self) -> Bool {
            revision == other.revision && key == other.key
        }
    }

    private struct Job {
        var observation: Observation
        var mode: HTTPExecutionMode
        var waiters: [UUID: CheckedContinuation<NWSGridPoint?, Never>]
    }

    private let client: any NwsClient
    private let metadataRepo: NwsMetadataRepo
    private let fence: LocationEnrichmentFence?
    private var revision: LocationEnrichmentFence.Revision { fence?.current ?? .init() }
    private let observationAuthority: LocationObservationAuthority?
    private var active: Job?
    private var transport: Task<Void, Never>?
    private var pending: Job?
    var pendingCapturedAt: Date? { pending?.observation.capturedAt }
    private var completed: (observation: Observation, metadata: NWSGridPoint, complete: Bool)?
    private(set) var coalescedRequestCount = 0

    init(client: any NwsClient, repo: NwsMetadataRepo, observationAuthority: LocationObservationAuthority? = nil,
         fence: LocationEnrichmentFence? = nil) {
        self.client = client
        metadataRepo = repo
        self.observationAuthority = observationAuthority
        self.fence = fence
    }

    func resolveGridPoint(for point: CLLocationCoordinate2D, capturedAt: Date? = nil,
                          expectedRevision: LocationEnrichmentFence.Revision? = nil) async -> GridPointSnapshot? {
        let observation = Observation(coordinate: Coordinate2D(point), capturedAt: capturedAt,
                                      revision: expectedRevision ?? revision)
        guard permitsTransport(for: observation) else { return nil }
        if !Task.isCancelled, capturedAt != nil, let completed, completed.observation == observation, completed.complete {
            return .init(from: completed.metadata, with: observation.coordinate)
        }
        let id = UUID()
        let metadata: NWSGridPoint? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, permitsTransport(for: observation) else {
                    continuation.resume(returning: nil)
                    return
                }
                submit(observation, id: id, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // An opted-out caller may finish reading its original point for local weather.
        // A precision change invalidates even that read. Neither transition may promote old work.
        guard !Task.isCancelled, observation.revision.precision == revision.precision, let metadata else { return nil }
        return .init(from: metadata, with: observation.coordinate)
    }

    func acceptedGrid(for snapshot: LocationSnapshot) -> GridPointSnapshot? {
        guard let completed,
              completed.observation == Observation(coordinate: Coordinate2D(snapshot.coordinates),
                                                   capturedAt: snapshot.timestamp, revision: revision) else {
            return nil
        }
        return .init(from: completed.metadata, with: completed.observation.coordinate)
    }

    private func submit(_ observation: Observation, id: UUID, continuation: CheckedContinuation<NWSGridPoint?, Never>) {
        if active?.waiters.isEmpty == false, active?.observation.sharesRequest(with: observation) == true {
            coalescedRequestCount += 1
            if let prior = active?.observation, isAtLeastAsRecent(observation, as: prior) {
                active?.observation = observation
            }
            active?.waiters[id] = continuation
        } else if pending?.observation.sharesRequest(with: observation) == true {
            coalescedRequestCount += 1
            if let prior = pending?.observation, isAtLeastAsRecent(observation, as: prior) {
                pending?.observation = observation
                pending?.mode = HTTPExecutionMode.current
            }
            pending?.waiters[id] = continuation
        } else {
            let job = Job(observation: observation, mode: HTTPExecutionMode.current, waiters: [id: continuation])
            if active == nil {
                start(job)
            } else if pending.map({ isAtLeastAsRecent(observation, as: $0.observation) }) ?? true {
                pending?.waiters.values.forEach { $0.resume(returning: nil) }
                pending = job
            } else {
                continuation.resume(returning: nil)
            }
        }
    }

    private func start(_ job: Job) {
        active = job
        let (observation, mode) = (job.observation, job.mode)
        transport = Task {
            await HTTPExecutionMode.$current.withValue(mode) { await self.load(observation) }
        }
    }

    private func load(_ request: Observation) async {
        guard !Task.isCancelled, permitsTransport(for: request) else { finish(nil); return }
        let trace = LocationEnrichmentDiagnostics.token(coordinate: request.coordinate, capturedAt: request.capturedAt)
        LocationEnrichmentDiagnostics.record("points_started", token: trace)
        let response: NWSGridPoint?
        do {
            let metadata = try await LocationEnrichmentDiagnostics.$pointTrace.withValue(trace) {
                try await metadataRepo.getPointMetadata(using: client, for: request.coordinate, canStart: { [fence] in
                    fence?.permitsTransport(revision: request.revision, capturedAt: request.capturedAt) ?? true
                })
            }
            try Task.checkCancellation()
            let grid = GridPointSnapshot(from: metadata, with: request.coordinate)
            LocationEnrichmentDiagnostics.record("codes_ready", token: trace,
                shape: LocationEnrichmentDiagnostics.shape(county: grid.countyCode,
                    forecast: grid.forecastZone, fire: grid.fireZone))
            if let resolved = active?.observation, resolved.capturedAt != nil, resolved.revision == revision {
                let latest = observationAuthority?.withLatest { $0 }.map {
                    Observation(coordinate: Coordinate2D($0.coordinates), capturedAt: $0.timestamp, revision: resolved.revision)
                }
                // A response can satisfy the fix that arrived during its transport, but only for this
                // same request. Never seed a future capture from this completed in-memory response.
                let candidate = latest.flatMap { isAtLeastAsRecent($0, as: resolved) && $0.sharesRequest(with: resolved) ? $0 : nil }
                    ?? resolved
                if (latest == nil || latest == candidate),
                   completed.map({ isAtLeastAsRecent(candidate, as: $0.observation) }) ?? true {
                    completed = (candidate, metadata, grid.hasCompleteTargetingSignature)
                }
            }
            response = metadata
        } catch {
            LocationEnrichmentDiagnostics.record(error is CancellationError ? "points_cancelled" : "points_failed", token: trace)
            Logger.providersNwsGrid.error("Failed to fetch gridpoint metadata")
            response = nil
        }
        finish(response)
    }

    private func permitsTransport(for observation: Observation) -> Bool {
        fence?.permitsTransport(revision: observation.revision, capturedAt: observation.capturedAt) ?? true
    }

    private func finish(_ response: NWSGridPoint?) {
        active?.waiters.values.forEach { $0.resume(returning: response) }
        active = nil
        transport = nil
        if let next = pending {
            pending = nil
            if !permitsTransport(for: next.observation) {
                next.waiters.values.forEach { $0.resume(returning: nil) }
            } else if let latest = observationAuthority?.withLatest({ $0 }),
               let capturedAt = next.observation.capturedAt, latest.timestamp > capturedAt,
               NwsPointsRequestKey(Coordinate2D(latest.coordinates)) != next.observation.key {
                next.waiters.values.forEach { $0.resume(returning: nil) }
            } else {
                start(next)
            }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let waiter = active?.waiters.removeValue(forKey: id) {
            if active?.waiters.isEmpty == true { transport?.cancel() }
            waiter.resume(returning: nil)
        }
        pending?.waiters.removeValue(forKey: id)?.resume(returning: nil)
        if pending?.waiters.isEmpty == true { pending = nil }
    }

    private func isAtLeastAsRecent(_ observation: Observation, as prior: Observation) -> Bool {
        (observation.capturedAt ?? .distantPast) >= (prior.capturedAt ?? .distantPast)
    }
}
extension GridPointSnapshot {
    /// Operational completeness is independent of optional human-readable labels.
    var hasCompleteTargetingSignature: Bool {
        [countyCode, forecastZone, fireZone].allSatisfy {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }
}
