import ArcusCore
import Foundation

/// A location-scoped, persisted Home picture. Core fields always come from one accepted projection.
/// Alerts and optional enrichment may advance independently without changing that core picture.
struct HomeVisibleRevision: Sendable, Equatable {
    /// Today-only applicability, separate from the regional core and its acceptance markers.
    enum Day1: Equatable {
        case regional
        case pending
        case unavailable
        case current(SPCDay1LocalRisk)

        struct Request: Sendable, Equatable {
            let observation: LocationSnapshot
            let revision: UUID
        }

        struct Evaluation: Sendable, Equatable {
            let request: Request
            let risk: SPCDay1LocalRisk?
        }

        struct Accepted: Sendable, Equatable {
            let observation: LocationSnapshot
            let risk: SPCDay1LocalRisk

            func applicable(to source: SPCAcceptedDay1Convective?, at now: Date) -> Self? {
                guard let source, source.id == risk.revision, source.source == risk.source,
                      source.isEffective(at: now, newlyAcceptedSource: risk.source) else { return nil }
                return self
            }
        }

        static func select(
            request: Request?, evaluation: Evaluation?, canAssess: Bool, foreground: Bool,
            stationaryEvidenceStart: Date? = nil,
            coreAcceptance: Accepted? = nil
        ) -> Self {
            guard let request else { return .unavailable }
            // A committed assessment can replace a failed retained read, but only for its exact observation.
            if let accepted = coreAcceptance,
               accepted.observation.hasSameObservation(as: request.observation),
               matches(accepted.risk, request: request) {
                return .current(accepted.risk)
            }
            guard canAssess else { return .unavailable }
            let canReuseStationaryRisk = evaluation.map { previous in
                guard let stationaryEvidenceStart, previous.risk != nil else { return false }
                return previous.request.revision == request.revision
                    && previous.request.observation.timestamp >= stationaryEvidenceStart
                    && previous.request.observation.timestamp < request.observation.timestamp
                    && previous.request.observation.hasSamePoint(as: request.observation)
            } ?? false
            guard evaluation?.request == request || canReuseStationaryRisk else {
                return foreground ? .pending : .unavailable
            }
            guard let risk = evaluation?.risk, matches(risk, request: request) else { return .unavailable }
            return .current(risk)
        }

        private static func matches(_ risk: SPCDay1LocalRisk, request: Request) -> Bool {
            risk.revision == request.revision &&
                risk.latitude == request.observation.coordinates.latitude &&
                risk.longitude == request.observation.coordinates.longitude
        }
    }

    enum Fire: Sendable, Equatable {
        case legacy
        case point(HomeFireProjectionRecord?)
        case resolving
        case terminalUnavailable
        case historical(HomeFireProjectionRecord)

        struct Reassessment: Equatable {
            let observation: LocationSnapshot
            let projection: HomeFireProjectionRecord?
        }

        @MainActor static func rolloverRequest(
            source: SPCAcceptedFire?, point: LocationSnapshot?, isVisible: Bool, at now: Date,
            unfinishedOrigin: UUID? = nil, hasExactFire: Bool = false
        ) -> RolloverRequest? {
            guard isVisible, let point, let source else { return nil }
            if let expires = source.expires, expires <= now { return .acquire(source.id) }
            // An interrupted opportunity can leave the successor accepted without a point commit.
            guard let unfinishedOrigin, source.id != unfinishedOrigin, !hasExactFire,
                  source.isEffective(at: now) else { return nil }
            return .assess(source.id, point.withoutPlacemark)
        }

        enum RolloverRequest: Equatable {
            case acquire(UUID)
            case assess(UUID, LocationSnapshot)
        }

        struct RolloverAttempt {
            let request: RolloverRequest
            let startedAt: Date

            func permits(_ candidate: RolloverRequest, at time: Date, cadence: TimeInterval) -> Bool {
                candidate != request || time.timeIntervalSince(startedAt) >= cadence
            }
        }

        struct ForegroundReassessment {
            struct Offer {
                let id = UUID()
                let observation: LocationSnapshot
            }

            private(set) var pending: Offer?
            private(set) var completed: Reassessment?

            mutating func begin(_ observation: LocationSnapshot?) -> Offer? {
                pending = observation.map { Offer(observation: $0) }
                return pending
            }

            mutating func finish(_ offer: Offer, projection: HomeFireProjectionRecord?) {
                guard pending?.id == offer.id else { return }
                pending = nil
                completed = .init(observation: offer.observation, projection: projection)
            }

            func isResolving(_ point: LocationSnapshot) -> Bool {
                if pending?.observation.hasSameObservation(as: point) == true { return true }
                // The eligible point can reach Home before SwiftUI delivers the offer callback.
                return completed?.observation.hasSameObservation(as: point) != true
            }
        }

        @MainActor static func current(
            _ committed: HomeFireProjectionRecord?, point: LocationSnapshot?, source: SPCAcceptedFire?, at time: Date,
            stationarySince: Date? = nil, historicalCutoff: Date? = nil, completed: Reassessment? = nil,
            isForegroundResolving: Bool = false
        ) -> Self {
            guard let point else { return .point(nil) }
            let outcome = completed.flatMap { $0.observation.hasSameObservation(as: point) ? $0 : nil }
            let unresolved: Self
            if isForegroundResolving {
                unresolved = .resolving
            } else {
                unresolved = outcome == nil ? .point(nil) : .terminalUnavailable
            }
            guard let source else { return unresolved }
            // The exact record can already be durable while the view's query is still observing the old row.
            if let committed, committed.applies(to: point, source: source, at: time) { return .point(committed) }
            if let observed = outcome?.projection, observed.applies(to: point, source: source, at: time) {
                return .point(observed)
            }

            guard let committed, committed.observation.timestamp < point.timestamp,
                  time < committed.observation.timestamp + LocationSession.foregroundMaximumAcceptedLocationAge,
                  source.id == committed.revision, source.isEffective(at: time) else { return unresolved }
            if let stationarySince, stationarySince <= committed.observation.timestamp,
               committed.observation.hasSamePoint(as: point) {
                return .point(committed)
            }
            let lastUnavailable = completed.flatMap { $0.projection?.risk == nil ? $0.observation.timestamp : nil }
            if outcome == nil, let historicalCutoff, committed.risk != nil,
               max(historicalCutoff, lastUnavailable ?? .distantPast) <= committed.observation.timestamp,
               committed.observation.h3Cell == point.h3Cell {
                return .historical(committed)
            }
            return unresolved
        }

        @MainActor var observationExpiresAt: Date? {
            let record: HomeFireProjectionRecord? = switch self {
            case .legacy, .resolving, .terminalUnavailable: nil
            case .point(let record): record
            case .historical(let record): record
            }
            return record?.observation.timestamp.addingTimeInterval(LocationSession.foregroundMaximumAcceptedLocationAge)
        }
    }

    let core: HomeProjectionRecord
    let alerts: HomeProjectionRecord?
    let enrichment: HomeProjectionRecord?
    // Display metadata advances independently; core observation and assessment evidence stay immutable.
    var locationDisplay: HomeProjectionRecord? = nil
    // A persisted collection can outlive an individual alert's CAP validity window.
    var presentedAlerts: [AlertDTO]? = nil

    var projectionKey: String { core.projectionKey }
    var weather: SummaryWeather? { core.weather }
    var stormRisk: StormRiskLevel? { core.stormRisk }
    var severeRisk: SevereWeatherThreat? { core.severeRisk }
    var fireRisk: FireRiskLevel? { core.fireRisk }
    var activeAlerts: [AlertDTO] { presentedAlerts ?? (alerts ?? core).activeAlerts }
    var activeMesos: [MdDTO] { (alerts ?? core).activeMesos }
    var airQuality: AirQualityCurrentResponse? { (enrichment ?? core).airQuality }
    var stormSetup: StormSetupDTO? { (enrichment ?? core).stormSetup }
    var stormSetupCurrentResponse: StormSetupCurrentResponse? {
        (enrichment ?? core).stormSetupCurrentResponse
    }

    /// Nil values are accepted empty only after each core domain and alerts have an acceptance marker.
    var isAuthoritativelyEmpty: Bool {
        core.lastWeatherLoadAt != nil && core.lastSlowProductsLoadAt != nil &&
        (alerts ?? core).lastHotAlertsLoadAt != nil &&
        weather == nil && stormRisk == nil && severeRisk == nil && fireRisk == nil &&
        activeAlerts.isEmpty && activeMesos.isEmpty
    }

    /// Derive the visible value from accepted persistence only. Applicable alerts can be visible
    /// before weather or risk data exists. Only accepted weather/risk writes advance the core.
    static func derive(
        previous: HomeVisibleRevision?,
        observed: HomeProjectionRecord?,
        projectionKey: String?,
        allowsAlertOnlyPresentation: Bool = true,
        acceptedPointH3Cell: Int64? = nil,
        now: Date = .now
    ) -> HomeVisibleRevision? {
        let previous = previous.flatMap { $0.projectionKey == projectionKey ? $0 : nil }
        let observed = observed.flatMap { $0.projectionKey == projectionKey ? $0 : nil }
        let hasCoreAcceptance = observed?.lastWeatherLoadAt != nil || observed?.lastSlowProductsLoadAt != nil
        let previousCore = previous.flatMap {
            $0.core.lastWeatherLoadAt != nil || $0.core.lastSlowProductsLoadAt != nil ? $0 : nil
        }
        if !hasCoreAcceptance && previousCore == nil {
            guard allowsAlertOnlyPresentation else { return nil }
            let prior = previous?.alerts
            let newest = observed.flatMap { record in
                record.lastHotAlertsLoadAt != nil && record.updatedAt >= (prior?.updatedAt ?? .distantPast) ? record : nil
            }
            guard let record = newest ?? prior,
                  acceptedPointH3Cell.map({ $0 == record.h3Cell }) ?? true else { return nil }
            let active = record.activeAlerts.filter { now < min($0.expires, $0.ends) }
            guard !active.isEmpty else { return nil }
            let alertRecord = alertOnlyRecord(record, activeAlerts: active)
            return HomeVisibleRevision(core: alertRecord, alerts: alertRecord, enrichment: nil)
        }

        guard let observed else { return previousCore?.filteringExpiredAlerts(at: now) }
        let core: HomeProjectionRecord
        if let previous = previousCore {
            let newerWeather = observed.lastWeatherLoadAt.map { $0 > (previous.core.lastWeatherLoadAt ?? .distantPast) } ?? false
            let newerRisks = observed.lastSlowProductsLoadAt.map { $0 > (previous.core.lastSlowProductsLoadAt ?? .distantPast) } ?? false
            core = (newerWeather || newerRisks) && observed.updatedAt >= previous.core.updatedAt
                ? observed : previous.core
        } else {
            core = observed
        }

        let priorAlerts = previous?.alerts ?? previous?.core
        let alerts = observed.lastHotAlertsLoadAt != nil &&
            observed.updatedAt >= (priorAlerts?.updatedAt ?? .distantPast)
            ? observed : previous?.alerts
        let priorEnrichment = previous?.enrichment ?? previous?.core
        let enrichment = (observed.lastAirQualityLoadAt != nil || observed.lastStormSetupLoadAt != nil) &&
            observed.updatedAt >= (priorEnrichment?.updatedAt ?? .distantPast)
            ? observed : previous?.enrichment
        // A newer accepted observation retires names from older captures in this scope.
        let priorDisplay = previous?.locationDisplay.flatMap {
            $0.locationTimestamp >= core.locationTimestamp ? $0 : nil
        } ?? core
        let display = observed.locationTimestamp >= priorDisplay.locationTimestamp &&
            observed.placemarkSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? observed : priorDisplay
        return HomeVisibleRevision(core: core, alerts: alerts, enrichment: enrichment, locationDisplay: display)
            .filteringExpiredAlerts(at: now)
    }

    private func filteringExpiredAlerts(at now: Date) -> Self {
        let stored = (alerts ?? core).activeAlerts
        let active = stored.filter { now < min($0.expires, $0.ends) }
        var revision = self
        revision.presentedAlerts = active.count == stored.count ? nil : active
        return revision
    }

    private static func alertOnlyRecord(_ record: HomeProjectionRecord, activeAlerts: [AlertDTO]) -> HomeProjectionRecord {
        // An alert observation can share a row with partially accepted forecast data.
        // Keep the location and alerts visible while the weather/risk acceptance gate is closed.
        HomeProjectionRecord(
            id: record.id, projectionKey: record.projectionKey, latitude: record.latitude, longitude: record.longitude,
            h3Cell: record.h3Cell, countyCode: record.countyCode, forecastZone: record.forecastZone, fireZone: record.fireZone,
            placemarkSummary: record.placemarkSummary, timeZoneId: record.timeZoneId, locationTimestamp: record.locationTimestamp,
            createdAt: record.createdAt, updatedAt: record.updatedAt, lastViewedAt: record.lastViewedAt,
            weather: nil, stormRisk: nil, severeRisk: nil, fireRisk: nil,
            activeAlerts: activeAlerts, activeMesos: record.activeMesos, lastHotAlertsLoadAt: record.lastHotAlertsLoadAt,
            lastSlowProductsLoadAt: nil, lastWeatherLoadAt: nil
        )
    }
}

/// Pure transition contract for #453. #458/#449 will wire repository observations and ingestion events to it.
struct HomeVisiblePresentation: Sendable, Equatable {
    enum RefreshSource: Sendable, Equatable, CaseIterable {
        case foregroundActivate
        case manual
        case timer
        case background
    }

    enum Phase: Sendable, Equatable {
        case current
        case cachedRefreshing
        case staleOffline
        case noCacheResolving
        case authoritativeEmpty
        case failureWithCache
        case noCacheFailure
        case locationUnavailable
        case persistenceUnavailable
    }

    enum Outcome: Sendable, Equatable {
        case none
        case failed
        case rejected
        case offline
    }

    enum Event: Sendable {
        case contextChanged(projectionKey: String?)
        case refreshStarted(id: UUID, source: RefreshSource, projectionKey: String?)
        case refreshFinished(id: UUID)
        /// Only a repository acknowledgement for a commit that accepted weather and/or slow products
        /// may promote core. A hot-alert-only prime is deliberately ineligible.
        case coreAccepted(HomeProjectionCommitAcknowledgement, HomeProjectionCoreCommit)
        case persistedFallback(HomeProjectionRecord)
        case alertsAccepted(HomeProjectionRecord)
        case enrichmentAccepted(HomeProjectionRecord)
        case failed(id: UUID)
        case rejected(id: UUID)
        case offline(id: UUID)
        case connectivityChanged(isOffline: Bool)
        case locationUnavailable
        case persistenceUnavailable(projectionKey: String?)
        case persistenceRecovered(projectionKey: String?)
    }

    private(set) var contextKey: String?
    private(set) var revision: HomeVisibleRevision?
    private(set) var isRefreshing = false
    private(set) var refreshSource: RefreshSource?
    private(set) var activeAttemptID: UUID?
    private(set) var outcome: Outcome = .none
    private(set) var isOffline = false
    private(set) var isLocationUnavailable = false
    private(set) var isPersistenceUnavailable = false

    init(contextKey: String? = nil) {
        self.contextKey = contextKey
    }

    var phase: Phase {
        if isLocationUnavailable { return .locationUnavailable }
        if isPersistenceUnavailable { return .persistenceUnavailable }
        guard let revision else {
            return outcome == .failed || outcome == .rejected ? .noCacheFailure : .noCacheResolving
        }
        if outcome == .failed || outcome == .rejected { return .failureWithCache }
        if outcome == .offline || isOffline { return .staleOffline }
        if isRefreshing { return .cachedRefreshing }
        return revision.isAuthoritativelyEmpty ? .authoritativeEmpty : .current
    }

    mutating func apply(_ event: Event) {
        switch event {
        case .contextChanged(let projectionKey):
            guard contextKey != projectionKey else { return }
            revision = nil
            contextKey = projectionKey
            isLocationUnavailable = false
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
            outcome = .none
            isPersistenceUnavailable = false
        case .refreshStarted(let id, let source, let projectionKey):
            guard contextKey == projectionKey else { return }
            isRefreshing = true
            refreshSource = source
            activeAttemptID = id
            outcome = .none
        case .refreshFinished(let id):
            guard activeAttemptID == id else { return }
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
        case .coreAccepted(let acknowledgement, let commit):
            guard commit.weather != nil || commit.slowProducts != nil else { return }
            acceptCore(acknowledgement.record)
        case .persistedFallback(let record):
            guard revision == nil,
                  record.lastWeatherLoadAt != nil || record.lastSlowProductsLoadAt != nil else { return }
            acceptCore(record)
        case .alertsAccepted(let record):
            guard record.projectionKey == contextKey, record.lastHotAlertsLoadAt != nil,
                  let current = revision, record.updatedAt >= (current.alerts ?? current.core).updatedAt else { return }
            revision = HomeVisibleRevision(core: current.core, alerts: record, enrichment: current.enrichment,
                                           locationDisplay: current.locationDisplay)
        case .enrichmentAccepted(let record):
            guard record.projectionKey == contextKey,
                  record.lastAirQualityLoadAt != nil || record.lastStormSetupLoadAt != nil,
                  let current = revision,
                  record.updatedAt >= (current.enrichment ?? current.core).updatedAt else { return }
            revision = HomeVisibleRevision(core: current.core, alerts: current.alerts, enrichment: record,
                                           locationDisplay: current.locationDisplay)
        case .failed(let id):
            guard activeAttemptID == id else { return }
            outcome = .failed
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
        case .rejected(let id):
            guard activeAttemptID == id else { return }
            outcome = .rejected
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
        case .offline(let id):
            guard activeAttemptID == id else { return }
            outcome = .offline
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
        case .connectivityChanged(let isOffline):
            self.isOffline = isOffline
        case .locationUnavailable:
            contextKey = nil
            revision = nil
            isLocationUnavailable = true
            isRefreshing = false
            refreshSource = nil
            activeAttemptID = nil
        case .persistenceUnavailable(let projectionKey):
            guard contextKey == projectionKey else { return }
            isPersistenceUnavailable = true
        case .persistenceRecovered(let projectionKey):
            guard contextKey == projectionKey else { return }
            isPersistenceUnavailable = false
        }
    }

    private mutating func acceptCore(_ record: HomeProjectionRecord) {
        guard record.projectionKey == contextKey,
              revision.map({ record.updatedAt >= $0.core.updatedAt }) ?? true else { return }
        let alerts = revision?.alerts.flatMap { $0.updatedAt > record.updatedAt ? $0 : nil }
        let enrichment = revision?.enrichment.flatMap { $0.updatedAt > record.updatedAt ? $0 : nil }
        revision = HomeVisibleRevision(core: record, alerts: alerts, enrichment: enrichment)
        outcome = .none
        isPersistenceUnavailable = false
    }
}
