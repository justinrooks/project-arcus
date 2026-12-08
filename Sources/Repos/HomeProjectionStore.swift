//
//  HomeProjectionStore.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import Foundation
import ArcusCore
import OSLog
import SwiftData

enum RiskProfileDimension: String, Sendable {
    case storm
    case severe
    case fire
}

private enum SevereRiskKind: String, Sendable {
    case allClear
    case wind
    case hail
    case tornado
}

private struct SevereRiskSignature: Sendable, Equatable {
    let kind: SevereRiskKind
    let probabilityPercent: Int?

    var fingerprintComponent: String {
        switch kind {
        case .allClear:
            return kind.rawValue
        case .wind, .hail, .tornado:
            return "\(kind.rawValue):\(probabilityPercent ?? 0)"
        }
    }
}

struct RiskProfile: Sendable, Codable, Equatable {
    let stormRisk: StormRiskLevel?
    let severeRisk: SevereWeatherThreat?
    let fireRisk: FireRiskLevel?

    init(
        stormRisk: StormRiskLevel,
        severeRisk: SevereWeatherThreat,
        fireRisk: FireRiskLevel
    ) {
        self.stormRisk = stormRisk
        self.severeRisk = severeRisk
        self.fireRisk = fireRisk
    }

    init(stormRisk: StormRiskLevel?, severeRisk: SevereWeatherThreat?, fireRisk: FireRiskLevel?) {
        self.stormRisk = stormRisk
        self.severeRisk = severeRisk
        self.fireRisk = fireRisk
    }

    static func == (lhs: RiskProfile, rhs: RiskProfile) -> Bool {
        lhs.stormRisk == rhs.stormRisk
            && lhs.severeSignature == rhs.severeSignature
            && lhs.fireRisk == rhs.fireRisk
    }

    var fingerprint: String {
        [
            "storm=\(stormRisk.map { String($0.rawValue) } ?? "unavailable")",
            "severe=\(severeSignature?.fingerprintComponent ?? "unavailable")",
            "fire=\(fireRisk.map { String($0.rawValue) } ?? "unavailable")"
        ].joined(separator: "|")
    }

    func changedDimensions(from previous: RiskProfile) -> [RiskProfileDimension] {
        var dimensions: [RiskProfileDimension] = []

        if let previousStorm = previous.stormRisk, let stormRisk, previousStorm != stormRisk {
            dimensions.append(.storm)
        }
        if let previousSevere = previous.severeSignature,
           let severeSignature,
           previousSevere != severeSignature {
            dimensions.append(.severe)
        }
        if let previousFire = previous.fireRisk, let fireRisk, previousFire != fireRisk {
            dimensions.append(.fire)
        }

        return dimensions
    }

    private var severeSignature: SevereRiskSignature? {
        guard let severeRisk else { return nil }
        switch severeRisk {
        case .allClear:
            return SevereRiskSignature(kind: .allClear, probabilityPercent: nil)
        case .wind(let probability):
            return SevereRiskSignature(kind: .wind, probabilityPercent: Self.normalizedProbabilityPercent(probability))
        case .hail(let probability):
            return SevereRiskSignature(kind: .hail, probabilityPercent: Self.normalizedProbabilityPercent(probability))
        case .tornado(let probability):
            return SevereRiskSignature(kind: .tornado, probabilityPercent: Self.normalizedProbabilityPercent(probability))
        }
    }

    private static func normalizedProbabilityPercent(_ probability: Double) -> Int {
        guard probability.isFinite else {
            return 0
        }
        return Int((probability * 100).rounded(.toNearestOrAwayFromZero))
    }
}

/// Versioned payload stored in the existing comparison-source columns. The baseline fields are consumed only by
/// background ingestion; `observedSourceKey` may advance in the foreground so presentation can remain current.
struct RiskComparisonBaselineState: Sendable, Codable, Equatable {
    private static let prefix = "risk-baseline-v1:"

    let baselineSourceKey: String?
    let observedSourceKey: String?
    let profile: RiskProfile?

    var persistenceToken: String? {
        guard baselineSourceKey != nil || observedSourceKey != nil || profile != nil,
              let data = try? JSONEncoder().encode(self) else {
            return nil
        }
        return Self.prefix + data.base64EncodedString()
    }

    static func decode(_ token: String?, legacyProfile: RiskProfile? = nil) -> Self? {
        guard let token else { return nil }
        guard token.hasPrefix(prefix) else {
            return .init(
                baselineSourceKey: token,
                observedSourceKey: token,
                profile: legacyProfile
            )
        }
        guard let data = Data(base64Encoded: String(token.dropFirst(prefix.count))) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func observedSourceKey(from token: String?) -> String? {
        decode(token)?.observedSourceKey
    }
}

struct RiskProfileChange: Sendable, Equatable {
    /// Identifies one accepted persistence transition, rather than its destination profile.
    let occurrenceID: String
    let projectionKey: String
    let comparisonLocationKey: String?
    let locationSummary: String?
    let previous: RiskProfile
    let current: RiskProfile
    let changedDimensions: [RiskProfileDimension]
    let previousFingerprint: String
    let currentFingerprint: String

    init?(
        previous: RiskProfile?,
        current: RiskProfile?,
        projectionKey: String,
        comparisonLocationKey: String? = nil,
        locationSummary: String?,
        eligibleDimensions: [RiskProfileDimension]? = nil,
        occurrenceID: String = UUID().uuidString
    ) {
        guard let previous, let current else {
            return nil
        }

        let detectedDimensions = current.changedDimensions(from: previous)
        let changedDimensions = eligibleDimensions.map { eligible in
            detectedDimensions.filter(eligible.contains)
        } ?? detectedDimensions
        guard changedDimensions.isEmpty == false else {
            return nil
        }

        self.occurrenceID = occurrenceID
        self.projectionKey = projectionKey
        self.comparisonLocationKey = comparisonLocationKey
        self.locationSummary = locationSummary
        self.previous = previous
        self.current = current
        self.changedDimensions = changedDimensions
        self.previousFingerprint = previous.fingerprint
        self.currentFingerprint = current.fingerprint
    }
}

struct HomeProjectionCommitAcknowledgement: Sendable, Equatable {
    let record: HomeProjectionRecord
    let riskProfileChange: RiskProfileChange?
    let widgetPublication: WidgetSnapshotPublication
    let acceptedDay1Risk: SPCDay1LocalRisk?

    init(
        record: HomeProjectionRecord, riskProfileChange: RiskProfileChange?,
        acceptedDay1Risk: SPCDay1LocalRisk? = nil,
        widgetPublication: WidgetSnapshotPublication? = nil
    ) {
        self.record = record
        self.riskProfileChange = riskProfileChange
        self.widgetPublication = widgetPublication ?? WidgetSnapshotPublication(projection: record)
        self.acceptedDay1Risk = acceptedDay1Risk
    }
}

enum HomeDay1RiskQuery: Sendable {
    case unsupported
    case available(SPCDay1LocalRisk)
    case unavailable
}

struct HomeProjectionCoreCommit: Sendable {
    enum RiskComparisonMode: Sendable, Equatable {
        case evaluate
        case observeOnly
    }

    let weather: SummaryWeather??
    let slowProducts: (stormRisk: StormRiskLevel?, severeRisk: SevereWeatherThreat?, fireRisk: FireRiskLevel?)?
    let updatesConvectiveRisk: Bool
    let updatesFireRisk: Bool
    let convectiveSource: SpcMapSourceIdentity?
    let day1Risk: SPCDay1LocalRisk?
    let fireSource: SpcMapSourceIdentity?
    let committedFire: HomeFireProjectionCommit?
    let riskComparisonMode: RiskComparisonMode
    let hotAlerts: (alerts: [AlertDTO], mesos: [MdDTO])?

    init(
        weather: SummaryWeather?? = nil,
        slowProducts: (stormRisk: StormRiskLevel?, severeRisk: SevereWeatherThreat?, fireRisk: FireRiskLevel?)? = nil,
        updatesConvectiveRisk: Bool = true,
        updatesFireRisk: Bool = true,
        convectiveSource: SpcMapSourceIdentity? = nil,
        day1Risk: SPCDay1LocalRisk? = nil,
        fireSource: SpcMapSourceIdentity? = nil,
        committedFire: HomeFireProjectionCommit? = nil,
        riskComparisonMode: RiskComparisonMode = .evaluate,
        hotAlerts: (alerts: [AlertDTO], mesos: [MdDTO])? = nil
    ) {
        self.weather = weather
        self.slowProducts = slowProducts
        self.updatesConvectiveRisk = updatesConvectiveRisk
        self.updatesFireRisk = updatesFireRisk
        self.convectiveSource = convectiveSource
        self.day1Risk = day1Risk
        self.fireSource = fireSource
        self.committedFire = committedFire
        self.riskComparisonMode = riskComparisonMode
        self.hotAlerts = hotAlerts
    }
}

#if DEBUG
enum HomeFireAssessmentDelivery {
    @TaskLocal static var observer: (@Sendable (FirePointAssessment) async -> Void)?
}
#endif

struct HomeFireProjectionCommit: Sendable {
    let assessment: FirePointAssessment
    let acceptingRevision: UUID?
    let observationAuthority: LocationObservationAuthority?
    let observationExpiresAt: Date
}

protocol HomeProjectionPersisting: Sendable {
    func projection(for context: LocationContext) async throws -> HomeProjectionRecord?
    func widgetPublication(for context: LocationContext) async throws -> WidgetSnapshotPublication?
    func day1Risk(for context: LocationContext, newlyAcceptedSource: SpcMapSourceIdentity?) async -> HomeDay1RiskQuery

    func updateStormSetup(
        _ stormSetup: StormSetupCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord

    func updateWeather(
        _ weather: SummaryWeather?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord

    func updateAirQuality(
        _ airQuality: AirQualityCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord

    func updateSlowProducts(
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel?,
        convectiveSource: SpcMapSourceIdentity?,
        fireSource: SpcMapSourceIdentity?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> RiskProfileChange?

    func updateHotAlerts(
        alerts: [AlertDTO],
        mesos: [MdDTO],
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord

    func commitFire(
        _ commit: HomeFireProjectionCommit, now: @Sendable () -> Date
    ) async throws -> HomeFireProjectionRecord?
    func currentFireProjection(for observation: LocationSnapshot) async throws -> HomeFireProjectionRecord?
    func widgetPublicationAfterFireCommit() async -> WidgetSnapshotPublication?

    func commitCore(
        _ commit: HomeProjectionCoreCommit,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionCommitAcknowledgement
}

extension HomeProjectionPersisting {
    func commitFire(
        _ commit: HomeFireProjectionCommit, now: @Sendable () -> Date
    ) async throws -> HomeFireProjectionRecord? { nil }

    func currentFireProjection(for observation: LocationSnapshot) async throws -> HomeFireProjectionRecord? { nil }

    func widgetPublicationAfterFireCommit() async -> WidgetSnapshotPublication? { nil }

    func day1Risk(for context: LocationContext, newlyAcceptedSource: SpcMapSourceIdentity?) async -> HomeDay1RiskQuery {
        .unsupported
    }

    func widgetPublication(for context: LocationContext) async throws -> WidgetSnapshotPublication? {
        try await projection(for: context).map { WidgetSnapshotPublication(projection: $0) }
    }

    func updateSlowProducts(
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> RiskProfileChange? {
        try await updateSlowProducts(
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            fireRisk: fireRisk,
            convectiveSource: nil,
            fireSource: nil,
            for: context,
            loadedAt: loadedAt
        )
    }
}

protocol AcceptedHomeMesoReading: Actor {
    func notificationMeso(productID: String, at date: Date) throws -> MesoscaleDiscussionPayload?
}

@ModelActor
actor HomeProjectionStore {
    static let recentRetentionAge: TimeInterval = 30 * 24 * 60 * 60
    static let maximumRecentUsefulProjections = 10
    private static let pendingRetentionIDsDefaultsKey = "homeProjection.pendingRetentionIDs.v1"

    private let performanceSignposter = OSSignposter(logger: Logger.appHomeRefresh)
    private var awarenessPublisher: WeatherAwarenessSnapshotPublisher?
    private var awarenessRevision: UInt64 = 0
    private var acceptedWidgetPublication: WidgetSnapshotPublication?
    private var awarenessProjectionKey: String?

    /// Startup also repairs a missing/failed derived write from the last committed Home state.
    func configureAwarenessSnapshots(_ store: WeatherAwarenessSnapshotStore) async {
        guard awarenessPublisher == nil else { return }
        awarenessPublisher = WeatherAwarenessSnapshotPublisher(store: store)
        let persisted = await store.read()
#if DEBUG
        await awarenessRestoreCheckpointForTesting?()
#endif
        do {
            // Restore identity only; values always come from canonical accepted state. A commit that
            // completed during the file read already owns selection and must not be replaced by this hint.
            if awarenessRevision == 0, awarenessProjectionKey == nil,
               case .assessment(let assessment) = persisted,
               let record = try fetchProjection(withKey: assessment.location.projectionKey)?.record,
               record.lastSlowProductsLoadAt != nil || record.lastHotAlertsLoadAt != nil {
                awarenessProjectionKey = record.projectionKey
            }
        } catch {
            Logger.appHomeRefresh.error("Accepted awareness snapshot identity restoration failed")
        }
        let hadFire: Bool
        if case .assessment(let assessment) = persisted {
            hadFire = assessment.fireSource != nil
        } else {
            hadFire = false
        }
        await publishAcceptedAwareness(retiringFire: hadFire)
    }

    func publishAcceptedAwareness(retiringFire: Bool = false) async {
        guard awarenessPublisher != nil else { return }
        do {
            let current = try acceptedRegionalProjection()
            let regional = try current ?? acceptedRegionalProjection(retainPrior: true)
            let fire = publishedFire(near: regional)
            // Keep the explicitly last-assessed regional scope while a new one is unresolved.
            guard current != nil || fire != nil || retiringFire else { return }
            await publishAwareness(regional: regional, fire: fire)
        } catch {
            Logger.appHomeRefresh.error("Accepted awareness snapshot selection failed")
        }
    }

    /// Reserve ordering at the accepted-state owner before yielding to the file actor.
    private func publishAwareness(regional: HomeProjectionRecord?, fire: PublishedFireAssessment?) async {
        guard let awarenessPublisher else { return }
        if let regional { awarenessProjectionKey = regional.projectionKey }
        awarenessRevision += 1
        let revision = awarenessRevision
        let snapshot = WeatherAwarenessSnapshot(regional: regional, fire: fire)
#if DEBUG
        await awarenessPublicationCheckpointForTesting?(revision)
#endif
        await awarenessPublisher.publish(snapshot, revision: revision)
    }

    private func acceptedRegionalProjection(retainPrior: Bool = false) throws -> HomeProjectionRecord? {
        try retentionCoordinator.withActiveProjectionKey { activeKey in
            if let key = activeKey ?? awarenessProjectionKey {
                if let record = try fetchProjection(withKey: key)?.record,
                   record.lastSlowProductsLoadAt != nil || record.lastHotAlertsLoadAt != nil { return record }
                if retainPrior, let prior = awarenessProjectionKey, prior != key {
                    return try fetchProjection(withKey: prior)?.record
                }
                return nil
            }
            return try fetchLatestAwarenessProjection()?.record
        }
    }

    private func publishedFire(near regional: HomeProjectionRecord?, at now: Date = .now) -> PublishedFireAssessment? {
        guard modelContainer.schema.entities.contains(where: { $0.name == "HomeFireProjection" }) else { return nil }
        return SpcMapBatchPersistenceRepo.fireCommitLock.withLock {
            let context = ModelContext(modelContainer)
            guard let rows = try? context.fetch(FetchDescriptor<HomeFireProjection>()),
                  rows.count == 1, let point = rows.first?.record,
                  let source = try? SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context),
                  point.revision == source.id,
                  let issued = source.issued, let valid = source.valid, let expires = source.expires else { return nil }

            // A label can travel only with the same accepted capture. Never borrow a regional label
            // from another observation, even when both observations share a Home projection key.
            let observation = point.observation
            let matches = regional.map {
                $0.locationTimestamp == observation.timestamp && $0.h3Cell == observation.h3Cell &&
                    $0.latitude == observation.coordinates.latitude && $0.longitude == observation.coordinates.longitude
            } ?? false
            let label = matches ? regional?.placemarkSummary : nil
            let evidence = PublishedFireSource(
                revision: source.id, observedAt: observation.timestamp, locationSummary: label,
                acceptedAt: source.acceptedAt, issuedAt: issued, validFrom: valid, expiresAt: expires
            )
            return evidence.isEffective(at: now) ? .init(risk: point.risk, source: evidence) : nil
        }
    }

    private func makeWidgetPublication(for record: HomeProjectionRecord?) -> WidgetSnapshotPublication {
        .init(projection: record, fire: publishedFire(near: record))
    }

    func widgetPublicationAfterFireCommit() async -> WidgetSnapshotPublication? {
        currentCachedWidgetPublication()
    }

    private func currentCachedWidgetPublication() -> WidgetSnapshotPublication? {
        guard let cached = acceptedWidgetPublication, let fire = cached.fire else {
            return acceptedWidgetPublication
        }
        let current = publishedFire(near: cached.projection)
        guard current != fire else { return cached }
        let publication = WidgetSnapshotPublication(projection: cached.projection, fire: current)
        acceptedWidgetPublication = publication
        return publication
    }

    /// Called after the accepted SPC revision changes, even if no point assessment follows.
    func publishFireSourceReplacement(widgetRefresher: (any WidgetSnapshotRefreshing)?) async {
        let regional = if let cached = acceptedWidgetPublication {
            cached.projection
        } else {
            try? acceptedRegionalProjection(retainPrior: true)
        }
        let publication = makeWidgetPublication(for: regional)
        acceptedWidgetPublication = publication
        do {
            try widgetRefresher?.refresh(
                scope: .fireProjection, input: .init(publication: publication, generatedAt: .now)
            )
        } catch {
            Logger.appHomeRefresh.error("Unable to refresh widgets after Fire source replacement")
        }
        await publishAcceptedAwareness(retiringFire: true)
    }

    private var retentionCoordinator: HomeProjectionRetentionCoordinator {
        HomeProjectionRetentionCoordinator.forStore(modelContainer)
    }

    private var scopedPendingRetentionIDsDefaultsKey: String {
        let storePath = modelContainer.configurations.first?.url.standardizedFileURL.path ?? "default"
        let pathHash = storePath.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { hash, byte in
            (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(Self.pendingRetentionIDsDefaultsKey).\(String(pathHash, radix: 16))"
    }

#if DEBUG
    private var awarenessRestoreCheckpointForTesting: (@Sendable () async -> Void)?

    func setAwarenessRestoreCheckpointForTesting(_ checkpoint: (@Sendable () async -> Void)?) {
        awarenessRestoreCheckpointForTesting = checkpoint
    }

    private var awarenessPublicationCheckpointForTesting: (@Sendable (UInt64) async -> Void)?

    func setAwarenessPublicationCheckpointForTesting(_ checkpoint: (@Sendable (UInt64) async -> Void)?) {
        awarenessPublicationCheckpointForTesting = checkpoint
    }

    private var failsNextSaveForTesting = false
    private var operationMetrics = HomeProjectionStoreOperationMetrics()
    private var retentionCheckpointForTesting: (@Sendable () async -> Void)?
    private var retentionDeletionCheckpointForTesting: (@Sendable (String?, UUID?) async -> Void)?

    func failNextSaveForTesting() {
        failsNextSaveForTesting = true
    }

    func resetOperationMetricsForTesting() {
        operationMetrics = HomeProjectionStoreOperationMetrics()
    }

    func operationMetricsForTesting() -> HomeProjectionStoreOperationMetrics {
        operationMetrics
    }

    func setRetentionCheckpointForTesting(_ checkpoint: (@Sendable () async -> Void)?) {
        retentionCheckpointForTesting = checkpoint
    }

    func setRetentionDeletionCheckpointForTesting(
        _ checkpoint: (@Sendable (String?, UUID?) async -> Void)?
    ) {
        retentionDeletionCheckpointForTesting = checkpoint
    }
#endif

    /// Display-only enrichment does not accept weather, risks, alerts, or a new observation.
    func updateDisplayMetadata(for context: LocationContext) async throws {
        guard let name = context.snapshot.placemarkSummary,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await retentionCoordinator.acquire()
        defer { retentionCoordinator.release() }
        guard retentionCoordinator.currentActiveProjectionKey() == HomeProjection.projectionKey(for: context) else { return }
        let model: HomeProjection
        if let existing = try fetchProjection(withKey: HomeProjection.projectionKey(for: context)) {
            guard matchesDisplayObservation(existing.record, context), existing.placemarkSummary != name else { return }
            model = existing
            model.placemarkSummary = name
        } else {
            model = HomeProjection(context: context, createdAt: context.snapshot.timestamp)
            modelContext.insert(model)
        }
        try saveProjection(named: "Location Display Save")
        if var accepted = acceptedWidgetPublication?.projection, matchesDisplayObservation(accepted, context) {
            accepted.placemarkSummary = name
            acceptedWidgetPublication = makeWidgetPublication(for: accepted)
        }
        await publishAcceptedAwareness()
    }

    private func matchesDisplayObservation(_ record: HomeProjectionRecord, _ context: LocationContext) -> Bool {
        record.h3Cell == context.h3Cell && record.locationTimestamp == context.snapshot.timestamp &&
            record.latitude == context.snapshot.coordinates.latitude && record.longitude == context.snapshot.coordinates.longitude
    }

    func projection(for context: LocationContext) throws -> HomeProjectionRecord? {
        try fetchProjection(withKey: HomeProjection.projectionKey(for: context))?.record
    }

    func latestProjectionForWidgetSnapshotRefresh() throws -> HomeProjectionRecord? {
        try fetchLatestProjection()?.record
    }

    func widgetPublication(for context: LocationContext) async throws -> WidgetSnapshotPublication? {
        guard let record = try projection(for: context) else { return nil }
        // An explicit Home selection may revisit a cached location after another location won.
        let publication = makeWidgetPublication(for: record)
        acceptedWidgetPublication = publication
        return publication
    }

    func latestWidgetPublication() throws -> WidgetSnapshotPublication? {
        // Reading or enriching a projection does not accept widget content or select its location.
        if let publication = currentCachedWidgetPublication() { return publication }
        // Restore from canonical accepted domains on startup, never general modification time.
        let record = try acceptedRegionalProjection()
        let publication = makeWidgetPublication(for: record)
        guard publication.projection != nil || publication.fire != nil else { return nil }
        acceptedWidgetPublication = publication
        return publication
    }

    /// Read accepted Signal state without changing its location scope or freshness.
    func notificationMeso(productID: String, at date: Date) throws -> MesoscaleDiscussionPayload? {
        let projections = try modelContext.fetch(HomeProjection.orderedProjectionsDescriptor())
        for projection in projections where projection.lastHotAlertsLoadAt != nil {
            for meso in projection.activeMesos where meso.validStart <= date && date < meso.validEnd {
                let payload = MesoscaleDiscussionPayload(
                    number: meso.number, title: meso.title, sourceURL: meso.link,
                    issued: meso.issued, validStart: meso.validStart, validEnd: meso.validEnd,
                    areasAffected: meso.areasAffected, summary: meso.summary, concerning: meso.concerning,
                    watchProbability: meso.watchProbability, watchProbabilityText: meso.watchProbabilityText,
                    threats: meso.threats.map {
                        MesoscaleDiscussionThreats(peakWindMPH: $0.peakWindMPH,
                                                  hailRangeInches: $0.hailRangeInches,
                                                  tornadoStrength: $0.tornadoStrength)
                    },
                    coordinates: meso.coordinates.map {
                        MesoscaleDiscussionCoordinate(latitude: $0.latitude, longitude: $0.longitude)
                    }
                )
                if payload.productID == productID { return payload }
            }
        }
        return nil
    }

    func newestDisplayReadyProjection() throws -> HomeProjectionRecord? {
        let projections = try modelContext.fetch(HomeProjection.orderedProjectionsDescriptor())
        recordFetchedRows(projections.count)
        return HomeProjectionRecord.newestDisplayReady(in: projections.map(\.record))
    }

    func retainRecentProjections(
        forActiveContext activeContext: LocationContext,
        now: Date = .now
    ) async throws {
#if DEBUG
        await retentionCheckpointForTesting?()
#endif
        try Task.checkCancellation()

        let coordinator = retentionCoordinator
        await coordinator.acquire()
        defer { coordinator.release() }
        try Task.checkCancellation()

        let projections = try modelContext.fetch(HomeProjection.orderedProjectionsDescriptor())
        recordFetchedRows(projections.count)

        let cutoff = now.addingTimeInterval(-Self.recentRetentionAge)
        let activeProjectionKey = HomeProjection.projectionKey(for: activeContext)
        let activeProjection = projections.first { $0.projectionKey == activeProjectionKey }
        let startupFallback = HomeProjectionRecord.newestDisplayReady(in: projections.map(\.record))?.id
        let recentUseful = projections
            .filter { projection in
                projection.record.isDisplayReady
                    && max(projection.updatedAt, projection.lastViewedAt ?? .distantPast) >= cutoff
            }
            .sorted(by: Self.isMoreRecentlyUseful)
            .prefix(Self.maximumRecentUsefulProjections)

        var retainedIDs = Set(recentUseful.map(\.id))
        if let startupFallback {
            retainedIDs.insert(startupFallback)
        }
        if let activeProjection {
            retainedIDs.insert(activeProjection.id)
        }

        var protectedIDs = retainedIDs
        let selectedActiveKey = coordinator.currentActiveProjectionKey()
        let selectedActiveProjection = projections.first { $0.projectionKey == selectedActiveKey }
        if let selectedActiveProjection {
            protectedIDs.insert(selectedActiveProjection.id)
        }

        let currentCandidateIDs = Set(
            projections.lazy.map(\.id).filter { protectedIDs.contains($0) == false }
        )
        let pendingIDs = Set(
            UserDefaults.standard.stringArray(forKey: scopedPendingRetentionIDsDefaultsKey) ?? []
        )
        let deletionCandidates = projections.filter {
            currentCandidateIDs.contains($0.id) && pendingIDs.contains($0.id.uuidString)
        }

#if DEBUG
        let capturedActiveKey = coordinator.currentActiveProjectionKey()
        let capturedActiveID = projections.first { $0.projectionKey == capturedActiveKey }?.id
        await retentionDeletionCheckpointForTesting?(capturedActiveKey, capturedActiveID)
#endif
        try Task.checkCancellation()

        // Keep the active key stable from the final protection check through the save.
        let removed = try coordinator.withActiveProjectionKey { latestActiveKey in
            let latestActiveProjection = projections.first { $0.projectionKey == latestActiveKey }
            let latestActiveID = latestActiveProjection?.id
            let removed = deletionCandidates.filter { $0.id != latestActiveID }

            let didRecordPassedContext = activeProjection.map { $0.lastViewedAt != now } ?? false
            activeProjection?.lastViewedAt = now
            let didRecordCurrentContext = latestActiveProjection.map { $0.lastViewedAt != now } ?? false
            latestActiveProjection?.lastViewedAt = now

            for projection in removed {
                modelContext.delete(projection)
            }
            if Task.isCancelled {
                modelContext.rollback()
                throw CancellationError()
            }
            if removed.isEmpty == false || didRecordPassedContext || didRecordCurrentContext {
                try saveProjection(named: "Home Projection Retention Save")
            }
            return removed
        }

        // Stage candidates even when the active context has no row yet. A later sweep
        // deletes only rows that remain outside the active, fallback, and recent sets.
        let nextPendingIDs = currentCandidateIDs.subtracting(removed.map(\.id))
        UserDefaults.standard.set(
            nextPendingIDs.map(\.uuidString).sorted(),
            forKey: scopedPendingRetentionIDsDefaultsKey
        )
    }

    private static func isMoreRecentlyUseful(_ lhs: HomeProjection, _ rhs: HomeProjection) -> Bool {
        let lhsUsefulAt = max(lhs.updatedAt, lhs.lastViewedAt ?? .distantPast)
        let rhsUsefulAt = max(rhs.updatedAt, rhs.lastViewedAt ?? .distantPast)
        if lhsUsefulAt != rhsUsefulAt { return lhsUsefulAt > rhsUsefulAt }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.projectionKey < rhs.projectionKey
    }

    func fetchOrCreateProjection(
        for context: LocationContext,
        viewedAt: Date = .now
    ) throws -> HomeProjectionRecord {
        let projection = try fetchOrCreateModel(
            for: context,
            touchedAt: viewedAt,
            viewedAt: viewedAt,
            persistsExplicitly: true
        )
        return projection.record
    }

    func updateWeather(
        _ weather: SummaryWeather?,
        for context: LocationContext,
        loadedAt: Date = .now
    ) throws -> HomeProjectionRecord {
        let projection = try fetchOrCreateModel(for: context, touchedAt: loadedAt)
        projection.weatherPayload = weather.map(HomeProjectionWeatherPayload.init(summary:))
        projection.lastWeatherLoadAt = loadedAt
        projection.updatedAt = loadedAt
        try saveProjection(named: "Projection Weather Save")
        return projection.record
    }

    func updateAirQuality(
        _ airQuality: AirQualityCurrentResponse,
        for context: LocationContext,
        loadedAt: Date = .now
    ) throws -> HomeProjectionRecord {
        let projectionKey = HomeProjection.projectionKey(for: context)
        if let existing = try fetchProjection(withKey: projectionKey),
           let observedAt = existing.airQualityObservedAt,
           airQuality.observedAt < observedAt {
            return existing.record
        }

        let projection = try fetchOrCreateModel(for: context, touchedAt: loadedAt)
        projection.setAirQuality(airQuality)
        projection.lastAirQualityLoadAt = loadedAt
        projection.updatedAt = loadedAt
        try saveProjection(named: "Projection Air Quality Save")
        return projection.record
    }

    func updateStormSetup(
        _ stormSetup: StormSetupCurrentResponse,
        for context: LocationContext,
        loadedAt: Date = .now
    ) throws -> HomeProjectionRecord {
        let payload = try StormSetupCurrentResponsePersistenceCodec.encode(stormSetup)
        let projection = try fetchOrCreateModel(for: context, touchedAt: loadedAt)
        projection.stormSetupCurrentResponseData = payload
        projection.lastStormSetupLoadAt = loadedAt
        projection.updatedAt = loadedAt
        try saveProjection(named: "Projection Storm Setup Save")
        return projection.record
    }

    func updateSlowProducts(
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel?,
        convectiveSource: SpcMapSourceIdentity? = nil,
        fireSource: SpcMapSourceIdentity? = nil,
        for context: LocationContext,
        loadedAt: Date = .now
    ) async throws -> RiskProfileChange? {
        try await commitCore(
            .init(
                slowProducts: (stormRisk, severeRisk, fireRisk),
                convectiveSource: convectiveSource,
                fireSource: fireSource
            ),
            for: context,
            loadedAt: loadedAt
        ).riskProfileChange
    }

    func updateHotAlerts(
        alerts: [AlertDTO],
        mesos: [MdDTO],
        for context: LocationContext,
        loadedAt: Date = .now
    ) async throws -> HomeProjectionRecord {
        let projection = try fetchOrCreateModel(for: context, touchedAt: loadedAt)
        projection.activeAlerts = alerts
        projection.activeMesos = mesos
        projection.lastHotAlertsLoadAt = loadedAt
        projection.updatedAt = loadedAt
        try saveProjection(named: "Projection Hot Alerts Save")
        let record = projection.record
        acceptedWidgetPublication = makeWidgetPublication(for: record)
        awarenessProjectionKey = record.projectionKey
        await publishAcceptedAwareness()
        return record
    }

    func commitFire(
        _ commit: HomeFireProjectionCommit, now: @Sendable () -> Date = Date.init
    ) async throws -> HomeFireProjectionRecord? {
        let assessment = commit.assessment
        #if DEBUG
        await HomeFireAssessmentDelivery.observer?(assessment)
        #endif
        guard modelContainer.schema.entities.contains(where: { $0.name == "HomeFireProjection" }),
              let h3Cell = assessment.observation.h3Cell else { return nil }

        let committed: HomeFireProjectionRecord? = try SpcMapBatchPersistenceRepo.fireCommitLock.withLock {
            let context = ModelContext(modelContainer)
            context.autosaveEnabled = false
            guard let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context),
                  source.id == assessment.revision else { return nil }

            func save(ifLatest latest: LocationSnapshot?) throws -> HomeFireProjectionRecord? {
                if let latest, latest.timestamp >= assessment.observation.timestamp,
                   !latest.hasSameObservation(as: assessment.observation) { return nil }

                try Task.checkCancellation()
                let previous = try context.fetch(FetchDescriptor<HomeFireProjection>())
                guard !previous.contains(where: { $0.record.observation.timestamp > assessment.observation.timestamp })
                else { return nil }
                for prior in previous { context.delete(prior) }
                let projection = HomeFireProjection(
                    assessment: assessment, h3Cell: h3Cell, acceptingRevision: commit.acceptingRevision
                )
                context.insert(projection)
                let savedAt = now()
                guard assessment.evaluatedAt <= savedAt, savedAt < commit.observationExpiresAt,
                      source.isEffective(at: savedAt, acceptingRevision: commit.acceptingRevision),
                      BackgroundRefreshExecutionContext.current.map({
                          ContinuousClock().now < $0.budget.workDeadline
                      }) ?? true else { return nil }
                try Task.checkCancellation()
                try saveProjection(named: "Fire Projection Save", in: context)
                return projection.record
            }

            if let authority = commit.observationAuthority {
                return try authority.withLatest { try save(ifLatest: $0) }
            }
            return try save(ifLatest: nil)
        }
        if committed != nil {
            let regional = (try? acceptedRegionalProjection(retainPrior: true)) ?? acceptedWidgetPublication?.projection
            let publication = makeWidgetPublication(for: regional)
            acceptedWidgetPublication = publication
            await publishAwareness(regional: regional, fire: publication.fire)
        }
        return committed
    }

    func currentFireProjection(for observation: LocationSnapshot) async throws -> HomeFireProjectionRecord? {
        try currentFireProjection(for: observation, observationAuthority: nil)
    }

    func currentFireProjection(
        for observation: LocationSnapshot, observationAuthority: LocationObservationAuthority?,
        now: @Sendable () -> Date = Date.init
    ) throws -> HomeFireProjectionRecord? {
        try SpcMapBatchPersistenceRepo.fireCommitLock.withLock {
            func read(ifLatest latest: LocationSnapshot?) throws -> HomeFireProjectionRecord? {
                if let latest, latest.timestamp >= observation.timestamp,
                   !latest.hasSameObservation(as: observation) { return nil }
                let context = ModelContext(modelContainer)
                let projections = try context.fetch(FetchDescriptor<HomeFireProjection>())
                guard projections.count == 1, let record = projections.first?.record else { return nil }
                let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context)
                return record.applies(to: observation, source: source, at: now()) ? record : nil
            }
            if let observationAuthority {
                return try observationAuthority.withLatest { try read(ifLatest: $0) }
            }
            return try read(ifLatest: nil)
        }
    }

    func commitCore(
        _ commit: HomeProjectionCoreCommit,
        for context: LocationContext,
        loadedAt: Date = .now
    ) async throws -> HomeProjectionCommitAcknowledgement {
        func save(day1Risk: SPCDay1LocalRisk?) throws -> CoreSaveResult {
            guard let fire = commit.committedFire else {
                return try saveCore(commit, for: context, loadedAt: loadedAt, day1Risk: day1Risk)
            }
            return try SpcMapBatchPersistenceRepo.fireCommitLock.withLock {
                func save(ifLatest latest: LocationSnapshot?) throws -> CoreSaveResult {
                    let accepted = comparableFire(fire, for: context, latest: latest)
                    return try saveCore(commit, for: context, loadedAt: loadedAt, day1Risk: day1Risk, fire: accepted)
                }
                if let authority = fire.observationAuthority {
                    return try authority.withLatest { try save(ifLatest: $0) }
                }
                return try save(ifLatest: nil)
            }
        }

        let saved: CoreSaveResult
        if let risk = commit.day1Risk, commit.slowProducts != nil {
            saved = try retentionCoordinator.withActiveProjectionKey { activeKey in
                guard activeKey == nil || activeKey == HomeProjection.projectionKey(for: context) else {
                    throw CancellationError()
                }
                return try SpcMapBatchPersistenceRepo.day1CommitLock.withLock {
                    try Task.checkCancellation()
                    let revision = try? SpcMapBatchPersistenceRepo.acceptedDay1Revision(in: ModelContext(modelContainer))
                    let point = context.snapshot.coordinates
                    let usable = revision?.id == risk.revision
                        && revision?.isEffective(at: .now, newlyAcceptedSource: commit.convectiveSource) == true
                        && risk.latitude == point.latitude && risk.longitude == point.longitude
                    return try save(day1Risk: usable ? risk : nil)
                }
            }
        } else {
            saved = try save(day1Risk: nil)
        }
        let acknowledgement = HomeProjectionCommitAcknowledgement(
            record: saved.record, riskProfileChange: saved.change, acceptedDay1Risk: saved.day1Risk,
            widgetPublication: makeWidgetPublication(for: saved.record)
        )
        if saved.acceptsRisk || commit.hotAlerts != nil {
            acceptedWidgetPublication = acknowledgement.widgetPublication
            awarenessProjectionKey = acknowledgement.record.projectionKey
            await publishAcceptedAwareness()
        }
        return acknowledgement
    }

    /// Recheck the acknowledged point while holding both source and observation authority through the save.
    private func comparableFire(
        _ commit: HomeFireProjectionCommit, for context: LocationContext, latest: LocationSnapshot?
    ) -> (risk: FireRiskLevel, source: SpcMapSourceIdentity)? {
        let assessment = commit.assessment
        guard assessment.observation.hasSameObservation(as: context.snapshot),
              assessment.observation.h3Cell == context.h3Cell,
              latest.map({ $0.timestamp < assessment.observation.timestamp
                  || $0.hasSameObservation(as: assessment.observation) }) ?? true else { return nil }
        let readContext = ModelContext(modelContainer)
        guard let source = try? SpcMapBatchPersistenceRepo.acceptedFireRevision(in: readContext),
              source.id == assessment.revision, let identity = source.source,
              let rows = try? readContext.fetch(FetchDescriptor<HomeFireProjection>()),
              rows.count == 1, let record = rows.first?.record,
              record.revision == assessment.revision,
              record.observation.hasSameObservation(as: assessment.observation),
              let risk = record.risk else { return nil }
        let now = Date()
        guard !Task.isCancelled, now < commit.observationExpiresAt,
              source.isEffective(at: now, acceptingRevision: commit.acceptingRevision),
              BackgroundRefreshExecutionContext.current.map({
                  ContinuousClock().now < $0.budget.workDeadline
              }) ?? true else { return nil }
        return (risk, identity)
    }

    func day1Risk(for context: LocationContext, newlyAcceptedSource: SpcMapSourceIdentity?) async -> HomeDay1RiskQuery {
        day1Risk(for: context.snapshot, newlyAcceptedSource: newlyAcceptedSource)
    }

    /// Retained geometry does not require a regional context, nor may it reuse an undated empty.
    func retainedDay1Risk(for observation: LocationSnapshot) -> SPCDay1LocalRisk? {
        guard case .available(let risk) = day1Risk(for: observation, newlyAcceptedSource: nil) else { return nil }
        return risk
    }

    private func day1Risk(
        for observation: LocationSnapshot, newlyAcceptedSource: SpcMapSourceIdentity?
    ) -> HomeDay1RiskQuery {
        guard !Task.isCancelled else { return .unavailable }
        guard modelContainer.schema.entities.contains(where: { $0.name == "SPCAcceptedDay1Convective" }) else {
            return .unsupported
        }
        do {
            let risk = try SpcMapBatchPersistenceRepo.day1CommitLock.withLock {
                try Task.checkCancellation()
                return try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
                    in: ModelContext(modelContainer), for: observation.coordinates, at: .now,
                    newlyAcceptedSource: newlyAcceptedSource
                )
            }
            return risk.map(HomeDay1RiskQuery.available) ?? .unavailable
        } catch is CancellationError {
            return .unavailable
        } catch {
            Logger.appHomeRefresh.error("Unable to assess accepted Day 1 convective geometry")
            return .unavailable
        }
    }

    private typealias CoreSaveResult = (
        record: HomeProjectionRecord, change: RiskProfileChange?, day1Risk: SPCDay1LocalRisk?, acceptsRisk: Bool
    )

    private func saveCore(
        _ commit: HomeProjectionCoreCommit,
        for context: LocationContext,
        loadedAt: Date,
        day1Risk: SPCDay1LocalRisk?,
        fire: (risk: FireRiskLevel, source: SpcMapSourceIdentity)? = nil
    ) throws -> CoreSaveResult {
        let updatesConvective = day1Risk != nil || (commit.day1Risk == nil && commit.updatesConvectiveRisk)
        let updatesFire = fire != nil || (commit.committedFire == nil && commit.updatesFireRisk)
        let reprojectsRetainedDay1Risk = day1Risk.map { $0.source != commit.convectiveSource } ?? false
        let projection = try fetchOrCreateModel(for: context, touchedAt: loadedAt)
        let persistedProfile = RiskProfile(
            stormRisk: projection.stormRisk,
            severeRisk: projection.severeRisk,
            fireRisk: projection.fireRisk
        )
        var eligibleDimensions: [RiskProfileDimension] = []
        var previousStormRisk: StormRiskLevel?
        var previousSevereRisk: SevereWeatherThreat?
        var previousFireRisk: FireRiskLevel?

        if let weather = commit.weather {
            projection.weatherPayload = weather.map(HomeProjectionWeatherPayload.init(summary:))
            projection.lastWeatherLoadAt = loadedAt
        }
        if let slowProducts = commit.slowProducts {
            if updatesConvective {
                projection.stormRisk = day1Risk?.storm ?? slowProducts.stormRisk
                projection.severeRisk = day1Risk?.severe ?? slowProducts.severeRisk
            }
            if updatesFire {
                projection.fireRisk = fire?.risk ?? slowProducts.fireRisk
            }
            let currentProfile = RiskProfile(
                stormRisk: projection.stormRisk,
                severeRisk: projection.severeRisk,
                fireRisk: projection.fireRisk
            )
            previousStormRisk = currentProfile.stormRisk
            previousSevereRisk = currentProfile.severeRisk
            previousFireRisk = currentProfile.fireRisk

            if updatesConvective,
               let previousProfile = try processComparisonBaseline(
                   for: .convective,
                   projection: projection,
                   context: context,
                   acceptedSource: day1Risk?.source ?? commit.convectiveSource,
                   currentProfile: currentProfile,
                   persistedProfile: persistedProfile,
                   mode: commit.updatesConvectiveRisk ? commit.riskComparisonMode : .observeOnly
               ) {
                previousStormRisk = previousProfile.stormRisk
                previousSevereRisk = previousProfile.severeRisk
                eligibleDimensions.append(contentsOf: [.storm, .severe])
            }
            if updatesFire,
               let previousProfile = try processComparisonBaseline(
                   for: .fire,
                   projection: projection,
                   context: context,
                   acceptedSource: fire?.source ?? commit.fireSource,
                   currentProfile: currentProfile,
                   persistedProfile: persistedProfile,
                   mode: commit.riskComparisonMode
               ) {
                previousFireRisk = previousProfile.fireRisk
                eligibleDimensions.append(.fire)
            }
            if let day1Risk {
                projection.lastSlowProductsLoadAt = reprojectsRetainedDay1Risk ? day1Risk.acceptedAt : loadedAt
            } else if updatesConvective && updatesFire {
                projection.lastSlowProductsLoadAt = loadedAt
            }
        }
        if let hotAlerts = commit.hotAlerts {
            projection.activeAlerts = hotAlerts.alerts
            projection.activeMesos = hotAlerts.mesos
            projection.lastHotAlertsLoadAt = loadedAt
        }

        projection.updatedAt = loadedAt
        try saveProjection(named: "Projection Core Save")
        return (
            record: projection.record,
            change: .init(
                previous: commit.slowProducts.map { _ in
                    RiskProfile(
                        stormRisk: previousStormRisk,
                        severeRisk: previousSevereRisk,
                        fireRisk: previousFireRisk
                    )
                },
                current: commit.slowProducts.flatMap { _ in
                    RiskProfile(
                        stormRisk: projection.stormRisk,
                        severeRisk: projection.severeRisk,
                        fireRisk: projection.fireRisk
                    )
                },
                projectionKey: projection.projectionKey,
                comparisonLocationKey: HomeProjection.riskComparisonLocationKey(for: context),
                locationSummary: projection.placemarkSummary,
                eligibleDimensions: eligibleDimensions
            ),
            day1Risk: day1Risk,
            acceptsRisk: commit.slowProducts != nil && (updatesConvective || updatesFire)
        )
    }

    private enum RiskComparisonDomain {
        case convective
        case fire
    }

    /// Returns the prior background-consumed profile only for a forecast transition at the same H3 cell or a
    /// location transition under the same accepted source. Foreground writes update observed source metadata but
    /// never consume the notification baseline.
    private func processComparisonBaseline(
        for domain: RiskComparisonDomain,
        projection: HomeProjection,
        context: LocationContext,
        acceptedSource: SpcMapSourceIdentity?,
        currentProfile: RiskProfile,
        persistedProfile: RiskProfile,
        mode: HomeProjectionCoreCommit.RiskComparisonMode
    ) throws -> RiskProfile? {
        let locationKey = HomeProjection.riskComparisonLocationKey(for: context)
        let acceptedSourceKey = acceptedSource?.persistenceToken
        let comparisonProjections = try fetchComparisonProjections(for: domain)
        let activeBaseline = activeComparisonBaseline(
            for: domain,
            in: comparisonProjections,
            currentProjection: projection,
            persistedProfile: persistedProfile
        )
        let localState = comparisonState(
            for: domain,
            projection: projection,
            legacyProfile: persistedProfile
        )
        let observedSourceKey = acceptedSourceKey
            ?? localState?.observedSourceKey
            ?? activeBaseline?.state.observedSourceKey
            ?? activeBaseline?.state.baselineSourceKey

        if mode == .observeOnly {
            let state: RiskComparisonBaselineState
            if comparisonLocationKey(for: domain, projection: projection) != nil,
               let localState {
                state = .init(
                    baselineSourceKey: localState.baselineSourceKey,
                    observedSourceKey: observedSourceKey,
                    profile: localState.profile
                )
            } else {
                state = .init(
                    baselineSourceKey: nil,
                    observedSourceKey: observedSourceKey,
                    profile: nil
                )
            }
            setComparisonState(
                for: domain,
                projection: projection,
                locationKey: comparisonLocationKey(for: domain, projection: projection),
                state: state
            )
            return nil
        }

        let isForecastTransition = activeBaseline?.locationKey == locationKey
            && activeBaseline?.state.baselineSourceKey != nil
            && observedSourceKey != nil
            && observedSourceKey != activeBaseline?.state.baselineSourceKey
        let isLocationTransition = activeBaseline?.locationKey != locationKey
            && activeBaseline?.state.baselineSourceKey != nil
            && observedSourceKey == activeBaseline?.state.baselineSourceKey
        let previousProfile = isForecastTransition || isLocationTransition
            ? activeBaseline?.state.profile
            : nil

        invalidateOtherComparisonBaselines(
            for: domain,
            in: comparisonProjections,
            keeping: projection
        )
        setComparisonState(
            for: domain,
            projection: projection,
            locationKey: locationKey,
            state: .init(
                baselineSourceKey: observedSourceKey,
                observedSourceKey: observedSourceKey,
                profile: domainProfile(for: domain, from: currentProfile)
            )
        )
        return previousProfile
    }

    private func activeComparisonBaseline(
        for domain: RiskComparisonDomain,
        in projections: [HomeProjection],
        currentProjection: HomeProjection,
        persistedProfile: RiskProfile
    ) -> (locationKey: String, state: RiskComparisonBaselineState)? {
        projections.lazy.compactMap { projection in
            guard let storedLocationKey = self.comparisonLocationKey(for: domain, projection: projection),
                  let state = self.comparisonState(
                      for: domain,
                      projection: projection,
                      legacyProfile: projection.id == currentProjection.id ? persistedProfile : nil
                  ),
                  state.baselineSourceKey != nil,
                  state.profile != nil else {
                return nil
            }
            return (self.normalizedComparisonLocationKey(storedLocationKey, projection: projection), state)
        }.first
    }

    private func fetchComparisonProjections(for domain: RiskComparisonDomain) throws -> [HomeProjection] {
        let descriptor: FetchDescriptor<HomeProjection>
        switch domain {
        case .convective:
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.convectiveRiskComparisonLocationKey != nil || $0.convectiveRiskComparisonSourceKey != nil
                },
                sortBy: [
                    SortDescriptor(\.updatedAt, order: .reverse),
                    SortDescriptor(\.projectionKey, order: .forward)
                ]
            )
        case .fire:
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.fireRiskComparisonLocationKey != nil || $0.fireRiskComparisonSourceKey != nil
                },
                sortBy: [
                    SortDescriptor(\.updatedAt, order: .reverse),
                    SortDescriptor(\.projectionKey, order: .forward)
                ]
            )
        }
        let projections = try modelContext.fetch(descriptor)
        recordFetchedRows(projections.count)
        return projections
    }

    private func invalidateOtherComparisonBaselines(
        for domain: RiskComparisonDomain,
        in projections: [HomeProjection],
        keeping projection: HomeProjection
    ) {
        for other in projections where other.id != projection.id {
            setComparisonState(for: domain, projection: other, locationKey: nil, state: nil)
        }
    }

    private func comparisonLocationKey(
        for domain: RiskComparisonDomain,
        projection: HomeProjection
    ) -> String? {
        switch domain {
        case .convective: projection.convectiveRiskComparisonLocationKey
        case .fire: projection.fireRiskComparisonLocationKey
        }
    }

    private func comparisonState(
        for domain: RiskComparisonDomain,
        projection: HomeProjection,
        legacyProfile: RiskProfile? = nil
    ) -> RiskComparisonBaselineState? {
        let token: String?
        switch domain {
        case .convective: token = projection.convectiveRiskComparisonSourceKey
        case .fire: token = projection.fireRiskComparisonSourceKey
        }
        return RiskComparisonBaselineState.decode(
            token,
            legacyProfile: domainProfile(
                for: domain,
                from: legacyProfile ?? RiskProfile(
                    stormRisk: projection.stormRisk,
                    severeRisk: projection.severeRisk,
                    fireRisk: projection.fireRisk
                )
            )
        )
    }

    private func normalizedComparisonLocationKey(
        _ storedLocationKey: String,
        projection: HomeProjection
    ) -> String {
        guard storedLocationKey.hasPrefix("h3-r8:") == false else { return storedLocationKey }
        return "h3-r8:\(projection.h3Cell)"
    }

    private func domainProfile(for domain: RiskComparisonDomain, from profile: RiskProfile) -> RiskProfile {
        switch domain {
        case .convective:
            RiskProfile(stormRisk: profile.stormRisk, severeRisk: profile.severeRisk, fireRisk: nil)
        case .fire:
            RiskProfile(stormRisk: nil, severeRisk: nil, fireRisk: profile.fireRisk)
        }
    }

    private func setComparisonState(
        for domain: RiskComparisonDomain,
        projection: HomeProjection,
        locationKey: String?,
        state: RiskComparisonBaselineState?
    ) {
        let sourceKey = state?.persistenceToken
        let didChange: Bool
        switch domain {
        case .convective:
            didChange = projection.convectiveRiskComparisonLocationKey != locationKey
                || projection.convectiveRiskComparisonSourceKey != sourceKey
            projection.convectiveRiskComparisonLocationKey = locationKey
            projection.convectiveRiskComparisonSourceKey = sourceKey
        case .fire:
            didChange = projection.fireRiskComparisonLocationKey != locationKey
                || projection.fireRiskComparisonSourceKey != sourceKey
            projection.fireRiskComparisonLocationKey = locationKey
            projection.fireRiskComparisonSourceKey = sourceKey
        }
        recordComparisonBaselineWrite(didChange: didChange)
    }

    private func fetchOrCreateModel(
        for context: LocationContext,
        touchedAt: Date,
        viewedAt: Date? = nil,
        persistsExplicitly: Bool = false
    ) throws -> HomeProjection {
        if let existing = try fetchProjection(withKey: HomeProjection.projectionKey(for: context)) {
            let displayName = matchesDisplayObservation(existing.record, context) ? existing.placemarkSummary : nil
            existing.updateLocationContext(context, touchedAt: touchedAt, viewedAt: viewedAt)
            if existing.placemarkSummary == nil { existing.placemarkSummary = displayName }
            if persistsExplicitly {
                try saveProjection(named: "Projection Touch Save")
            }
            return existing
        }

        let projection = HomeProjection(context: context, createdAt: touchedAt, lastViewedAt: viewedAt)
        modelContext.insert(projection)
        if persistsExplicitly {
            try saveProjection(named: "Projection Create Save")
        }
        return projection
    }

    private func saveProjection(named name: StaticString, in context: ModelContext? = nil) throws {
        let context = context ?? modelContext
        let interval = performanceSignposter.beginInterval(name)
        defer { performanceSignposter.endInterval(name, interval) }
        do {
#if DEBUG
            if failsNextSaveForTesting {
                failsNextSaveForTesting = false
                throw HomeProjectionStoreTestingError.injectedSaveFailure
            }
#endif
            try context.save()
            recordSave()
        } catch {
            context.rollback()
            throw error
        }
    }

    private func fetchProjection(withKey projectionKey: String) throws -> HomeProjection? {
        let predicate = #Predicate<HomeProjection> { projection in
            projection.projectionKey == projectionKey
        }
        var descriptor = FetchDescriptor<HomeProjection>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        let projections = try modelContext.fetch(descriptor)
        recordFetchedRows(projections.count)
        return projections.first
    }

    private func fetchLatestProjection() throws -> HomeProjection? {
        var descriptor = FetchDescriptor<HomeProjection>(
            sortBy: [
                SortDescriptor(\.updatedAt, order: .reverse),
                SortDescriptor(\.createdAt, order: .reverse),
                SortDescriptor(\.projectionKey, order: .forward)
            ]
        )
        descriptor.fetchLimit = 1
        let projections = try modelContext.fetch(descriptor)
        recordFetchedRows(projections.count)
        return projections.first
    }

    private func fetchLatestAwarenessProjection() throws -> HomeProjection? {
        // Take one candidate per independently accepted domain, then compare their acceptance times.
        // This bounds hydration to two rows without sorting by unrelated Home modification time.
        var riskDescriptor = FetchDescriptor<HomeProjection>(
            predicate: #Predicate<HomeProjection> { $0.lastSlowProductsLoadAt != nil },
            sortBy: [
                SortDescriptor(\.lastSlowProductsLoadAt, order: .reverse),
                SortDescriptor(\.projectionKey, order: .forward)
            ]
        )
        var alertDescriptor = FetchDescriptor<HomeProjection>(
            predicate: #Predicate<HomeProjection> { $0.lastHotAlertsLoadAt != nil },
            sortBy: [
                SortDescriptor(\.lastHotAlertsLoadAt, order: .reverse),
                SortDescriptor(\.projectionKey, order: .forward)
            ]
        )
        riskDescriptor.fetchLimit = 1
        alertDescriptor.fetchLimit = 1
        let risks = try modelContext.fetch(riskDescriptor)
        let alerts = try modelContext.fetch(alertDescriptor)
        recordFetchedRows(risks.count)
        recordFetchedRows(alerts.count)
        return (risks + alerts).sorted { lhs, rhs in
            let lhsAccepted = max(lhs.lastSlowProductsLoadAt ?? .distantPast, lhs.lastHotAlertsLoadAt ?? .distantPast)
            let rhsAccepted = max(rhs.lastSlowProductsLoadAt ?? .distantPast, rhs.lastHotAlertsLoadAt ?? .distantPast)
            if lhsAccepted != rhsAccepted { return lhsAccepted > rhsAccepted }
            return lhs.projectionKey < rhs.projectionKey
        }.first
    }

    private func recordFetchedRows(_ count: Int) {
#if DEBUG
        operationMetrics.fetchCount += 1
        operationMetrics.rowsFetched += count
#endif
    }

    private func recordComparisonBaselineWrite(didChange: Bool) {
#if DEBUG
        operationMetrics.comparisonBaselineWriteCount += 1
        if didChange {
            operationMetrics.comparisonBaselineChangedCount += 1
        }
#endif
    }

    private func recordSave() {
#if DEBUG
        operationMetrics.saveCount += 1
#endif
    }
}

#if DEBUG
struct HomeProjectionStoreOperationMetrics: Sendable, Equatable {
    var fetchCount = 0
    var rowsFetched = 0
    var comparisonBaselineWriteCount = 0
    var comparisonBaselineChangedCount = 0
    var saveCount = 0
}

private enum HomeProjectionStoreTestingError: Error {
    case injectedSaveFailure
}
#endif

extension HomeProjectionStore: HomeProjectionPersisting {}
extension HomeProjectionStore: AcceptedHomeMesoReading {}
