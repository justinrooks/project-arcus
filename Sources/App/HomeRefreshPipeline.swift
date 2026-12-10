//
//  HomeRefreshPipeline.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import CoreLocation
import Observation
import OSLog
import SwiftUI
import ArcusCore

protocol HomeWeatherQuerying: Sendable {
    func currentWeather(for location: CLLocation) async -> HomeWeatherRefreshResult
}

enum HomeWeatherRefreshResult: Sendable, Equatable {
    case skipped
    case success(SummaryWeather?)
    case failure

    var weather: SummaryWeather? {
        if case .success(let weather) = self {
            return weather
        }
        return nil
    }
}

struct HomeManualRefreshAccessibilityEvent: Equatable {
    let id: UUID
    let message: String
}

@MainActor
protocol HomeLocationContextPreparing: AnyObject {
    var currentContext: LocationContext? { get }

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
}

extension WeatherClient: HomeWeatherQuerying {}
extension LocationSession: HomeLocationContextPreparing {}

struct HomeRiskSnapshot {
    var stormRisk: StormRiskLevel?
    var severeRisk: SevereWeatherThreat?
    var fireRisk: FireRiskLevel?
}

struct HomeAlertSnapshot: Equatable {
    var refreshKey: LocationContext.RefreshKey?
    var mesos: [MdDTO] = []
    var alerts: [AlertDTO] = []
}

struct HomeOutlookSnapshot {
    var outlooks: [ConvectiveOutlookDTO] = []
    var outlook: ConvectiveOutlookDTO?
}

@MainActor
@Observable
final class HomeRefreshPipeline {
    enum ManualRefreshSource: Equatable {
        case today
        case alerts
    }

    private enum RefreshOutcome: Equatable {
        case completed
        case failed
        case cancelled
    }

    private struct AcceptedCorePublication: Equatable {
        let submissionID: UUID
        let runID: UUID
        let refreshKey: LocationContext.RefreshKey?
    }

    private struct InitialCoreResolutionAttempt {
        var projectionKey: String?
        var activeStages: Int
    }

    struct Environment {
        let logger: Logger
        let sync: any SpcSyncing
        let outlooks: any SpcOutlookQuerying
        let coordinator: any HomeIngestionCoordinating
        let locationSession: any HomeLocationContextPreparing
    }

    static let foregroundRefreshCadence: TimeInterval = 120

    private let foregroundTimerInterval: Duration
    private let foregroundTimerSleep: @Sendable (Duration) async throws -> Void
    private let performanceSignposter = OSSignposter(logger: Logger.appHomeRefresh)

    private var environment: Environment?
    private(set) var lastResolvedLocationScopedRefreshKey: LocationContext.RefreshKey?
    private(set) var stormSetupRefreshKey: LocationContext.RefreshKey?
    private(set) var alertSnapshotRefreshKey: LocationContext.RefreshKey?
    private(set) var airQualityRefreshKey: LocationContext.RefreshKey?
    private var foregroundTimerTask: Task<Void, Never>?
    private(set) var foregroundRefreshGeneration = 0
    private var lastHandledScenePhase: ScenePhase?
    private var deferredContextRefreshKey: LocationContext.RefreshKey?
    private var deferredContextRecovery = false
    private var handledInterruptionRevision: UInt64 = 0
    private var activeRefreshCount = 0
    private var followUpRefreshCount = 0
    private struct IngestionObservation {
        var runID: UUID?
    }

    @ObservationIgnored private var ingestionObservations: [UUID: IngestionObservation] = [:]
    @ObservationIgnored private var progressByRun: [UUID: HomeIngestionProgress] = [:]
    private var activeIngestionScopes: Set<HomeIngestionProgressScope> = []
    private var latestVisibleSubmissionID: UUID?
    private var acceptedCorePublication: AcceptedCorePublication?
    private var suppressedCoreSubmissionID: UUID?
    private var initialCoreResolutionAttempts: [UUID: InitialCoreResolutionAttempt] = [:]
    private var manualRefreshProjectionKey: String?
    private var manualRefreshAttemptID: UUID?
    private struct StormSetupActivity {
        let id: UUID
        let refreshKey: LocationContext.RefreshKey
    }

    private var manualStormSetupActivity: StormSetupActivity?
    private var automaticStormSetupActivity: StormSetupActivity?
    private(set) var stormSetupAttemptResult: HomeStormSetupRefreshResult?
    var stormSetupActivityRefreshKey: LocationContext.RefreshKey? {
        manualStormSetupActivity?.refreshKey ?? automaticStormSetupActivity?.refreshKey
    }
    var isStormSetupRefreshInFlight: Bool { stormSetupActivityRefreshKey != nil }
    private var finishedStormSetupRunID: UUID?
    private(set) var isManualRefreshInFlight = false
    private(set) var didManualRefreshFail = false
    private(set) var didManualAlertRefreshFail = false
    private(set) var manualRefreshAccessibilityEvent: HomeManualRefreshAccessibilityEvent?
    private(set) var manualRefreshSuccessEvent: UUID?

    var snap: LocationSnapshot?
    var summaryWeather: SummaryWeather?
    var stormSetup: StormSetupDTO?
    var stormSetupCurrentResponse: StormSetupCurrentResponse?
    var airQuality: AirQualityCurrentResponse?
    private(set) var riskSnapshot: HomeRiskSnapshot
    private(set) var alertSnapshot: HomeAlertSnapshot
    private(set) var outlookSnapshot: HomeOutlookSnapshot
    private(set) var outlookRefreshStatus: ConvectiveOutlookRefreshStatus
    private(set) var hasAcceptedEmptyOutlookSnapshot = false
    private(set) var acceptedDay1: HomeVisibleRevision.Day1.Accepted?
    var resolutionState: SummaryResolutionState {
        let currentKey = environment?.locationSession.currentContext?.refreshKey
        var state = SummaryResolutionState()
        for scope in activeIngestionScopes {
            switch scope {
            case .location(let lanes):
                state.resolvingSections.formUnion(summarySections(for: lanes))
            case .lane(let lane, let refreshKey):
                guard refreshKey == nil || refreshKey == currentKey else { continue }
                state.resolvingSections.formUnion(summarySections(for: lane))
                guard refreshKey != nil else { continue }
                if lane == .weather { state.activeSections.insert(.conditions) }
                if lane == .slowProducts { state.activeSections.insert(.stormRisk) }
                if lane == .hotAlerts { state.activeSections.insert(.alerts) }
            case .fireProducts(let refreshKey):
                if refreshKey == nil || refreshKey == currentKey { state.isFireProductResolving = true }
            case .day1Products:
                state.isDay1ProductResolving = true
            case .outlook(let refreshKey):
                if refreshKey == nil || refreshKey == currentKey { state.resolvingSections.insert(.outlook) }
            }
        }
        return state
    }

    var stormRisk: StormRiskLevel? { riskSnapshot.stormRisk }
    var severeRisk: SevereWeatherThreat? { riskSnapshot.severeRisk }
    var fireRisk: FireRiskLevel? { riskSnapshot.fireRisk }
    var mesos: [MdDTO] { alertSnapshot.mesos }
    var alerts: [AlertDTO] { alertSnapshot.alerts }
    var outlooks: [ConvectiveOutlookDTO] { outlookSnapshot.outlooks }
    var outlook: ConvectiveOutlookDTO? { outlookSnapshot.outlook }
    var isRefreshInFlight: Bool {
        activeRefreshCount > 0 || followUpRefreshCount > 0
    }

    func isInitialCoreResolutionInFlight(for projectionKey: String?) -> Bool {
        initialCoreResolutionAttempts.values.contains { attempt in
            attempt.projectionKey == nil || attempt.projectionKey == projectionKey
        }
    }

    init(
        initialSnap: LocationSnapshot? = nil,
        initialStormRisk: StormRiskLevel? = nil,
        initialSevereRisk: SevereWeatherThreat? = nil,
        initialFireRisk: FireRiskLevel? = nil,
        initialStormSetup: StormSetupDTO? = nil,
        initialStormSetupCurrentResponse: StormSetupCurrentResponse? = nil,
        initialStormSetupRefreshKey: LocationContext.RefreshKey? = nil,
        initialAlertSnapshotRefreshKey: LocationContext.RefreshKey? = nil,
        initialMesos: [MdDTO] = [],
        initialAlerts: [AlertDTO] = [],
        initialOutlooks: [ConvectiveOutlookDTO] = [],
        initialOutlook: ConvectiveOutlookDTO? = nil,
        initialRefreshInFlight: Bool = false,
        initialStormSetupRefreshInFlight: Bool = false,
        initialStormSetupAttemptResult: HomeStormSetupRefreshResult? = nil,
        foregroundTimerInterval: Duration = .seconds(HomeRefreshPipeline.foregroundRefreshCadence),
        foregroundTimerSleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.snap = initialSnap
        self.stormSetup = initialStormSetup
        self.stormSetupCurrentResponse = initialStormSetupCurrentResponse
        self.stormSetupRefreshKey = initialStormSetupRefreshKey
        self.alertSnapshotRefreshKey = initialAlertSnapshotRefreshKey
        self.riskSnapshot = HomeRiskSnapshot(
            stormRisk: initialStormRisk,
            severeRisk: initialSevereRisk,
            fireRisk: initialFireRisk
        )
        self.alertSnapshot = HomeAlertSnapshot(
            refreshKey: initialAlertSnapshotRefreshKey,
            mesos: initialMesos,
            alerts: initialAlerts
        )
        self.outlookSnapshot = HomeOutlookSnapshot(
            outlooks: initialOutlooks,
            outlook: initialOutlook
        )
        self.activeRefreshCount = initialRefreshInFlight ? 1 : 0
        if initialStormSetupRefreshInFlight, let initialStormSetupRefreshKey {
            automaticStormSetupActivity = StormSetupActivity(id: UUID(), refreshKey: initialStormSetupRefreshKey)
        }
        self.stormSetupAttemptResult = initialStormSetupAttemptResult
        self.outlookRefreshStatus = initialOutlooks.isEmpty && initialOutlook == nil ? .loading : .success(hasContent: true)
        self.foregroundTimerInterval = foregroundTimerInterval
        self.foregroundTimerSleep = foregroundTimerSleep
    }

    isolated deinit {
        foregroundTimerTask?.cancel()
    }

    func updateEnvironment(_ environment: Environment) {
        self.environment = environment
    }

    func resetLocationRefreshContext() {
        deferredContextRefreshKey = nil
        deferredContextRecovery = false
        resetStormSetupActivity()
        didManualAlertRefreshFail = false
    }

    func handleScenePhaseChange(_ newPhase: ScenePhase, environment: Environment) async {
        updateEnvironment(environment)

        if lastHandledScenePhase == newPhase {
            if newPhase == .active {
                startForegroundTimerIfNeeded()
            }
            environment.logger.debug(
                "Ignoring duplicate home refresh scene phase change phase=\(newPhase.logName, privacy: .public)"
            )
            return
        }
        lastHandledScenePhase = newPhase

        if newPhase == .active {
            startForegroundTimerIfNeeded()
            environment.logger.info(
                "Scheduling foreground refresh trigger=\(HomeRefreshTrigger.foregroundActivate.logName, privacy: .public)"
            )
            await submit(.sceneActive, waitsForCompletion: false)
            return
        }

        environment.logger.debug("Stopping foreground refresh timer phase=\(newPhase.logName, privacy: .public)")
        foregroundTimerTask?.cancel()
        foregroundTimerTask = nil
    }

    func forceRefreshCurrentContext(
        showsLoading: Bool,
        environment: Environment,
        source: ManualRefreshSource = .today
    ) async {
        updateEnvironment(environment)
        isManualRefreshInFlight = true
        didManualRefreshFail = false
        didManualAlertRefreshFail = false
        let manualRefreshAttemptID = UUID()
        manualRefreshProjectionKey = environment.locationSession.currentContext.map(HomeProjection.projectionKey(for:))
        self.manualRefreshAttemptID = manualRefreshAttemptID
        postManualRefreshAccessibilityEvent("Refreshing conditions.")
        await submit(
            .manual,
            waitsForCompletion: showsLoading,
            manualRefreshSource: source,
            manualRefreshAttemptID: manualRefreshAttemptID
        )
    }

    func refreshOutlooksManually(environment: Environment) async {
        updateEnvironment(environment)
        outlookRefreshStatus = .loading

        let outcome = await HTTPExecutionMode.$current.withValue(.foreground) {
            await environment.sync.syncConvectiveOutlooks()
        }
        guard outcome.isCanonicalAcceptance else {
            outlookRefreshStatus = .failed
            environment.logger.error("Manual convective outlook refresh finished result=\(String(describing: outcome), privacy: .public)")
            return
        }
        await refreshOutlooks(using: environment.outlooks)
    }

    func refreshStormSetupManually(environment: Environment) async {
        updateEnvironment(environment)
        guard let context = environment.locationSession.currentContext else {
            environment.logger.debug("Skipping manual Storm Setup refresh reason=no-location")
            return
        }
        guard let coordinator = environment.coordinator as? any HomeStormSetupManualRefreshing else {
            environment.logger.error("Skipping manual Storm Setup refresh reason=unsupported-coordinator")
            return
        }

        guard stormSetupActivityRefreshKey != context.refreshKey else { return }
        if stormSetupRefreshKey != context.refreshKey {
            resetStormSetupActivity()
            stormSetup = nil
            stormSetupCurrentResponse = nil
            stormSetupRefreshKey = context.refreshKey
        }
        guard !isStormSetupRefreshInFlight else { return }
        let attemptID = UUID()
        manualStormSetupActivity = StormSetupActivity(id: attemptID, refreshKey: context.refreshKey)
        defer {
            if manualStormSetupActivity?.id == attemptID {
                manualStormSetupActivity = nil
            }
        }

        let snapshot = HomeSnapshot(
            locationContext: context,
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormSetup: stormSetup,
            stormSetupCurrentResponse: stormSetupCurrentResponse,
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            fireRisk: fireRisk,
            mesos: mesos,
            alerts: alerts,
            outlooks: outlooks,
            latestOutlook: outlook
        )
        let decision = await coordinator.refreshStormSetupManually(context: context, snapshot: snapshot)
        guard manualStormSetupActivity?.id == attemptID,
              environment.locationSession.currentContext?.refreshKey == context.refreshKey else {
            environment.logger.debug("Discarding manual Storm Setup refresh reason=context-changed")
            return
        }
        recordStormSetupResult(decision.result)
        applyStormSetup(
            .init(
                snapshot: HomeSnapshot(
                    refreshKey: context.refreshKey,
                    stormSetup: decision.stormSetup,
                    stormSetupCurrentResponse: decision.currentResponse
                )
            )
        )
    }

    func enqueueRefresh(_ trigger: HomeView.RefreshTrigger, environment: Environment) async {
        updateEnvironment(environment)
        await submit(trigger, waitsForCompletion: false)
    }

    func handleContextRefreshKeyChange(
        _ newKey: LocationContext.RefreshKey?,
        scenePhase: ScenePhase,
        environment: Environment,
        interruptionRevision: UInt64 = 0
    ) async {
        updateEnvironment(environment)
        if newKey != (stormSetupActivityRefreshKey ?? stormSetupRefreshKey) { resetStormSetupActivity() }
        let projectionKey = environment.locationSession.currentContext.map(HomeProjection.projectionKey(for:))
        if manualRefreshProjectionKey != projectionKey {
            isManualRefreshInFlight = false
            didManualRefreshFail = false
            manualRefreshProjectionKey = nil
        }
        guard scenePhase == .active, let newKey,
              environment.locationSession.currentContext?.refreshKey == newKey else { return }
        guard interruptionRevision >= handledInterruptionRevision else { return }
        let isRecovery = interruptionRevision > handledInterruptionRevision
        handledInterruptionRevision = interruptionRevision

        if isRefreshInFlight {
            environment.logger.debug(
                "Deferring foreground refresh trigger=\(HomeRefreshTrigger.foregroundLocationChange.logName, privacy: .public) while activeRefreshCount=\(self.activeRefreshCount, privacy: .public) followUpRefreshCount=\(self.followUpRefreshCount, privacy: .public)"
            )
            deferredContextRefreshKey = newKey
            deferredContextRecovery = deferredContextRecovery || isRecovery
            return
        }

        guard isRecovery || newKey != lastResolvedLocationScopedRefreshKey else {
            environment.logger.debug(
                "Skipping foreground refresh trigger=\(HomeRefreshTrigger.foregroundLocationChange.logName, privacy: .public) because the location scope is already resolved"
            )
            return
        }

        environment.logger.info(
            "Scheduling foreground refresh trigger=\(HomeRefreshTrigger.foregroundLocationChange.logName, privacy: .public)"
        )
        await submit(.contextChanged, waitsForCompletion: false)
    }

    func waitForIdle() async {
        while activeRefreshCount > 0 || followUpRefreshCount > 0 {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private func startForegroundTimerIfNeeded() {
        guard foregroundTimerTask == nil else { return }

        let interval = foregroundTimerInterval
        let sleep = foregroundTimerSleep
        foregroundTimerTask = Task { @MainActor [weak self] in
            while Task.isCancelled == false {
                do {
                    try await sleep(interval)
                } catch {
                    return
                }
                // Retain the owner only for this tick, never across the next sleep.
                guard Task.isCancelled == false, let self else { return }
                self.foregroundRefreshGeneration &+= 1
                await self.submit(.timer, waitsForCompletion: false)
            }
        }
    }

    private func submit(
        _ trigger: HomeView.RefreshTrigger,
        waitsForCompletion: Bool,
        manualRefreshSource: ManualRefreshSource = .today,
        manualRefreshAttemptID: UUID? = nil
    ) async {
        guard let environment else { return }

        if trigger == .contextChanged {
            didManualAlertRefreshFail = false
        }

        environment.logger.info(
            "Foreground refresh started trigger=\(trigger.logName, privacy: .public) waitsForCompletion=\(waitsForCompletion, privacy: .public)"
        )
        let coreResolutionAttemptID = beginInitialCoreResolutionAttempt(
            for: trigger,
            environment: environment
        )
        activeRefreshCount += 1

        if waitsForCompletion {
            let outcome = await runRefresh(
                trigger,
                environment: environment,
                coreResolutionAttemptID: coreResolutionAttemptID
            )
            finishForegroundRefresh(coreResolutionAttemptID: coreResolutionAttemptID)
            if trigger == .manual {
                completeManualRefresh(
                    outcome: outcome,
                    source: manualRefreshSource,
                    attemptID: manualRefreshAttemptID
                )
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.runRefresh(
                trigger,
                environment: environment,
                coreResolutionAttemptID: coreResolutionAttemptID
            )
            self.finishForegroundRefresh(coreResolutionAttemptID: coreResolutionAttemptID)
            if trigger == .manual {
                self.completeManualRefresh(
                    outcome: outcome,
                    source: manualRefreshSource,
                    attemptID: manualRefreshAttemptID
                )
            } else if outcome == .completed {
                self.didManualRefreshFail = false
                self.didManualAlertRefreshFail = false
            }
        }
    }

    private func runRefresh(
        _ trigger: HomeView.RefreshTrigger,
        environment: Environment,
        coreResolutionAttemptID: UUID?
    ) async -> RefreshOutcome {
        let startedAt = Date()
        do {
            let snapshot: HomeSnapshot
            if shouldPrimeSummary(for: trigger) {
                snapshot = try await observeIngestion(
                    makePrimeRequest(for: trigger, using: environment.locationSession),
                    environment: environment
                )
                updateInitialCoreResolutionAttempt(
                    coreResolutionAttemptID,
                    projectionKey: snapshot.locationContext.map(HomeProjection.projectionKey(for:))
                )
                scheduleFollowUpRefresh(
                    makeFollowUpRequest(for: trigger, resolvedContext: snapshot.locationContext),
                    environment: environment,
                    coreResolutionAttemptID: coreResolutionAttemptID
                )
            } else {
                snapshot = try await enqueueVisibleSnapshot(
                    makeRequest(for: trigger, using: environment.locationSession),
                    environment: environment
                )
                updateInitialCoreResolutionAttempt(
                    coreResolutionAttemptID,
                    projectionKey: snapshot.locationContext.map(HomeProjection.projectionKey(for:))
                )
            }
            let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            environment.logger.info(
                "Foreground refresh finished trigger=\(trigger.logName, privacy: .public) result=success durationMs=\(durationMs, privacy: .public) hasLocationSnapshot=\((snapshot.locationSnapshot != nil), privacy: .public) alertss=\(snapshot.alerts.count, privacy: .public) mesos=\(snapshot.mesos.count, privacy: .public) outlooks=\(snapshot.outlooks.count, privacy: .public) weather=\((snapshot.weather != nil), privacy: .public)"
            )
            if trigger == .manual {
                didManualAlertRefreshFail = snapshot.freshness.lastHotFeedSyncAt == nil
            }
            return refreshOutcome(
                for: snapshot,
                environment: environment,
                requiresAcceptedRequestedLanes: trigger == .manual
            )
        } catch is CancellationError {
            if trigger == .manual { didManualAlertRefreshFail = false }
            environment.logger.notice(
                "Foreground refresh cancelled trigger=\(trigger.logName, privacy: .public)"
            )
            return .cancelled
        } catch {
            if trigger == .manual { didManualAlertRefreshFail = !(error is HomeSnapshotStore.ForecastReadFailure) }
            let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            environment.logger.error(
                "Foreground refresh finished trigger=\(trigger.logName, privacy: .public) result=failure durationMs=\(durationMs, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return .failed
        }
    }

    private func refreshOutcome(
        for snapshot: HomeSnapshot,
        environment: Environment,
        requiresAcceptedRequestedLanes: Bool = false
    ) -> RefreshOutcome {
        guard let context = snapshot.locationContext,
              snapshot.weatherRefreshResult != .failure,
              snapshot.weatherRefreshResult != .skipped,
              environment.locationSession.currentContext.map(HomeProjection.projectionKey(for:))
                == HomeProjection.projectionKey(for: context) else {
            return .failed
        }
        if requiresAcceptedRequestedLanes {
            guard snapshot.freshness.lastHotFeedSyncAt != nil,
                  snapshot.freshness.lastMapProductSyncAt != nil,
                  snapshot.freshness.lastOutlookSyncAt != nil else {
                return .failed
            }
        }
        return .completed
    }

    private func completeManualRefresh(
        outcome: RefreshOutcome,
        source: ManualRefreshSource,
        attemptID: UUID?
    ) {
        guard manualRefreshAttemptID == attemptID else { return }

        isManualRefreshInFlight = false
        let currentProjectionKey = environment?.locationSession.currentContext.map(HomeProjection.projectionKey(for:))
        guard currentProjectionKey == manualRefreshProjectionKey else {
            manualRefreshProjectionKey = nil
            manualRefreshAttemptID = nil
            didManualAlertRefreshFail = false
            return
        }
        manualRefreshProjectionKey = nil
        manualRefreshAttemptID = nil
        switch outcome {
        case .completed:
            didManualRefreshFail = false
            if source == .today {
                manualRefreshSuccessEvent = UUID()
            }
            postManualRefreshAccessibilityEvent("Conditions refreshed.")
        case .failed:
            didManualRefreshFail = true
            postManualRefreshAccessibilityEvent("Refresh couldn't complete.")
        case .cancelled:
            didManualRefreshFail = false
        }
    }

    private func postManualRefreshAccessibilityEvent(_ message: String) {
        manualRefreshAccessibilityEvent = HomeManualRefreshAccessibilityEvent(id: UUID(), message: message)
    }

    private func refreshOutlooks(using outlooksService: any SpcOutlookQuerying) async {
        let startedAt = Date()
        do {
            let collection = try await outlooksService.getConvectiveOutlookSnapshot()
            let dtos = collection.outlooks
            let latest = dtos.max(by: { $0.published < $1.published })
            outlookSnapshot = HomeOutlookSnapshot(outlooks: dtos, outlook: latest)
            outlookRefreshStatus = collection.isAccepted
                ? .success(hasContent: dtos.isEmpty == false) : .failed
            hasAcceptedEmptyOutlookSnapshot = collection.isAcceptedEmpty
            let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            environment?.logger.info(
                "Manual convective outlook refresh finished result=success durationMs=\(durationMs, privacy: .public) outlooks=\(dtos.count, privacy: .public)"
            )
        } catch {
            outlookRefreshStatus = .failed
            let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            environment?.logger.error(
                "Manual convective outlook refresh finished result=failure durationMs=\(durationMs, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func finishForegroundRefresh(coreResolutionAttemptID: UUID?) {
        guard activeRefreshCount > 0 else { return }
        activeRefreshCount -= 1
        finishInitialCoreResolutionStage(coreResolutionAttemptID)
        finalizeForegroundRefreshIfNeeded()
    }

    private func beginInitialCoreResolutionAttempt(
        for trigger: HomeView.RefreshTrigger,
        environment: Environment
    ) -> UUID? {
        guard trigger.supportsInitialCoreResolution else { return nil }
        let attemptID = UUID()
        let projectionKey = trigger == .sceneActive || trigger == .manual
            ? nil
            : environment.locationSession.currentContext.map(HomeProjection.projectionKey(for:))
        initialCoreResolutionAttempts[attemptID] = InitialCoreResolutionAttempt(
            projectionKey: projectionKey,
            activeStages: 1
        )
        return attemptID
    }

    private func updateInitialCoreResolutionAttempt(_ attemptID: UUID?, projectionKey: String?) {
        guard let attemptID, var attempt = initialCoreResolutionAttempts[attemptID] else { return }
        attempt.projectionKey = projectionKey
        initialCoreResolutionAttempts[attemptID] = attempt
    }

    private func retainInitialCoreResolutionStage(_ attemptID: UUID?) {
        guard let attemptID, var attempt = initialCoreResolutionAttempts[attemptID] else { return }
        attempt.activeStages += 1
        initialCoreResolutionAttempts[attemptID] = attempt
    }

    private func finishInitialCoreResolutionStage(_ attemptID: UUID?) {
        guard let attemptID, var attempt = initialCoreResolutionAttempts[attemptID] else { return }
        attempt.activeStages -= 1
        if attempt.activeStages == 0 {
            initialCoreResolutionAttempts.removeValue(forKey: attemptID)
        } else {
            initialCoreResolutionAttempts[attemptID] = attempt
        }
    }

    private func handleIngestionProgress(_ progress: HomeIngestionProgress, submissionID: UUID) {
        guard var observation = ingestionObservations[submissionID],
              observation.runID == nil || observation.runID == progress.runID else { return }

        observation.runID = progress.runID
        ingestionObservations[submissionID] = observation
        guard progress.revision > (progressByRun[progress.runID]?.revision ?? -1) else { return }
        progressByRun[progress.runID] = progress
        updateAutomaticStormSetupActivity(
            runID: progress.runID, refreshKey: progress.stormSetupRefreshKey, hasRunSnapshot: true
        )
        updateActiveIngestionScopes()
    }

    private func updateActiveIngestionScopes() {
        let scopes = progressByRun.values.reduce(into: Set<HomeIngestionProgressScope>()) { scopes, progress in
            scopes.formUnion(progress.activeScopes)
        }
        if scopes != activeIngestionScopes { activeIngestionScopes = scopes }
    }

    private func summarySections(for lanes: HomeIngestionLane) -> [SummarySection] {
        var sections: [SummarySection] = []
        if lanes.contains(.weather) {
            sections.append(contentsOf: [.conditions, .atmosphere])
        }
        if lanes.contains(.slowProducts) {
            sections.append(contentsOf: [.stormRisk, .severeRisk, .fireRisk, .outlook])
        }
        if lanes.contains(.hotAlerts) {
            sections.append(.alerts)
        }
        return sections
    }

    private func makeRequest(
        for trigger: HomeView.RefreshTrigger,
        using locationSession: any HomeLocationContextPreparing
    ) -> HomeIngestionRequest {
        let locationContext: LocationContext?
        switch trigger {
        case .sceneActive, .contextChanged:
            locationContext = locationSession.currentContext
        case .manual, .timer:
            locationContext = nil
        }
        return HomeIngestionRequest(
            trigger: trigger.ingestionTrigger,
            locationContext: locationContext
        )
    }

    private func makeFollowUpRequest(
        for trigger: HomeView.RefreshTrigger,
        resolvedContext: LocationContext?
    ) -> HomeIngestionRequest {
        HomeIngestionRequest(
            trigger: trigger.ingestionTrigger,
            locationContext: resolvedContext
        )
    }

    private func makePrimeRequest(
        for trigger: HomeView.RefreshTrigger,
        using locationSession: any HomeLocationContextPreparing
    ) -> HomeIngestionRequest {
        HomeIngestionRequest(
            trigger: .foregroundPrime,
            locationContext: trigger == .contextChanged ? locationSession.currentContext : nil
        )
    }

    private func shouldPrimeSummary(for trigger: HomeView.RefreshTrigger) -> Bool {
        switch trigger {
        case .sceneActive, .contextChanged:
            return true
        case .manual, .timer:
            return false
        }
    }

    private func scheduleFollowUpRefresh(
        _ request: HomeIngestionRequest,
        environment: Environment,
        coreResolutionAttemptID: UUID?
    ) {
        retainInitialCoreResolutionStage(coreResolutionAttemptID)
        followUpRefreshCount += 1
        environment.logger.debug(
            "Scheduling non-blocking follow-up refresh trigger=\(request.trigger.logName, privacy: .public)"
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            var outcome: RefreshOutcome = .failed
            defer {
                self.followUpRefreshCount -= 1
                self.finishInitialCoreResolutionStage(coreResolutionAttemptID)
                self.finalizeForegroundRefreshIfNeeded()
            }
            do {
                let snapshot = try await self.enqueueVisibleSnapshot(request, environment: environment)
                outcome = self.refreshOutcome(for: snapshot, environment: environment)
                environment.logger.debug(
                    "Finished non-blocking follow-up refresh trigger=\(request.trigger.logName, privacy: .public) result=\(outcome == .completed ? "success" : "incomplete", privacy: .public)"
                )
            } catch {
                environment.logger.error(
                    "Non-blocking follow-up refresh failed trigger=\(request.trigger.logName, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func finalizeForegroundRefreshIfNeeded() {
        guard activeRefreshCount == 0, followUpRefreshCount == 0 else {
            return
        }

        let deferredContextRefreshKey = self.deferredContextRefreshKey
        let deferredContextRecovery = self.deferredContextRecovery
        self.deferredContextRefreshKey = nil
        self.deferredContextRecovery = false
        guard
            lastHandledScenePhase == .active,
            let deferredContextRefreshKey,
            environment?.locationSession.currentContext?.refreshKey == deferredContextRefreshKey,
            deferredContextRecovery || deferredContextRefreshKey != lastResolvedLocationScopedRefreshKey
        else {
            return
        }

        environment?.logger.info(
            "Submitting deferred foreground refresh trigger=\(HomeRefreshTrigger.foregroundLocationChange.logName, privacy: .public)"
        )
        Task { @MainActor [weak self] in
            await self?.submit(.contextChanged, waitsForCompletion: false)
        }
    }

    private func enqueueVisibleSnapshot(
        _ request: HomeIngestionRequest,
        environment: Environment
    ) async throws -> HomeSnapshot {
        let submissionID = UUID()
        let previousResolvedRefreshKey = lastResolvedLocationScopedRefreshKey
        latestVisibleSubmissionID = submissionID
        defer {
            if latestVisibleSubmissionID == submissionID { latestVisibleSubmissionID = nil }
        }

        do {
            let snapshot = try await observeIngestion(request, environment: environment, submissionID: submissionID) {
                [weak self] publication in
                await self?.handle(publication, submissionID: submissionID)
            }
            applyFinalSnapshotIfNeeded(snapshot, submissionID: submissionID)
            return snapshot
        } catch {
            if latestVisibleSubmissionID == submissionID,
               acceptedCorePublication?.submissionID != submissionID {
                lastResolvedLocationScopedRefreshKey = previousResolvedRefreshKey
            }
            throw error
        }
    }

    private func observeIngestion(
        _ request: HomeIngestionRequest,
        environment: Environment,
        submissionID: UUID = UUID(),
        publication: HomeIngestionPublicationHandler? = nil
    ) async throws -> HomeSnapshot {
        ingestionObservations[submissionID] = IngestionObservation()
        do {
            let snapshot = try await environment.coordinator.enqueueAndWait(
                request,
                progress: { [weak self] progress in
                    await self?.handleIngestionProgress(progress, submissionID: submissionID)
                },
                publication: publication
            )
            endIngestionObservation(submissionID, cancelled: false)
            return snapshot
        } catch {
            endIngestionObservation(submissionID, cancelled: true)
            throw error
        }
    }

    private func endIngestionObservation(_ submissionID: UUID, cancelled: Bool) {
        let observation = ingestionObservations.removeValue(forKey: submissionID)
        guard let runID = observation?.runID,
              !ingestionObservations.values.contains(where: { $0.runID == runID }) else { return }
        progressByRun.removeValue(forKey: runID)
        updateActiveIngestionScopes()
        guard automaticStormSetupActivity?.id == runID else { return }
        updateAutomaticStormSetupActivity(runID: runID, refreshKey: nil)
        if cancelled, latestVisibleSubmissionID == submissionID,
           acceptedCorePublication?.runID == runID { stormSetupAttemptResult = .cancelled }
    }

    private func handle(_ publication: HomeIngestionPublication, submissionID: UUID) {
        guard var observation = ingestionObservations[submissionID],
              observation.runID == nil || observation.runID == publication.runID else { return }
        observation.runID = publication.runID
        ingestionObservations[submissionID] = observation
        switch publication.stage {
        case .stormSetupStarted(let key):
            updateAutomaticStormSetupActivity(runID: publication.runID, refreshKey: key)
        case .stormSetupFinished(let key, _):
            if acceptedCorePublication?.runID == publication.runID, acceptedCorePublication?.refreshKey == key {
                updateAutomaticStormSetupActivity(runID: publication.runID, refreshKey: nil)
            }
        default:
            break
        }

        guard latestVisibleSubmissionID == submissionID else { return }

        switch publication.stage {
        case .core(let core):
            guard acceptedCorePublication?.submissionID != submissionID else { return }
            if !core.includesOutlookSnapshot,
               core.refreshKey != environment?.locationSession.currentContext?.refreshKey { return }
            applyCore(core)
            acceptedCorePublication = AcceptedCorePublication(
                submissionID: submissionID,
                runID: publication.runID,
                refreshKey: core.refreshKey
            )
        case .coreSuppressed:
            guard acceptedCorePublication?.submissionID != submissionID else { return }
            suppressedCoreSubmissionID = submissionID
        case .stormSetupStarted(let refreshKey):
            _ = acceptsStormSetupUpdate(refreshKey, runID: publication.runID, submissionID: submissionID)
        case .stormSetupFinished(let refreshKey, let decision):
            guard acceptsStormSetupUpdate(refreshKey, runID: publication.runID, submissionID: submissionID),
                  manualStormSetupActivity == nil else { return }
            finishedStormSetupRunID = publication.runID
            recordStormSetupResult(decision.result)
            applyStormSetup(.init(snapshot: HomeSnapshot(
                refreshKey: refreshKey,
                stormSetup: decision.stormSetup,
                stormSetupCurrentResponse: decision.currentResponse
            )))
        case .enrichment(let enrichment):
            guard acceptedCorePublication == AcceptedCorePublication(
                submissionID: submissionID,
                runID: publication.runID,
                refreshKey: enrichment.refreshKey
            ) else {
                return
            }
            if finishedStormSetupRunID != publication.runID, manualStormSetupActivity == nil,
               environment?.locationSession.currentContext?.refreshKey == enrichment.refreshKey {
                applyStormSetup(enrichment)
            }
            if case .replace(let response) = enrichment.airQualityOutcome {
                airQuality = response
                airQualityRefreshKey = enrichment.refreshKey
            }
        }
    }

    private func updateAutomaticStormSetupActivity(
        runID: UUID, refreshKey: LocationContext.RefreshKey?, hasRunSnapshot: Bool = false
    ) {
        if let refreshKey {
            let matchesAcceptedCore = acceptedCorePublication?.runID == runID
                && acceptedCorePublication?.refreshKey == refreshKey
            guard environment?.locationSession.currentContext?.refreshKey == refreshKey,
                  matchesAcceptedCore || (hasRunSnapshot && automaticStormSetupActivity == nil) else { return }
            automaticStormSetupActivity = StormSetupActivity(id: runID, refreshKey: refreshKey)
        } else if automaticStormSetupActivity?.id == runID {
            automaticStormSetupActivity = nil
        }
    }

    private func acceptsStormSetupUpdate(
        _ refreshKey: LocationContext.RefreshKey,
        runID: UUID,
        submissionID: UUID
    ) -> Bool {
        guard let accepted = acceptedCorePublication,
              accepted.runID == runID, accepted.refreshKey == refreshKey,
              environment?.locationSession.currentContext?.refreshKey == refreshKey else { return false }
        // A later visible waiter can join after core/start were published. Adopt the already
        // applied core only when the coordinator proves it belongs to that same run and context.
        acceptedCorePublication = AcceptedCorePublication(
            submissionID: submissionID, runID: runID, refreshKey: refreshKey
        )
        return true
    }

    private func resetStormSetupActivity() {
        manualStormSetupActivity = nil
        automaticStormSetupActivity = nil
        finishedStormSetupRunID = nil
        stormSetupAttemptResult = nil
    }

    private func recordStormSetupResult(_ result: HomeStormSetupRefreshResult) {
        // Backoff is not a new attempt; retain the previous terminal outcome for this context.
        if result != .skipped { stormSetupAttemptResult = result }
    }

    private func applyFinalSnapshotIfNeeded(_ snapshot: HomeSnapshot, submissionID: UUID) {
        guard latestVisibleSubmissionID == submissionID else { return }
        guard acceptedCorePublication?.submissionID != submissionID else { return }
        guard suppressedCoreSubmissionID != submissionID else { return }

        applyCore(.init(snapshot: snapshot))
        recordStormSetupResult(snapshot.stormSetupRefreshResult)
        applyEnrichment(.init(snapshot: snapshot))
    }

    private func applyCore(_ core: HomeIngestionCorePublication) {
        if let accepted = core.acceptedDay1,
           environment?.locationSession.currentContext?.snapshot.hasSameObservation(as: accepted.observation) == true {
            acceptedDay1 = accepted
        }
        let locationChanged = core.hasAcceptedCoreSnapshot && core.locationSnapshot != nil
            && lastResolvedLocationScopedRefreshKey != nil
            && core.refreshKey != lastResolvedLocationScopedRefreshKey

        if core.hasAcceptedCoreSnapshot, let locationSnapshot = core.locationSnapshot {
            snap = locationSnapshot
            lastResolvedLocationScopedRefreshKey = core.refreshKey
            riskSnapshot = HomeRiskSnapshot(
                stormRisk: core.stormRisk,
                severeRisk: core.severeRisk,
                fireRisk: core.fireRisk
            )
            if core.refreshKey != stormSetupRefreshKey {
                resetStormSetupActivity()
                stormSetup = nil
                stormSetupCurrentResponse = nil
                stormSetupRefreshKey = core.refreshKey
            }
            if core.refreshKey != airQualityRefreshKey {
                airQuality = nil
                airQualityRefreshKey = core.refreshKey
            }
        }

        if core.hasAcceptedAlertSnapshot {
            commitAlertSnapshotIfChanged(
                HomeAlertSnapshot(refreshKey: core.refreshKey, mesos: core.mesos, alerts: core.alerts)
            )
        }

        guard core.includesOutlookSnapshot else {
            outlookRefreshStatus = outlooks.isEmpty ? .failed : .stale
            return
        }

        outlookSnapshot = HomeOutlookSnapshot(outlooks: core.outlooks, outlook: core.latestOutlook)
        if core.hasAcceptedOutlookSnapshot {
            outlookRefreshStatus = .success(hasContent: core.outlooks.isEmpty == false)
            hasAcceptedEmptyOutlookSnapshot = core.outlooks.isEmpty
        } else {
            outlookRefreshStatus = core.outlooks.isEmpty ? .failed : .stale
            hasAcceptedEmptyOutlookSnapshot = core.hasAcceptedOutlookCollection && core.outlooks.isEmpty
        }
        guard core.hasAcceptedCoreSnapshot else { return }

        switch core.weatherRefreshResult {
        case .success(let weather):
            summaryWeather = weather
        case .skipped, .failure:
            if locationChanged {
                summaryWeather = nil
            }
            break
        }

        performanceSignposter.emitEvent("Today Visible Commit")
    }

    private func applyEnrichment(_ enrichment: HomeIngestionEnrichmentPublication) {
        applyStormSetup(enrichment)
        if case .replace(let response) = enrichment.airQualityOutcome {
            airQuality = response
            airQualityRefreshKey = enrichment.refreshKey
        }
    }

    private func applyStormSetup(_ enrichment: HomeIngestionEnrichmentPublication) {
        guard let snapshotRefreshKey = enrichment.refreshKey else {
            stormSetup = nil
            stormSetupRefreshKey = nil
            return
        }

        guard let resolvedStormSetup = enrichment.stormSetup else {
            guard snapshotRefreshKey != stormSetupRefreshKey else {
                return
            }

            self.stormSetup = nil
            stormSetupCurrentResponse = nil
            stormSetupRefreshKey = snapshotRefreshKey
            return
        }

        self.stormSetup = resolvedStormSetup
        stormSetupCurrentResponse = enrichment.stormSetupCurrentResponse
        stormSetupRefreshKey = snapshotRefreshKey
    }

    @discardableResult
    func commitAlertSnapshotIfChanged(_ proposedSnapshot: HomeAlertSnapshot) -> Bool {
        guard alertSnapshot != proposedSnapshot else {
            return false
        }

        alertSnapshot = proposedSnapshot
        if alertSnapshotRefreshKey != proposedSnapshot.refreshKey {
            alertSnapshotRefreshKey = proposedSnapshot.refreshKey
        }
        return true
    }
}

extension HomeView {
    enum RefreshTrigger: Equatable {
        case sceneActive
        case manual
        case contextChanged
        case timer

        var ingestionTrigger: HomeRefreshTrigger {
            switch self {
            case .sceneActive:
                return .foregroundActivate
            case .manual:
                return .manualRefresh
            case .contextChanged:
                return .foregroundLocationChange
            case .timer:
                return .sessionTick
            }
        }

        var logName: String {
            switch self {
            case .sceneActive:
                return "sceneActive"
            case .manual:
                return "manual"
            case .contextChanged:
                return "contextChanged"
            case .timer:
                return "timer"
            }
        }

        var supportsInitialCoreResolution: Bool {
            switch self {
            case .sceneActive, .manual, .contextChanged:
                true
            case .timer:
                false
            }
        }
    }
}

private extension ScenePhase {
    var logName: String {
        switch self {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
}
