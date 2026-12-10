//
//  HomeIngestionExecutor.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import CoreLocation
import Foundation
import OSLog
import ArcusCore

enum HomeIngestionProgressScope: Sendable, Hashable {
    case location(HomeIngestionLane)
    case lane(HomeIngestionLane, refreshKey: LocationContext.RefreshKey? = nil)
    case day1Products
    case fireProducts(refreshKey: LocationContext.RefreshKey?)
    case outlook(refreshKey: LocationContext.RefreshKey?)
}

enum HomeIngestionProgressEvent: Sendable, Equatable {
    case started(HomeIngestionProgressScope)
    case completed(HomeIngestionProgressScope)
    case skipped(HomeIngestionProgressScope)
}

struct HomeIngestionProgress: Sendable {
    let runID: UUID
    private(set) var revision = 0
    private(set) var latestEvent: HomeIngestionProgressEvent?
    private(set) var activeScopes: Set<HomeIngestionProgressScope> = []
    private(set) var stormSetupRefreshKey: LocationContext.RefreshKey?

    init(runID: UUID) {
        self.runID = runID
    }

    var replay: Self {
        var snapshot = self
        snapshot.latestEvent = nil
        return snapshot
    }

    mutating func record(_ event: HomeIngestionProgressEvent) {
        revision += 1
        latestEvent = event
        switch event {
        case .started(let scope):
            activeScopes.insert(scope)
        case .completed(let scope), .skipped(let scope):
            activeScopes.remove(scope)
        }
    }

    mutating func recordStormSetupActivity(_ key: LocationContext.RefreshKey?) -> Bool {
        guard stormSetupRefreshKey != key else { return false }
        stormSetupRefreshKey = key
        latestEvent = nil
        revision += 1
        return true
    }
}

typealias HomeIngestionProgressHandler = @Sendable (HomeIngestionProgress) async -> Void

struct HomeIngestionCorePublication: Sendable, Equatable {
    var acceptedDay1: HomeVisibleRevision.Day1.Accepted? = nil
    let locationSnapshot: LocationSnapshot?
    let refreshKey: LocationContext.RefreshKey?
    let hasAcceptedCoreSnapshot: Bool
    let weatherRefreshResult: HomeWeatherRefreshResult
    let stormRisk: StormRiskLevel?
    let severeRisk: SevereWeatherThreat?
    let fireRisk: FireRiskLevel?
    let mesos: [MdDTO]
    let alerts: [AlertDTO]
    let hasAcceptedAlertSnapshot: Bool
    let outlooks: [ConvectiveOutlookDTO]
    let latestOutlook: ConvectiveOutlookDTO?
    let includesOutlookSnapshot: Bool
    let hasAcceptedOutlookSnapshot: Bool
    let hasAcceptedOutlookCollection: Bool

    init(snapshot: HomeSnapshot, hasAcceptedCoreSnapshot: Bool = true) {
        locationSnapshot = snapshot.locationSnapshot
        refreshKey = snapshot.refreshKey
        self.hasAcceptedCoreSnapshot = hasAcceptedCoreSnapshot
        weatherRefreshResult = snapshot.weatherRefreshResult
        stormRisk = snapshot.stormRisk
        severeRisk = snapshot.severeRisk
        fireRisk = snapshot.fireRisk
        mesos = snapshot.mesos
        alerts = snapshot.alerts
        hasAcceptedAlertSnapshot = true
        outlooks = snapshot.outlooks
        latestOutlook = snapshot.latestOutlook
        includesOutlookSnapshot = true
        hasAcceptedOutlookSnapshot = snapshot.freshness.lastOutlookSyncAt != nil
        hasAcceptedOutlookCollection = snapshot.hasAcceptedOutlookCollection
    }

    init(snapshot: HomeSnapshot, retainedProjection: HomeProjectionRecord) {
        locationSnapshot = retainedProjection.locationSnapshot
        refreshKey = snapshot.refreshKey
        hasAcceptedCoreSnapshot = false
        weatherRefreshResult = .skipped
        stormRisk = retainedProjection.stormRisk
        severeRisk = retainedProjection.severeRisk
        fireRisk = retainedProjection.fireRisk
        mesos = retainedProjection.activeMesos
        alerts = retainedProjection.activeAlerts
        hasAcceptedAlertSnapshot = retainedProjection.lastHotAlertsLoadAt != nil
        outlooks = snapshot.outlooks
        latestOutlook = snapshot.latestOutlook
        includesOutlookSnapshot = true
        hasAcceptedOutlookSnapshot = snapshot.freshness.lastOutlookSyncAt != nil
        hasAcceptedOutlookCollection = snapshot.hasAcceptedOutlookCollection
    }

    init(
        snapshot: HomeSnapshot,
        acknowledgedProjection: HomeProjectionRecord,
        hasAcceptedCoreSnapshot: Bool = true,
        includesOutlookSnapshot: Bool = true
    ) {
        locationSnapshot = acknowledgedProjection.locationSnapshot
        refreshKey = snapshot.refreshKey
        self.hasAcceptedCoreSnapshot = hasAcceptedCoreSnapshot
        weatherRefreshResult = snapshot.weatherRefreshResult
        stormRisk = acknowledgedProjection.stormRisk
        severeRisk = acknowledgedProjection.severeRisk
        fireRisk = acknowledgedProjection.fireRisk
        mesos = acknowledgedProjection.activeMesos
        alerts = acknowledgedProjection.activeAlerts
        hasAcceptedAlertSnapshot = acknowledgedProjection.lastHotAlertsLoadAt != nil
        outlooks = snapshot.outlooks
        latestOutlook = snapshot.latestOutlook
        self.includesOutlookSnapshot = includesOutlookSnapshot
        hasAcceptedOutlookSnapshot = snapshot.freshness.lastOutlookSyncAt != nil
        hasAcceptedOutlookCollection = snapshot.hasAcceptedOutlookCollection
    }
}

enum HomeAirQualityPublicationOutcome: Sendable, Equatable {
    case replace(AirQualityCurrentResponse)
    case preserve

    var replacement: AirQualityCurrentResponse? {
        guard case .replace(let response) = self else { return nil }
        return response
    }
}

struct HomeIngestionEnrichmentPublication: Sendable, Equatable {
    let refreshKey: LocationContext.RefreshKey?
    let stormSetup: StormSetupDTO?
    let stormSetupCurrentResponse: StormSetupCurrentResponse?
    let airQualityOutcome: HomeAirQualityPublicationOutcome

    init(
        snapshot: HomeSnapshot,
        airQualityOutcome: HomeAirQualityPublicationOutcome? = nil
    ) {
        refreshKey = snapshot.refreshKey
        stormSetup = snapshot.stormSetup
        stormSetupCurrentResponse = snapshot.stormSetupCurrentResponse
        self.airQualityOutcome = airQualityOutcome ?? snapshot.airQuality.map(HomeAirQualityPublicationOutcome.replace) ?? .preserve
    }
}

struct HomeIngestionPublication: Sendable, Equatable {
    enum Stage: Sendable, Equatable {
        case core(HomeIngestionCorePublication)
        case coreSuppressed
        case stormSetupStarted(LocationContext.RefreshKey)
        case stormSetupFinished(LocationContext.RefreshKey, HomeStormSetupIngestion.RefreshDecision)
        case enrichment(HomeIngestionEnrichmentPublication)
    }

    let runID: UUID
    let stage: Stage
}

typealias HomeIngestionPublicationHandler = @Sendable (HomeIngestionPublication) async -> Void

struct HomeIngestionRunProgress: Sendable {
    let runID: UUID
    let markHotAlertsCompleted: @Sendable () async -> Void
    let report: @Sendable (HomeIngestionProgressEvent) async -> Void
    let publish: HomeIngestionPublicationHandler

    init(
        runID: UUID = UUID(),
        markHotAlertsCompleted: @escaping @Sendable () async -> Void,
        report: @escaping @Sendable (HomeIngestionProgressEvent) async -> Void,
        publish: @escaping HomeIngestionPublicationHandler = { _ in }
    ) {
        self.runID = runID
        self.markHotAlertsCompleted = markHotAlertsCompleted
        self.report = report
        self.publish = publish
    }

    static let none = HomeIngestionRunProgress(
        markHotAlertsCompleted: {},
        report: { _ in }
    )
}

@MainActor
protocol HomeContextPreparing: AnyObject, Sendable {
    func prepareCurrentLocationContext(
        requiresFreshLocation: Bool,
        showsAuthorizationPrompt: Bool,
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        authorizationTimeout: Double,
        locationTimeout: Double,
        maximumAcceptedLocationAge: TimeInterval,
        placemarkTimeout: Double
    ) async -> LocationContext?

    func fireObservation(
        fallback: LocationSnapshot?, allowsScheduledReuse: Bool, requiresAlwaysAuthorization: Bool
    ) async -> LocationSnapshot?
    var fireObservationAuthority: LocationObservationAuthority? { get }
    func currentPreparedContext() async -> LocationContext?
    func prepareScheduledBackgroundLocationContext(
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        authorizationTimeout: Double,
        locationTimeout: Double,
        maximumAcceptedLocationAge: TimeInterval,
        placemarkTimeout: Double
    ) async -> LocationContext?
}

extension HomeContextPreparing {
    var fireObservationAuthority: LocationObservationAuthority? { nil }

    func fireObservation(
        fallback: LocationSnapshot?, allowsScheduledReuse: Bool, requiresAlwaysAuthorization: Bool
    ) async -> LocationSnapshot? {
        fallback
    }

    func prepareScheduledBackgroundLocationContext(
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        authorizationTimeout: Double,
        locationTimeout: Double,
        maximumAcceptedLocationAge: TimeInterval,
        placemarkTimeout: Double
    ) async -> LocationContext? {
        await prepareCurrentLocationContext(
            requiresFreshLocation: true,
            showsAuthorizationPrompt: false,
            uploadSource: uploadSource,
            uploadReason: uploadReason,
            authorizationTimeout: authorizationTimeout,
            locationTimeout: locationTimeout,
            maximumAcceptedLocationAge: maximumAcceptedLocationAge,
            placemarkTimeout: placemarkTimeout
        )
    }
}

extension LocationSession: HomeContextPreparing {
    func currentPreparedContext() async -> LocationContext? {
        currentContext
    }
}

protocol HomeIngestionExecuting: Sendable {
    func run(plan: HomeIngestionPlan, progress: HomeIngestionRunProgress) async throws -> HomeSnapshot
}

protocol HomeStormSetupManualExecuting: Actor, Sendable {
    func refreshStormSetupManually(
        context: LocationContext,
        snapshot: HomeSnapshot
    ) async -> HomeStormSetupIngestion.RefreshDecision
}

actor HomeIngestionExecutor: HomeIngestionExecuting, HomeStormSetupManualExecuting {
    private enum ProjectionPersistenceResult {
        case unavailable
        case notRequired(HomeProjectionRecord?)
        case committed(HomeProjectionCommitAcknowledgement)
        case failed(HomeProjectionRecord?)
    }

    private enum HotFeedSyncOutcome: Sendable, Equatable {
        case completeLocationScopedAcceptance
        case incomplete
        case targeted

        var advancesFreshness: Bool {
            self == .completeLocationScopedAcceptance
        }

        var invalidatesFreshness: Bool {
            self == .incomplete
        }
    }

    private struct SlowProductPersistenceDecision: Sendable {
        var updatesConvective: Bool
        var updatesFire: Bool
        let convectiveSource: SpcMapSourceIdentity?
        let fireSource: SpcMapSourceIdentity?
        var reconcilesRejectedDomains: Bool
        var shouldRefreshRiskWidgets: Bool
        var readsConvectiveRisk = true

        func convectiveFreshnessTimestamp(acceptedDay1Risk: SPCDay1LocalRisk?) -> Date? {
            switch acceptedDay1Risk?.source ?? (readsConvectiveRisk ? convectiveSource : nil) {
            case .forecast(let issued, _, _):
                issued
            case .acceptedAllClear(let date):
                date
            case nil:
                nil
            }
        }

        var advancesCoreAcceptance: Bool {
            updatesConvective && updatesFire
        }
    }

    private struct SlowFeedSyncOutcome: Sendable {
        let map: SpcMapSyncOutcome?
        let outlook: SpcOutlookSyncOutcome?
    }

    private struct WeatherRefreshAttempt: Sendable {
        let result: HomeWeatherRefreshResult
        let wasAttempted: Bool
        let networkSucceededAt: Date?
    }

    struct Environment: Sendable {
        let logger: Logger
        let wssi: WSSIForeground?
        let spcSync: any SpcSyncing
        let arcusAlertSync: any ArcusAlertSyncing
        let weatherClient: any HomeWeatherQuerying
        let locationSession: any HomeContextPreparing
        let snapshotStore: any HomeSnapshotReading
        let projectionStore: (any HomeProjectionPersisting)?
        let fireRiskRepo: FireRiskRepo?
        let feedStateStore: FeedStateStore?
        let widgetSnapshotRefresher: (any WidgetSnapshotRefreshing)?
        let stormSetupQuerying: (any StormSetupQuerying)?
        let airQualityQuerying: (any AirQualityQuerying)?
        let stormSetupPreferencesReader: @Sendable () async -> StormSetupPreferences
        let stormSetupCurrentDate: @Sendable () -> Date
        let stormSetupForegroundTimeout: TimeInterval
        let stormSetupFailedAttemptBackoff: TimeInterval
        let stormSetupDeadlineNow: @Sendable () -> ContinuousClock.Instant
        let stormSetupDeadlineSleep: @Sendable (TimeInterval) async throws -> Void

        init(
            logger: Logger,
            spcSync: any SpcSyncing,
            arcusAlertSync: any ArcusAlertSyncing,
            weatherClient: any HomeWeatherQuerying,
            locationSession: any HomeContextPreparing,
            snapshotStore: any HomeSnapshotReading,
            projectionStore: (any HomeProjectionPersisting)?,
            feedStateStore: FeedStateStore? = nil,
            widgetSnapshotRefresher: (any WidgetSnapshotRefreshing)?,
            stormSetupQuerying: (any StormSetupQuerying)? = nil,
            airQualityQuerying: (any AirQualityQuerying)? = nil,
            stormSetupPreferencesReader: @escaping @Sendable () async -> StormSetupPreferences = { StormSetupPreferences() },
            stormSetupCurrentDate: @escaping @Sendable () -> Date = { Date() },
            stormSetupForegroundTimeout: TimeInterval = StormSetupHTTPClient.foregroundTimeout,
            stormSetupFailedAttemptBackoff: TimeInterval = 5 * 60,
            stormSetupDeadlineNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
            stormSetupDeadlineSleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                try await Task.sleep(for: .seconds($0))
            },
            wssi: WSSIForeground? = nil,
            fireRiskRepo: FireRiskRepo? = nil
        ) {
            self.logger = logger
            self.wssi = wssi
            self.spcSync = spcSync
            self.arcusAlertSync = arcusAlertSync
            self.weatherClient = weatherClient
            self.locationSession = locationSession
            self.snapshotStore = snapshotStore
            self.projectionStore = projectionStore
            self.fireRiskRepo = fireRiskRepo
            self.feedStateStore = feedStateStore
            self.widgetSnapshotRefresher = widgetSnapshotRefresher
            self.stormSetupQuerying = stormSetupQuerying
            self.airQualityQuerying = airQualityQuerying
            self.stormSetupPreferencesReader = stormSetupPreferencesReader
            self.stormSetupCurrentDate = stormSetupCurrentDate
            self.stormSetupForegroundTimeout = stormSetupForegroundTimeout
            self.stormSetupFailedAttemptBackoff = stormSetupFailedAttemptBackoff
            self.stormSetupDeadlineNow = stormSetupDeadlineNow
            self.stormSetupDeadlineSleep = stormSetupDeadlineSleep
        }
    }

    private let environment: Environment
    private let alertRefreshPolicy: AlertRefreshPolicy
    private let mapProductRefreshPolicy: MapProductRefreshPolicy
    private let outlookRefreshPolicy: OutlookRefreshPolicy
    private let weatherKitRefreshPolicy: WeatherKitRefreshPolicy
    private let stormSetupIngestion: HomeStormSetupIngestion

    private var freshness = HomeFreshnessState()
    private var lastConvectiveMapSyncAt: Date?

    init(
        environment: Environment,
        alertRefreshPolicy: AlertRefreshPolicy = .init(),
        mapProductRefreshPolicy: MapProductRefreshPolicy = .init(),
        outlookRefreshPolicy: OutlookRefreshPolicy = .init(),
        weatherKitRefreshPolicy: WeatherKitRefreshPolicy = .init()
    ) {
        self.environment = environment
        self.alertRefreshPolicy = alertRefreshPolicy
        self.mapProductRefreshPolicy = mapProductRefreshPolicy
        self.outlookRefreshPolicy = outlookRefreshPolicy
        self.weatherKitRefreshPolicy = weatherKitRefreshPolicy
        self.stormSetupIngestion = HomeStormSetupIngestion(
            logger: environment.logger,
            querying: environment.stormSetupQuerying,
            projectionStore: environment.projectionStore,
            preferencesReader: environment.stormSetupPreferencesReader,
            currentDate: environment.stormSetupCurrentDate,
            foregroundTimeout: environment.stormSetupForegroundTimeout,
            failedAttemptBackoff: environment.stormSetupFailedAttemptBackoff,
            deadlineNow: environment.stormSetupDeadlineNow,
            sleepForDeadline: environment.stormSetupDeadlineSleep
        )
    }

    func run(plan: HomeIngestionPlan, progress: HomeIngestionRunProgress = .none) async throws -> HomeSnapshot {
        if plan.lanes.isEmpty {
            if plan.isForegroundFireObservationOnly && plan.independentlyOffersFireAcquisition {
                try await HTTPExecutionMode.$current.withValue(.foreground) {
                    try await deliverFireRollover(for: plan)
                }
            } else {
                try await deliverRequestedFireAssessment(for: plan)
            }
            return HomeSnapshot()
        }
        let executionMode = httpExecutionMode(for: plan)
        if executionMode == .foreground, !Task.isCancelled,
           plan.lanes.contains(.slowProducts) || plan.provenance.contains(.foregroundActivate) {
            await environment.wssi?.offerRefresh()
        }
        return try await HTTPExecutionMode.$current.withValue(executionMode) {
            try await runScoped(plan: plan, progress: progress, executionMode: executionMode)
        }
    }

    func refreshStormSetupManually(
        context: LocationContext,
        snapshot: HomeSnapshot
    ) async -> HomeStormSetupIngestion.RefreshDecision {
        await HTTPExecutionMode.$current.withValue(.foreground) {
            await stormSetupIngestion.refresh(
                context: context,
                snapshot: snapshot,
                plan: HomeIngestionPlan(request: .init(trigger: .sessionTick, locationContext: context)),
                executionMode: .foreground,
                intent: .userInitiated
            )
        }
    }

    private func runScoped(
        plan inputPlan: HomeIngestionPlan,
        progress: HomeIngestionRunProgress,
        executionMode: HTTPExecutionMode
    ) async throws -> HomeSnapshot {
        let startedAt = Date()
        environment.logger.info("Executing home ingestion plan={\(inputPlan.logDescription)}")
        await progress.report(.started(.location(inputPlan.lanes)))
        let context = await resolveContext(
            for: inputPlan.locationRequest,
            isScheduledBackgroundRefresh: inputPlan.isScheduledBackgroundRefresh,
            uploadSource: uploadSource(for: inputPlan),
            uploadReason: uploadReason(for: inputPlan),
            using: environment.locationSession
        )
        await progress.report(context == nil ? .skipped(.location(inputPlan.lanes)) : .completed(.location(inputPlan.lanes)))
        var preparedPlan = inputPlan
        if inputPlan.isScheduledBackgroundRefresh, let observation = context?.snapshot,
           BackgroundRefreshExecutionContext.current?.matchesScheduledFix(observation) == true {
            // Preserve the weather refresh formerly offered by the overlapping SLC inputPlan.
            preparedPlan.forcedLanes.insert(.weather)
        }
        let plan = preparedPlan
        let now = Date()
        let hotFeedID = context.map { "home.hot.\(HomeProjection.projectionKey(for: $0))" }
        let weatherFeedID = context.map { "home.weather.\(HomeProjection.projectionKey(for: $0))" }
        if let hotFeedID, let feedStateStore = environment.feedStateStore {
            do {
                let record = try await feedStateStore.record(for: hotFeedID)
                freshness.lastHotFeedSyncAt = (record?.generation ?? 0) > 0 && record?.lastFailure == nil
                    ? record?.lastCanonicalAcceptanceAt : nil
            } catch {
                freshness.lastHotFeedSyncAt = nil
                environment.logger.error("Unable to load coherent hot feed state: \(String(describing: error), privacy: .public)")
            }
        } else if environment.feedStateStore != nil {
            freshness.lastHotFeedSyncAt = nil
        }
        if let weatherFeedID, let feedStateStore = environment.feedStateStore {
            do {
                let record = try await feedStateStore.record(for: weatherFeedID)
                freshness.lastWeatherSyncAt = Self.acceptedFeedDate(record, now: now)
            } catch {
                freshness.lastWeatherSyncAt = nil
                environment.logger.error("Unable to load weather feed state: \(String(describing: error), privacy: .public)")
            }
        } else if environment.feedStateStore != nil {
            freshness.lastWeatherSyncAt = nil
        }
        environment.logger.debug(
            "Home ingestion context resolution finished available=\((context != nil), privacy: .public) mode=\(executionMode.logName, privacy: .public)"
        )

        var hotFeedSyncOutcome: HotFeedSyncOutcome?
        if plan.lanes.contains(.hotAlerts) {
            if shouldSyncHotFeeds(plan: plan, now: now) {
                await progress.report(.started(.lane(.hotAlerts, refreshKey: context?.refreshKey)))
                if plan.remoteAlertContext == nil || plan.lanes != [.hotAlerts] {
                    await recordHotFeedStart(feedID: hotFeedID, attemptedAt: now)
                }
                environment.logger.info("Running home ingestion hot-alert sync mode=\(executionMode.logName, privacy: .public)")
                hotFeedSyncOutcome = await syncHotFeeds(plan: plan, context: context, executionMode: executionMode)
                try await throwIfBackgroundDeadlineExceeded()
                await progress.report(.completed(.lane(.hotAlerts, refreshKey: context?.refreshKey)))
                environment.logger.debug("Finished home ingestion hot-alert sync")
            } else {
                await progress.report(.skipped(.lane(.hotAlerts, refreshKey: context?.refreshKey)))
                environment.logger.debug("Skipping home ingestion hot-alert sync reason=freshness")
            }
        }

        if hotFeedSyncOutcome?.invalidatesFreshness == true {
            freshness.lastHotFeedSyncAt = nil
        }
        await progress.markHotAlertsCompleted()
        let isForegroundPrime = plan.lanes == [.hotAlerts] && plan.provenance == .foregroundActivate
        if !plan.lanes.contains(.slowProducts), !isForegroundPrime {
            try await deliverRequestedFireAssessment(for: plan)
        }

        let requiresAlwaysAuthorization = executionMode == .background && plan.provenance.contains(.locationChange)
        let isMovementOnly = plan.isLocationBearing && !plan.independentlyOffersFireAcquisition
        let isAutomaticForeground = plan.executionClass == .foreground
            && plan.provenance.contains(.foregroundActivate) && !plan.forcedLanes.contains(.slowProducts)
        let initialFireObservation: LocationSnapshot?
        if isMovementOnly || isAutomaticForeground {
            initialFireObservation = await environment.locationSession.fireObservation(
                fallback: context?.snapshot, allowsScheduledReuse: plan.isScheduledBackgroundRefresh,
                requiresAlwaysAuthorization: requiresAlwaysAuthorization
            )
        } else {
            initialFireObservation = nil
        }
        let retainedFire: FirePointAssessment?
        if let initialFireObservation {
            retainedFire = try await assessFire(for: initialFireObservation)
        } else {
            retainedFire = nil
        }
        var committedFire: HomeFireProjectionCommit?
        if let retainedFire {
            committedFire = try await deliverFireAssessment(retainedFire, for: plan, fallback: context?.snapshot)
        }

        var slowFeedSyncOutcome: SlowFeedSyncOutcome?
        var revalidatingFire = false
        var awaitsImmediateDay1Commit = false
        if plan.lanes.contains(.slowProducts) {
            await loadSlowFeedFreshness(now: now)
            let includingFire = !isMovementOnly || retainedFire == nil
            let slowFeedAdmission = slowFeedAdmission(plan: plan, now: now, includingFire: includingFire)
            if isAutomaticForeground, retainedFire == nil, context != nil, environment.fireRiskRepo != nil,
               let initialFireObservation, let store = environment.projectionStore {
                do {
                    revalidatingFire = try await store.currentFireProjection(for: initialFireObservation) == nil
                } catch {
                    environment.logger.error("Unable to check the committed Fire assessment")
                }
            }
            // Fire revalidation uses the same map batch and can also attempt Day 1 acquisition.
            let syncMaps = slowFeedAdmission.maps || revalidatingFire
            if syncMaps || slowFeedAdmission.outlooks {
                let scope: HomeIngestionProgressScope = syncMaps
                    ? .lane(.slowProducts, refreshKey: context?.refreshKey)
                    : .outlook(refreshKey: context?.refreshKey)
                await progress.report(.started(scope))
                environment.logger.info("Running home ingestion slow-product sync mode=\(executionMode.logName, privacy: .public)")
                slowFeedSyncOutcome = await syncSlowFeeds(
                    maps: syncMaps,
                    outlooks: slowFeedAdmission.outlooks,
                    revalidatingFire: revalidatingFire,
                    includingFire: includingFire,
                    refreshKey: context?.refreshKey,
                    progress: progress,
                    executionMode: executionMode
                )
                awaitsImmediateDay1Commit = executionMode == .foreground && syncMaps
                    && Self.awaitsDay1Commit(slowFeedSyncOutcome?.map)
                try await throwIfBackgroundDeadlineExceeded()
                if environment.feedStateStore != nil {
                    await loadSlowFeedFreshness(now: Date())
                } else {
                    if let mapOutcome = slowFeedSyncOutcome?.map {
                        if mapOutcome.convective == .accepted {
                            lastConvectiveMapSyncAt = now
                        } else if mapOutcome.convective != .skipped {
                            lastConvectiveMapSyncAt = nil
                        }
                        if mapOutcome.isFullyAccepted {
                            freshness.lastMapProductSyncAt = now
                        } else if mapOutcome != .skipped {
                            freshness.lastMapProductSyncAt = nil
                        }
                    }
                    if let outlookOutcome = slowFeedSyncOutcome?.outlook {
                        freshness.lastOutlookSyncAt = outlookOutcome.isCanonicalAcceptance ? now : nil
                    }
                }
                await progress.report(.completed(scope))
                environment.logger.debug("Finished home ingestion slow-product sync")
            } else {
                await progress.report(.skipped(.lane(.slowProducts, refreshKey: context?.refreshKey)))
                environment.logger.debug("Skipping home ingestion slow-product sync reason=freshness")
            }
        }

        if plan.lanes.contains(.slowProducts),
           let observation = await environment.locationSession.fireObservation(
               fallback: context?.snapshot, allowsScheduledReuse: plan.isScheduledBackgroundRefresh,
               requiresAlwaysAuthorization: requiresAlwaysAuthorization
           ),
           retainedFire?.observation.hasSameObservation(as: observation) != true
               || slowFeedSyncOutcome?.map?.fire == .accepted {
            let mapOutcome = slowFeedSyncOutcome?.map
            let acceptingRevision: UUID?
            if let mapOutcome, mapOutcome.fire == .accepted,
               mapOutcome.fireTransportSource == .live || mapOutcome.fireTransportSource == .revalidated,
               case .acceptedAllClear(let acceptedAt) = mapOutcome.fireSource, acceptedAt >= startedAt {
                acceptingRevision = mapOutcome.fireAcceptingRevision
            } else {
                acceptingRevision = nil
            }
            committedFire = try await deliverFireAssessment(
                for: observation, plan: plan, fallback: context?.snapshot, acceptingRevision: acceptingRevision
            )
        }

        let weatherAttempt = await refreshWeatherIfNeeded(
            plan: plan,
            context: context,
            feedID: weatherFeedID,
            now: now,
            progress: progress
        )
        let weatherRefresh = weatherAttempt.result
        var slowProductDecision = slowProductPersistenceDecision(
            plan: plan, mapSyncOutcome: slowFeedSyncOutcome?.map
        )
        let day1Query: HomeDay1RiskQuery
        if let context, plan.lanes.contains(.slowProducts), let store = environment.projectionStore {
            day1Query = await store.day1Risk(for: context, newlyAcceptedSource: slowProductDecision.convectiveSource)
        } else {
            day1Query = .unsupported
        }
        let day1Risk: SPCDay1LocalRisk?
        switch day1Query {
        case .unsupported:
            day1Risk = nil
        case .available(let risk):
            slowProductDecision.readsConvectiveRisk = false
            slowProductDecision.shouldRefreshRiskWidgets = slowProductDecision.updatesFire
            day1Risk = risk
        case .unavailable:
            slowProductDecision.readsConvectiveRisk = false
            day1Risk = nil
            slowProductDecision.updatesConvective = false
            slowProductDecision.reconcilesRejectedDomains = true
            slowProductDecision.shouldRefreshRiskWidgets = slowProductDecision.updatesFire
        }
        let readsConvectiveRisk = slowProductDecision.readsConvectiveRisk

        var snapshot: HomeSnapshot
        do {
            snapshot = try await environment.snapshotStore.loadSnapshot(
                for: context,
                weather: weatherRefresh.weather,
                freshness: freshness,
                refreshMesos: hotFeedSyncOutcome == .completeLocationScopedAcceptance,
                readsConvectiveRisk: readsConvectiveRisk
            )
        } catch let failure as HomeSnapshotStore.ForecastReadFailure {
            guard let context, let hotSnapshot = failure.hotSnapshot,
                  hotFeedSyncOutcome == .completeLocationScopedAcceptance else {
                if executionMode == .background { throw failure }
                throw failure.underlying
            }
            try await checkHotOnlyPublicationBudget()
            let persistenceResult = await persistProjection(
                for: plan,
                context: context,
                snapshot: hotSnapshot,
                weatherRefreshResult: .skipped,
                loadedAt: now,
                slowProductDecision: .init(
                    updatesConvective: false, updatesFire: false, convectiveSource: nil, fireSource: nil,
                    reconcilesRejectedDomains: false, shouldRefreshRiskWidgets: false
                ),
                day1Risk: nil,
                committedFire: nil,
                acceptsHotFeedSnapshot: true
            )
            await recordHotFeedAttempt(
                feedID: hotFeedID, outcome: hotFeedSyncOutcome, persistenceResult: persistenceResult, attemptedAt: now
            )
            try await checkHotOnlyPublicationBudget()
            guard case .committed(let acknowledgement) = persistenceResult else { throw failure.underlying }
            await progress.publish(HomeIngestionPublication(
                runID: progress.runID,
                stage: .core(.init(
                    snapshot: hotSnapshot,
                    acknowledgedProjection: acknowledgement.record,
                    hasAcceptedCoreSnapshot: false,
                    includesOutlookSnapshot: false
                ))
            ))
            throw failure
        }
        if hotFeedSyncOutcome == .completeLocationScopedAcceptance, snapshot.hasAcceptedMesoCollection == false {
            hotFeedSyncOutcome = .incomplete
            freshness.lastHotFeedSyncAt = nil
        }
        snapshot.locationContext = context
        snapshot.weatherRefreshResult = weatherRefresh
        if let context {
            snapshot.riskComparisonLocationKey = HomeProjection.riskComparisonLocationKey(for: context)
            snapshot = await reconcilingRejectedRiskDomains(
                in: snapshot,
                for: context,
                decision: slowProductDecision
            )
            let persistenceResult = await persistProjection(
                for: plan,
                context: context,
                snapshot: snapshot,
                weatherRefreshResult: weatherRefresh,
                loadedAt: now,
                slowProductDecision: slowProductDecision,
                day1Risk: day1Risk,
                committedFire: plan.executionClass == .background
                    && slowFeedSyncOutcome?.map?.fire.authorizesProjection == false ? nil : committedFire,
                acceptsHotFeedSnapshot: hotFeedSyncOutcome?.advancesFreshness == true
            )
            await recordHotFeedAttempt(
                feedID: hotFeedID,
                outcome: hotFeedSyncOutcome,
                persistenceResult: persistenceResult,
                attemptedAt: now
            )
            await recordWeatherFeedAttempt(
                feedID: weatherFeedID,
                attempt: weatherAttempt,
                persistenceResult: persistenceResult
            )
            snapshot.freshness.lastHotFeedSyncAt = freshness.lastHotFeedSyncAt
            snapshot.freshness.lastWeatherSyncAt = freshness.lastWeatherSyncAt
            switch persistenceResult {
            case .unavailable:
                break
            case .notRequired(let retainedProjection):
                if snapshot.hasAcceptedMesoCollection == false, let retainedProjection {
                    snapshot.mesos = retainedProjection.activeMesos
                }
            case .committed(let acknowledgement):
                if !readsConvectiveRisk {
                    snapshot.stormRisk = acknowledgement.record.stormRisk
                    snapshot.severeRisk = acknowledgement.record.severeRisk
                    snapshot.fireRisk = acknowledgement.record.fireRisk
                }
                if snapshot.hasAcceptedMesoCollection == false {
                    snapshot.mesos = acknowledgement.record.activeMesos
                }
                snapshot.riskProfileChange = acknowledgement.riskProfileChange
            case .failed(let retainedProjection):
                if !readsConvectiveRisk {
                    snapshot.stormRisk = retainedProjection?.stormRisk
                    snapshot.severeRisk = retainedProjection?.severeRisk
                    snapshot.fireRisk = retainedProjection?.fireRisk
                }
                if snapshot.hasAcceptedMesoCollection == false {
                    snapshot.mesos = retainedProjection?.activeMesos ?? []
                }
                snapshot.riskProfileChange = nil
            }

            switch persistenceResult {
            case .unavailable:
                await progress.publish(
                    HomeIngestionPublication(
                        runID: progress.runID,
                        stage: .core(.init(snapshot: snapshot, hasAcceptedCoreSnapshot: false))
                    )
                )
            case .notRequired(let retainedProjection), .failed(let retainedProjection):
                if let retainedProjection {
                    await progress.publish(
                        HomeIngestionPublication(
                            runID: progress.runID,
                            stage: .core(.init(snapshot: snapshot, retainedProjection: retainedProjection))
                        )
                    )
                } else {
                    await progress.publish(
                        HomeIngestionPublication(runID: progress.runID, stage: .coreSuppressed)
                    )
                }
            case .committed(let acknowledgement):
                let acceptedWeather: Bool
                if case .success = weatherRefresh {
                    acceptedWeather = true
                } else {
                    acceptedWeather = false
                }
                var publication = HomeIngestionCorePublication(
                    snapshot: snapshot,
                    acknowledgedProjection: acknowledgement.record,
                    hasAcceptedCoreSnapshot: acceptedWeather || (readsConvectiveRisk
                        ? slowProductDecision.advancesCoreAcceptance : acknowledgement.acceptedDay1Risk != nil)
                )
                if let risk = acknowledgement.acceptedDay1Risk {
                    publication.acceptedDay1 = .init(observation: context.snapshot, risk: risk)
                }
                await progress.publish(.init(runID: progress.runID, stage: .core(publication)))
            }
        } else {
            await progress.publish(
                HomeIngestionPublication(
                    runID: progress.runID,
                    stage: .core(.init(snapshot: snapshot, hasAcceptedCoreSnapshot: false))
                )
            )
        }

        if awaitsImmediateDay1Commit { await progress.report(.completed(.day1Products)) }
        freshness.lastResolvedRefreshKey = snapshot.refreshKey

        let coreSnapshot = snapshot
        guard try await shouldAdmitStormSetupEnrichment(executionMode: executionMode) else {
            return coreSnapshot
        }
        async let stormSetupRefreshTask = refreshStormSetup(
            context: context,
            snapshot: coreSnapshot,
            plan: plan,
            executionMode: executionMode,
            progress: progress
        )
        async let airQualityTask = refreshAirQuality(
            context: context,
            plan: plan,
            executionMode: executionMode
        )
        let (stormSetupRefresh, airQualityOutcome) = await (stormSetupRefreshTask, airQualityTask)
        try await throwIfBackgroundEnrichmentCancelled(executionMode: executionMode)
        snapshot.stormSetupRefreshResult = stormSetupRefresh.result
        snapshot.stormSetupCurrentResponse = stormSetupRefresh.currentResponse
        snapshot.stormSetup = stormSetupRefresh.stormSetup
        snapshot.airQuality = airQualityOutcome.replacement
        await progress.publish(
            HomeIngestionPublication(
                runID: progress.runID,
                stage: .enrichment(.init(snapshot: snapshot, airQualityOutcome: airQualityOutcome))
            )
        )
        let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        environment.logger.info(
            "Completed home ingestion plan={\(plan.logDescription)} result=success durationMs=\(durationMs, privacy: .public) hasLocationSnapshot=\((snapshot.locationSnapshot != nil), privacy: .public) alerts=\(snapshot.alerts.count, privacy: .public) mesos=\(snapshot.mesos.count, privacy: .public) outlooks=\(snapshot.outlooks.count, privacy: .public) weather=\((snapshot.weather != nil), privacy: .public)"
        )
        return snapshot
    }

    private func refreshStormSetup(
        context: LocationContext?,
        snapshot: HomeSnapshot,
        plan: HomeIngestionPlan,
        executionMode: HTTPExecutionMode,
        progress: HomeIngestionRunProgress
    ) async -> HomeStormSetupIngestion.RefreshDecision {
        let decision = await stormSetupIngestion.refresh(
            context: context,
            snapshot: snapshot,
            plan: plan,
            executionMode: executionMode,
            onStarted: {
                guard executionMode == .foreground, let context else { return }
                await progress.publish(.init(runID: progress.runID, stage: .stormSetupStarted(context.refreshKey)))
            }
        )
        if executionMode == .foreground, let context {
            await progress.publish(.init(runID: progress.runID, stage: .stormSetupFinished(context.refreshKey, decision)))
        }
        return decision
    }

    private func deliverFireRollover(for plan: HomeIngestionPlan) async throws {
        guard let point = await environment.locationSession.fireObservation(
            fallback: nil, allowsScheduledReuse: false, requiresAlwaysAuthorization: false
        ) else { return }
        // Another opportunity may already have accepted the successor while this work was queued.
        if let assessment = try await assessFire(for: point) {
            _ = try await deliverFireAssessment(assessment, for: plan, fallback: nil)
            return
        }
        if let feed = environment.feedStateStore,
           let deferred = (try? await feed.record(for: "spc.map.fire"))?.lastDeferredUntil,
           deferred > .now { return }
        try await checkFireAssessmentAdmission()
        _ = await environment.spcSync.revalidateFireForRollover()
        try await checkFireAssessmentAdmission()
        guard let latest = await environment.locationSession.fireObservation(
            fallback: nil, allowsScheduledReuse: false, requiresAlwaysAuthorization: false
        ) else { return }

        // Reassess only independently effective dated evidence from the canonical store.
        _ = try await deliverFireAssessment(for: latest, plan: plan, fallback: nil)
    }

    private func deliverRequestedFireAssessment(for plan: HomeIngestionPlan) async throws {
        guard let requested = plan.fireObservation,
              let observation = await environment.locationSession.fireObservation(
                  fallback: nil, allowsScheduledReuse: false, requiresAlwaysAuthorization: plan.executionClass == .background
              ),
              observation.hasSameObservation(as: requested) else { return }
        _ = try await deliverFireAssessment(for: observation, plan: plan, fallback: nil)
    }

    private func assessFire(
        for observation: LocationSnapshot, acceptingRevision: UUID? = nil
    ) async throws -> FirePointAssessment? {
        guard let repo = environment.fireRiskRepo else { return nil }
        try await checkFireAssessmentAdmission()
        do {
            return try await repo.assessDay1WindRH(observation, at: .now, acceptingRevision: acceptingRevision)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            environment.logger.error("Unable to assess retained Fire Risk")
            return nil
        }
    }

    private func deliverFireAssessment(
        for observation: LocationSnapshot, plan: HomeIngestionPlan, fallback: LocationSnapshot?,
        acceptingRevision: UUID? = nil
    ) async throws -> HomeFireProjectionCommit? {
        guard let assessment = try await assessFire(for: observation, acceptingRevision: acceptingRevision)
        else { return nil }
        return try await deliverFireAssessment(
            assessment, for: plan, fallback: fallback, acceptingRevision: acceptingRevision
        )
    }

    private func deliverFireAssessment(
        _ assessment: FirePointAssessment, for plan: HomeIngestionPlan, fallback: LocationSnapshot?,
        acceptingRevision: UUID? = nil
    ) async throws -> HomeFireProjectionCommit? {
        let session = environment.locationSession
        guard let store = environment.projectionStore,
              let latest = await session.fireObservation(
                  fallback: fallback, allowsScheduledReuse: plan.isScheduledBackgroundRefresh,
                  requiresAlwaysAuthorization: plan.executionClass == .background
                      && (plan.lanes.isEmpty || plan.provenance.contains(.locationChange))
              ), latest.hasSameObservation(as: assessment.observation) else { return nil }
        try await checkFireAssessmentAdmission()
        let maxAge = if plan.isScheduledBackgroundRefresh,
                        let fallback, latest.hasSameObservation(as: fallback) {
            BackgroundLocationContextReusePolicy.maximumReuseAge
        } else {
            LocationSession.foregroundMaximumAcceptedLocationAge
        }
        let commit = HomeFireProjectionCommit(
            assessment: assessment, acceptingRevision: acceptingRevision,
            observationAuthority: await session.fireObservationAuthority,
            observationExpiresAt: latest.timestamp.addingTimeInterval(maxAge)
        )
        do {
            guard try await store.commitFire(commit, now: Date.init) != nil else { return nil }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            environment.logger.error("Unable to save the Fire point projection")
            return nil
        }
        if plan.remoteAlertContext == nil,
           shouldRefreshHomeWidgetsForEnvironment(ProcessInfo.processInfo.environment),
           let refresher = environment.widgetSnapshotRefresher,
           let publication = await store.widgetPublicationAfterFireCommit() {
            do {
                try refresher.refresh(
                    scope: .fireProjection, input: .init(publication: publication, generatedAt: .now)
                )
            } catch {
                environment.logger.error("Unable to publish the Fire widget snapshot")
            }
        }
        return commit
    }

    private func checkFireAssessmentAdmission() async throws {
        try await throwIfBackgroundDeadlineExceeded()
        try Task.checkCancellation()
        if let budget = BackgroundRefreshExecutionContext.current?.budget,
           ContinuousClock().now >= budget.workDeadline { throw CancellationError() }
    }

    private func resolveContext(
        for request: HomeIngestionLocationRequest,
        isScheduledBackgroundRefresh: Bool,
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        using locationSession: any HomeContextPreparing
    ) async -> LocationContext? {
        if isScheduledBackgroundRefresh {
            return await locationSession.prepareScheduledBackgroundLocationContext(
                uploadSource: uploadSource,
                uploadReason: uploadReason,
                authorizationTimeout: 30,
                locationTimeout: 12,
                maximumAcceptedLocationAge: 5 * 60,
                placemarkTimeout: 8
            )
        }
        switch request {
        case .currentPrepared:
            if let current = await locationSession.currentPreparedContext() {
                return current
            }
            return await locationSession.prepareCurrentLocationContext(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: false,
                uploadSource: uploadSource,
                uploadReason: uploadReason,
                authorizationTimeout: 30,
                locationTimeout: 12,
                maximumAcceptedLocationAge: 5 * 60,
                placemarkTimeout: 8
            )
        case .latestAcceptedSnapshotPrepared:
            return await locationSession.prepareCurrentLocationContext(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: false,
                uploadSource: uploadSource,
                uploadReason: uploadReason,
                authorizationTimeout: 30,
                locationTimeout: 12,
                maximumAcceptedLocationAge: 5 * 60,
                placemarkTimeout: 8
            )
        case .prepare(let requiresFreshLocation, let showsAuthorizationPrompt):
            return await locationSession.prepareCurrentLocationContext(
                requiresFreshLocation: requiresFreshLocation,
                showsAuthorizationPrompt: showsAuthorizationPrompt,
                uploadSource: uploadSource,
                uploadReason: uploadReason,
                authorizationTimeout: 30,
                locationTimeout: 12,
                maximumAcceptedLocationAge: 5 * 60,
                placemarkTimeout: 8
            )
        case .explicit(let context):
            return context
        }
    }

    private func uploadSource(for plan: HomeIngestionPlan) -> LocationUploadSource? {
        if plan.provenance.contains(.background), plan.provenance.contains(.locationChange) {
            return .backgroundLocationChange
        }
        if plan.provenance.contains(.background) {
            return .backgroundRefresh
        }
        if plan.provenance.contains(.manualRefresh) {
            return .manualRefresh
        }
        if plan.provenance.contains(.locationChange) {
            return .foregroundLocationChange
        }
        if plan.provenance.contains(.foregroundActivate), plan.lanes == [.hotAlerts] {
            return .foregroundPrime
        }
        if plan.provenance.contains(.foregroundActivate) {
            return .foregroundActivate
        }

        switch plan.locationRequest {
        case .latestAcceptedSnapshotPrepared:
            return .backgroundLocationChange
        case .prepare(let requiresFreshLocation, let showsAuthorizationPrompt):
            if requiresFreshLocation, showsAuthorizationPrompt {
                return .foregroundActivate
            }
            if requiresFreshLocation {
                return .manualRefresh
            }
            return nil
        case .currentPrepared, .explicit:
            return nil
        }
    }

    private func uploadReason(for plan: HomeIngestionPlan) -> LocationUploadReason? {
        guard uploadSource(for: plan) != nil else { return nil }
        if plan.provenance.contains(.locationChange) {
            return .locationChanged
        }
        return .locationResolved
    }

    private func recordHotFeedStart(feedID: String?, attemptedAt: Date) async {
        guard let feedID, let feedStateStore = environment.feedStateStore else { return }
        do {
            _ = try await feedStateStore.update(.init(
                feedID: feedID,
                attemptedAt: attemptedAt,
                failure: .cancelled
            ))
        } catch {
            environment.logger.error("Unable to start coherent hot feed state: \(String(describing: error), privacy: .public)")
        }
    }

    private func recordHotFeedAttempt(
        feedID: String?,
        outcome: HotFeedSyncOutcome?,
        persistenceResult: ProjectionPersistenceResult,
        attemptedAt: Date
    ) async {
        guard let outcome, outcome != .targeted else { return }

        let accepted: Bool
        if case .committed = persistenceResult {
            accepted = outcome.advancesFreshness
        } else {
            accepted = false
        }

        guard let feedStateStore = environment.feedStateStore else {
            freshness.lastHotFeedSyncAt = outcome.advancesFreshness ? Date() : nil
            return
        }
        guard let feedID else { return }

        let acceptedAt = accepted ? Date() : nil
        do {
            _ = try await feedStateStore.update(.init(
                feedID: feedID,
                attemptedAt: attemptedAt,
                canonicalAcceptedAt: acceptedAt,
                failure: accepted ? nil : (Task.isCancelled ? .cancelled :
                    outcome.advancesFreshness ? .persistence : .transport)
            ))
            freshness.lastHotFeedSyncAt = acceptedAt
        } catch {
            freshness.lastHotFeedSyncAt = nil
            environment.logger.error("Unable to record coherent hot feed state: \(String(describing: error), privacy: .public)")
        }
    }

    private func recordWeatherFeedAttempt(
        feedID: String?,
        attempt: WeatherRefreshAttempt,
        persistenceResult: ProjectionPersistenceResult
    ) async {
        guard attempt.wasAttempted else { return }

        let projectionAcceptedWeather: Bool
        if case .committed = persistenceResult, case .success = attempt.result {
            projectionAcceptedWeather = true
        } else {
            projectionAcceptedWeather = false
        }
        let finalizedAt = Date()
        let acceptedAt = projectionAcceptedWeather ? finalizedAt : nil
        guard let feedStateStore = environment.feedStateStore else {
            freshness.lastWeatherSyncAt = acceptedAt
            return
        }
        guard let feedID else { return }

        do {
            _ = try await feedStateStore.update(.init(
                feedID: feedID,
                attemptedAt: finalizedAt,
                networkSucceededAt: attempt.networkSucceededAt,
                canonicalAcceptedAt: acceptedAt,
                transportSource: isSuccessfulWeatherResult(attempt.result) ? .live : nil,
                failure: projectionAcceptedWeather ? nil : weatherFailure(for: attempt.result)
            ))
            let persistedRecord = try await feedStateStore.record(for: feedID)
            freshness.lastWeatherSyncAt = projectionAcceptedWeather
                ? Self.acceptedFeedDate(persistedRecord, now: Date())
                : nil
        } catch {
            freshness.lastWeatherSyncAt = nil
            environment.logger.error("Unable to record weather feed state: \(String(describing: error), privacy: .public)")
        }
    }

    private func recordWeatherFeedStart(feedID: String?, attemptedAt: Date) async {
        freshness.lastWeatherSyncAt = nil
        guard let feedID, let feedStateStore = environment.feedStateStore else { return }
        do {
            _ = try await feedStateStore.update(.init(
                feedID: feedID,
                attemptedAt: attemptedAt,
                failure: .cancelled
            ))
        } catch {
            environment.logger.error("Unable to start weather feed state: \(String(describing: error), privacy: .public)")
        }
    }

    private func recordWeatherFetchResult(
        feedID: String?,
        result: HomeWeatherRefreshResult,
        networkSucceededAt: Date?,
        attemptedAt: Date
    ) async {
        guard let feedID, let feedStateStore = environment.feedStateStore else { return }
        let succeeded = isSuccessfulWeatherResult(result)
        do {
            _ = try await feedStateStore.update(.init(
                feedID: feedID,
                attemptedAt: attemptedAt,
                networkSucceededAt: networkSucceededAt,
                transportSource: succeeded ? .live : nil,
                failure: succeeded ? .cancelled : weatherFailure(for: result)
            ))
        } catch {
            environment.logger.error("Unable to record weather fetch result: \(String(describing: error), privacy: .public)")
        }
    }

    private func isSuccessfulWeatherResult(_ result: HomeWeatherRefreshResult) -> Bool {
        if case .success = result { return true }
        return false
    }

    private func weatherFailure(for result: HomeWeatherRefreshResult) -> FeedStateFailureClassification {
        if Task.isCancelled { return .cancelled }
        if case .success = result { return .persistence }
        return .transport
    }

    private func shouldSyncHotFeeds(plan: HomeIngestionPlan, now: Date) -> Bool {
        guard plan.lanes.contains(.hotAlerts) else { return false }
        return alertRefreshPolicy.shouldSync(
            now: now,
            lastSync: freshness.lastHotFeedSyncAt,
            force: plan.forcedLanes.contains(.hotAlerts)
        )
    }

    private func loadSlowFeedFreshness(now: Date) async {
        guard let feedStateStore = environment.feedStateStore else { return }
        do {
            let convective = try await feedStateStore.record(for: "spc.map.convective")
            let fire = try await feedStateStore.record(for: "spc.map.fire")
            let outlook = try await feedStateStore.record(for: "spc.outlook")
            let convectiveAccepted = Self.acceptedFeedDate(convective, now: now)
            lastConvectiveMapSyncAt = convectiveAccepted
            let fireAccepted = Self.acceptedFeedDate(fire, now: now)
            freshness.lastMapProductSyncAt = convectiveAccepted.flatMap { convectiveDate in
                fireAccepted.map { min(convectiveDate, $0) }
            }
            freshness.lastOutlookSyncAt = Self.acceptedFeedDate(outlook, now: now)
        } catch {
            lastConvectiveMapSyncAt = nil
            freshness.lastMapProductSyncAt = nil
            freshness.lastOutlookSyncAt = nil
            environment.logger.error("Unable to load slow feed state: \(String(describing: error), privacy: .public)")
        }
    }

    private static func acceptedFeedDate(_ record: FeedStateRecord?, now: Date) -> Date? {
        guard let record, record.generation > 0, record.lastFailure == nil,
              record.lastDeferredUntil == nil,
              record.lastTransportSource == .live || record.lastTransportSource == .revalidated,
              let acceptedAt = record.lastCanonicalAcceptanceAt,
              record.lastAttemptAt <= acceptedAt, acceptedAt <= now else { return nil }
        return acceptedAt
    }

    private func slowFeedAdmission(
        plan: HomeIngestionPlan, now: Date, includingFire: Bool
    ) -> (maps: Bool, outlooks: Bool) {
        guard plan.lanes.contains(.slowProducts) else { return (false, false) }

        let forceSlowProducts = plan.forcedLanes.contains(.slowProducts)
        let maps = mapProductRefreshPolicy.shouldSync(
            now: now,
            lastSync: includingFire ? freshness.lastMapProductSyncAt : lastConvectiveMapSyncAt,
            force: forceSlowProducts
        )
        let outlooks = outlookRefreshPolicy.shouldSync(
            now: now,
            lastSync: freshness.lastOutlookSyncAt,
            force: forceSlowProducts
        )
        return (maps, outlooks)
    }

    private func syncHotFeeds(
        plan: HomeIngestionPlan,
        context: LocationContext?,
        executionMode: HTTPExecutionMode
    ) async -> HotFeedSyncOutcome {
        if let remoteAlertContext = plan.remoteAlertContext {
            async let remoteAlertOutcome = HTTPExecutionMode.$current.withValue(executionMode) {
                await environment.arcusAlertSync.syncRemoteAlert(
                    id: remoteAlertContext.alertID,
                    revisionSent: remoteAlertContext.revisionSent
                )
            }
            async let locationAlertOutcome: ArcusLocationSyncOutcome? = {
                guard plan.lanes != [.hotAlerts], let context else { return nil }
                return await HTTPExecutionMode.$current.withValue(executionMode) {
                    await environment.arcusAlertSync.sync(context: context)
                }
            }()
            let (_, locationAlertResult) = await (
                remoteAlertOutcome,
                locationAlertOutcome
            )

            guard plan.lanes != [.hotAlerts] else { return .targeted }
            guard locationAlertResult?.authorizesLocationScopedAcceptance == true else {
                return .incomplete
            }
            return .completeLocationScopedAcceptance
        }

        guard let context else { return .incomplete }
        return await HTTPExecutionMode.$current.withValue(executionMode) {
            let alertOutcome = await environment.arcusAlertSync.sync(context: context)
            return alertOutcome.authorizesLocationScopedAcceptance
                ? .completeLocationScopedAcceptance
                : .incomplete
        }
    }

    private func syncSlowFeeds(
        maps: Bool,
        outlooks: Bool,
        revalidatingFire: Bool,
        includingFire: Bool,
        refreshKey: LocationContext.RefreshKey?,
        progress: HomeIngestionRunProgress,
        executionMode: HTTPExecutionMode
    ) async -> SlowFeedSyncOutcome {
        await HTTPExecutionMode.$current.withValue(executionMode) {
            async let mapOutcome: SpcMapSyncOutcome? = {
                let tracksDay1 = maps && executionMode == .foreground
                if tracksDay1 { await progress.report(.started(.day1Products)) }
                let outcome: SpcMapSyncOutcome?
                if revalidatingFire || (maps && includingFire) {
                    let scope = HomeIngestionProgressScope.fireProducts(refreshKey: refreshKey)
                    await progress.report(.started(scope))
                    outcome = if revalidatingFire {
                        await environment.spcSync.revalidateMapProductsForFireProjection()
                    } else {
                        await environment.spcSync.syncMapProductsOutcome()
                    }
                    await progress.report(.completed(scope))
                } else {
                    outcome = maps ? await environment.spcSync.syncMapProductsWithoutFire() : nil
                }
                if tracksDay1 && !Self.awaitsDay1Commit(outcome) {
                    await progress.report(.completed(.day1Products))
                }
                return outcome
            }()
            async let outlookOutcome = outlooks ? environment.spcSync.syncConvectiveOutlooks() : nil
            return await .init(map: mapOutcome, outlook: outlookOutcome)
        }
    }

    /// Empty revisions that cannot seed a retained lookup can still publish at the accepting run's core commit.
    private static func awaitsDay1Commit(_ outcome: SpcMapSyncOutcome?) -> Bool {
        guard outcome?.convective == .accepted, case .acceptedAllClear = outcome?.convectiveSource else { return false }
        return true
    }

    private func refreshWeatherIfNeeded(
        plan: HomeIngestionPlan,
        context: LocationContext?,
        feedID: String?,
        now: Date,
        progress: HomeIngestionRunProgress
    ) async -> WeatherRefreshAttempt {
        guard plan.lanes.contains(.weather) else {
            environment.logger.debug("Skipping home ingestion weather refresh reason=lane-not-requested")
            return .init(result: .skipped, wasAttempted: false, networkSucceededAt: nil)
        }
        guard let context else {
            await progress.report(.skipped(.lane(.weather)))
            environment.logger.debug("Skipping home ingestion weather refresh reason=no-location-context")
            return .init(result: .skipped, wasAttempted: false, networkSucceededAt: nil)
        }
        guard weatherKitRefreshPolicy.shouldSync(
            now: now,
            lastSync: freshness.lastWeatherSyncAt,
            force: plan.forcedLanes.contains(.weather)
        ) else {
            await progress.report(.skipped(.lane(.weather, refreshKey: context.refreshKey)))
            environment.logger.debug("Skipping home ingestion weather refresh reason=freshness")
            return .init(result: .skipped, wasAttempted: false, networkSucceededAt: nil)
        }

        let location = CLLocation(
            latitude: context.snapshot.coordinates.latitude,
            longitude: context.snapshot.coordinates.longitude
        )
        await progress.report(.started(.lane(.weather, refreshKey: context.refreshKey)))
        await recordWeatherFeedStart(feedID: feedID, attemptedAt: now)
        environment.logger.info("Running home ingestion weather refresh")
        let weatherResult = await environment.weatherClient.currentWeather(for: location)
        let networkSucceededAt = isSuccessfulWeatherResult(weatherResult) ? Date() : nil
        await recordWeatherFetchResult(
            feedID: feedID,
            result: weatherResult,
            networkSucceededAt: networkSucceededAt,
            attemptedAt: now
        )
        switch weatherResult {
        case .success(let weather):
            if weather != nil {
                environment.logger.debug("Finished home ingestion weather refresh result=success")
            } else {
                environment.logger.debug("Finished home ingestion weather refresh result=empty")
            }
        case .failure:
            environment.logger.debug("Finished home ingestion weather refresh result=failure")
        case .skipped:
            environment.logger.debug("Finished home ingestion weather refresh result=skipped")
        }
        await progress.report(.completed(.lane(.weather, refreshKey: context.refreshKey)))
        return .init(result: weatherResult, wasAttempted: true, networkSucceededAt: networkSucceededAt)
    }

    private func refreshAirQuality(
        context: LocationContext?,
        plan: HomeIngestionPlan,
        executionMode: HTTPExecutionMode
    ) async -> HomeAirQualityPublicationOutcome {
        guard shouldRefreshAirQuality(for: plan, executionMode: executionMode) else { return .preserve }
        guard let context, let querying = environment.airQualityQuerying else { return .preserve }

        do {
            let response = try await HTTPExecutionMode.$current.withValue(executionMode) {
                try await querying.fetchCurrentAirQuality(h3Cell: context.h3Cell)
            }
            guard let response else {
                return .preserve
            }
            guard let projectionStore = environment.projectionStore else {
                environment.logger.error("AQI persistence unavailable; preserving projected response")
                return .preserve
            }

            do {
                let accepted = try await projectionStore.updateAirQuality(
                    response,
                    for: context,
                    loadedAt: .now
                )
                guard let acceptedAirQuality = accepted.airQuality else {
                    environment.logger.error(
                        "AQI persistence returned no accepted response; preserving projected response"
                    )
                    return .preserve
                }
                return .replace(acceptedAirQuality)
            } catch is CancellationError {
                return .preserve
            } catch {
                environment.logger.error(
                    "AQI persistence unavailable; preserving projected response error=\(String(describing: error), privacy: .public)"
                )
                return .preserve
            }
        } catch is CancellationError {
            return .preserve
        } catch {
            environment.logger.debug("AQI refresh unavailable; continuing home refresh error=\(String(describing: error), privacy: .public)")
            return .preserve
        }
    }

    private func shouldRefreshAirQuality(
        for plan: HomeIngestionPlan,
        executionMode: HTTPExecutionMode
    ) -> Bool {
        plan.lanes.contains(.weather) && executionMode == .foreground
    }

    private func persistProjection(
        for plan: HomeIngestionPlan,
        context: LocationContext,
        snapshot: HomeSnapshot,
        weatherRefreshResult: HomeWeatherRefreshResult,
        loadedAt: Date,
        slowProductDecision: SlowProductPersistenceDecision,
        day1Risk: SPCDay1LocalRisk?,
        committedFire: HomeFireProjectionCommit?,
        acceptsHotFeedSnapshot: Bool
    ) async -> ProjectionPersistenceResult {
        guard let projectionStore = environment.projectionStore else { return .unavailable }

        let weather: SummaryWeather??
        if case .success(let refreshedWeather) = weatherRefreshResult {
            weather = .some(refreshedWeather)
        } else {
            weather = nil
        }
        let updatesLegacyFire = environment.fireRiskRepo == nil && slowProductDecision.updatesFire
        let slowProducts = slowProductDecision.updatesConvective || updatesLegacyFire
            || day1Risk != nil || committedFire != nil
            ? (
                stormRisk: snapshot.stormRisk,
                severeRisk: snapshot.severeRisk,
                fireRisk: snapshot.fireRisk
            )
            : nil
        let hotAlerts = acceptsHotFeedSnapshot
            ? (alerts: snapshot.alerts, mesos: snapshot.mesos)
            : nil

        guard weather != nil || slowProducts != nil || hotAlerts != nil else {
            let projection: HomeProjectionRecord?
            let publication: WidgetSnapshotPublication?
            do {
                publication = try await projectionStore.widgetPublication(for: context)
                projection = publication?.projection
            } catch {
                environment.logger.error(
                    "Failed to load the persisted home projection during ingestion: \(error.localizedDescription, privacy: .public)"
                )
                return .failed(nil)
            }

            do {
                try refreshWidgets(
                    for: plan,
                    publication: publication,
                    loadedAt: loadedAt,
                    slowProductDecision: slowProductDecision,
                    acceptsHotFeedSnapshot: acceptsHotFeedSnapshot
                )
            } catch {
                environment.logger.error(
                    "Failed to refresh home widgets from the persisted projection: \(error.localizedDescription, privacy: .public)"
                )
            }
            return .notRequired(projection)
        }

        let acknowledgement: HomeProjectionCommitAcknowledgement
        do {
            acknowledgement = try await projectionStore.commitCore(
                .init(
                    weather: weather,
                    slowProducts: slowProducts,
                    updatesConvectiveRisk: slowProductDecision.updatesConvective,
                    updatesFireRisk: updatesLegacyFire,
                    convectiveSource: slowProductDecision.convectiveSource,
                    day1Risk: day1Risk,
                    fireSource: slowProductDecision.fireSource,
                    committedFire: committedFire,
                    riskComparisonMode: plan.executionClass == .background ? .evaluate : .observeOnly,
                    hotAlerts: hotAlerts
                ),
                for: context,
                loadedAt: loadedAt
            )
        } catch {
            environment.logger.error(
                "Failed to persist home projection during ingestion: \(error.localizedDescription, privacy: .public)"
            )
            let retainedProjection = try? await projectionStore.projection(for: context)
            return .failed(retainedProjection)
        }

        do {
            try refreshWidgets(
                for: plan,
                publication: acknowledgement.widgetPublication,
                loadedAt: loadedAt,
                slowProductDecision: slowProductDecision,
                acceptedDay1Risk: acknowledgement.acceptedDay1Risk,
                acceptsHotFeedSnapshot: acceptsHotFeedSnapshot
            )
        } catch {
            environment.logger.error(
                "Failed to refresh home widgets from the persisted projection: \(error.localizedDescription, privacy: .public)"
            )
        }
        return .committed(acknowledgement)
    }

    private func refreshWidgets(
        for plan: HomeIngestionPlan,
        publication: WidgetSnapshotPublication?,
        loadedAt: Date,
        slowProductDecision: SlowProductPersistenceDecision,
        acceptedDay1Risk: SPCDay1LocalRisk? = nil,
        acceptsHotFeedSnapshot: Bool
    ) throws {
        guard shouldRefreshHomeWidgetsForEnvironment(ProcessInfo.processInfo.environment) else {
            return
        }
        guard let widgetSnapshotRefresher = environment.widgetSnapshotRefresher,
              let scope = homeWidgetRefreshScope(for: plan) else {
            return
        }
        if case .riskOrLocationProjection = scope,
           slowProductDecision.shouldRefreshRiskWidgets == false && acceptedDay1Risk == nil {
            return
        }
        if case .activeAlertProjection = scope, acceptsHotFeedSnapshot == false {
            return
        }
        guard let publication else {
            return
        }
        try widgetSnapshotRefresher.refresh(
            scope: scope,
            input: .init(
                publication: publication,
                generatedAt: loadedAt,
                riskSnapshotTimestamp: slowProductDecision.convectiveFreshnessTimestamp(acceptedDay1Risk: acceptedDay1Risk)
            )
        )
    }

    private func reconcilingRejectedRiskDomains(
        in snapshot: HomeSnapshot,
        for context: LocationContext,
        decision: SlowProductPersistenceDecision
    ) async -> HomeSnapshot {
        guard decision.reconcilesRejectedDomains else { return snapshot }

        var reconciled = snapshot
        let projection: HomeProjectionRecord?
        do {
            projection = try await environment.projectionStore?.projection(for: context)
        } catch {
            projection = nil
            environment.logger.error(
                "Failed to load prior home projection while preserving rejected SPC domains: \(error.localizedDescription, privacy: .public)"
            )
        }

        if decision.updatesConvective == false {
            reconciled.stormRisk = projection?.stormRisk
            reconciled.severeRisk = projection?.severeRisk
        }
        if decision.updatesFire == false {
            reconciled.fireRisk = projection?.fireRisk
        }
        return reconciled
    }

    private func httpExecutionMode(for plan: HomeIngestionPlan) -> HTTPExecutionMode {
        switch plan.executionClass {
        case .foreground:
            .foreground
        case .background:
            .background
        }
    }

    private func throwIfBackgroundDeadlineExceeded() async throws {
        try await BackgroundRefreshExecutionContext.current?.deadlineState.throwIfExceeded()
    }

    private func checkHotOnlyPublicationBudget() async throws {
        try await throwIfBackgroundDeadlineExceeded()
        try Task.checkCancellation()
        if let budget = BackgroundRefreshExecutionContext.current?.budget, ContinuousClock().now >= budget.workDeadline {
            throw CancellationError()
        }
    }

    private func shouldAdmitStormSetupEnrichment(executionMode: HTTPExecutionMode) async throws -> Bool {
        guard executionMode == .background, let executionContext = BackgroundRefreshExecutionContext.current else {
            return true
        }

        let admission = executionContext.budget.admission(
            for: .seconds(5),
            at: ContinuousClock().now,
            isCancelled: Task.isCancelled
        )
        switch admission {
        case .admitted:
            return true
        case .cancelled:
            throw CancellationError()
        case .workDeadlineReached, .insufficientTime:
            return false
        }
    }

    private func throwIfBackgroundEnrichmentCancelled(executionMode: HTTPExecutionMode) async throws {
        guard executionMode == .background else { return }
        try Task.checkCancellation()
        try await throwIfBackgroundDeadlineExceeded()
    }

    private func slowProductPersistenceDecision(
        plan: HomeIngestionPlan,
        mapSyncOutcome: SpcMapSyncOutcome?
    ) -> SlowProductPersistenceDecision {
        let shouldUpdateSlowProjection = plan.lanes.contains(.slowProducts)
        guard shouldUpdateSlowProjection else {
            let decision = SlowProductPersistenceDecision(
                updatesConvective: false,
                updatesFire: false,
                convectiveSource: nil,
                fireSource: nil,
                reconcilesRejectedDomains: false,
                shouldRefreshRiskWidgets: true
            )
            logSlowProductPersistenceDecision(
                mapSyncOutcome: mapSyncOutcome,
                decision: decision,
                reason: "lane_not_requested"
            )
            return decision
        }

        guard let mapSyncOutcome else {
            let shouldReconcileRisk = plan.isLocationBearing || plan.executionClass == .background
            let decision = SlowProductPersistenceDecision(
                updatesConvective: shouldReconcileRisk,
                updatesFire: shouldReconcileRisk,
                convectiveSource: nil,
                fireSource: nil,
                reconcilesRejectedDomains: false,
                shouldRefreshRiskWidgets: shouldReconcileRisk
            )
            logSlowProductPersistenceDecision(
                mapSyncOutcome: nil,
                decision: decision,
                reason: "sync_outcome_unavailable"
            )
            return decision
        }

        let updatesConvective = mapSyncOutcome.convective.authorizesProjection
        let updatesFire = mapSyncOutcome.fire.authorizesProjection
        let decision = SlowProductPersistenceDecision(
            updatesConvective: updatesConvective,
            updatesFire: updatesFire,
            convectiveSource: mapSyncOutcome.convective == .accepted ? mapSyncOutcome.convectiveSource : nil,
            fireSource: mapSyncOutcome.fire == .accepted ? mapSyncOutcome.fireSource : nil,
            reconcilesRejectedDomains: updatesConvective == false || updatesFire == false,
            shouldRefreshRiskWidgets: updatesConvective || updatesFire
        )
        logSlowProductPersistenceDecision(
            mapSyncOutcome: mapSyncOutcome,
            decision: decision,
            reason: "map_sync_domain_authority"
        )
        return decision
    }

    private func logSlowProductPersistenceDecision(
        mapSyncOutcome: SpcMapSyncOutcome?,
        decision: SlowProductPersistenceDecision,
        reason: String
    ) {
        let outcome = mapSyncOutcome.map(Self.logName(for:)) ?? "none"
        environment.logger.info(
            "spc_map_persistence_projection_decision mapSyncOutcome=\(outcome, privacy: .public) reason=\(reason, privacy: .public) convective=\(decision.updatesConvective ? "updated" : "preserved", privacy: .public) fire=\(decision.updatesFire ? "updated" : "preserved", privacy: .public) widgets=\(decision.shouldRefreshRiskWidgets ? "updated" : "preserved", privacy: .public)"
        )
    }

    private static func logName(for outcome: SpcMapSyncOutcome) -> String {
        "convective=\(logName(for: outcome.convective)),fire=\(logName(for: outcome.fire))"
    }

    private static func logName(for outcome: SpcMapSyncDomainOutcome) -> String {
        switch outcome {
        case .accepted:
            return "accepted"
        case .rejected:
            return "rejected"
        case .deferred:
            return "deferred"
        case .skipped:
            return "skipped"
        case .failed:
            return "failed"
        }
    }

}

func shouldRefreshHomeWidgetsForEnvironment(_ environment: [String: String]) -> Bool {
    environment["UI_TESTS_STATIC_HOME"] != "1"
        || environment["UI_TESTS_STATIC_WIDGETS"] != "1"
}

func homeWidgetRefreshScope(for plan: HomeIngestionPlan) -> WidgetSnapshotChangeScope? {
    if plan.provenance.contains(.remoteHotAlertReceived) || plan.provenance.contains(.remoteHotAlertOpened) {
        return nil
    }

    if plan.lanes.contains(.slowProducts) || plan.isLocationBearing {
        return .riskOrLocationProjection
    }

    if plan.lanes.contains(.hotAlerts) {
        return .activeAlertProjection
    }

    return nil
}
