//
//  HomeView.swift
//  SkyAware
//
//  Created by Justin Rooks on 7/3/25.
//

import SwiftUI
import OSLog
import SwiftData
import Foundation
import StoreKit
import ArcusCore

struct HomeView: View {
    private struct ContextObservation: Equatable {
        let key: LocationContext.RefreshKey?
        let interruptionRevision: UInt64
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dependencies) private var dependencies
    @Environment(LocationSession.self) private var locationSession
    @Environment(RemoteAlertPresentationState.self) private var remoteAlertPresentationState
    @Environment(RuntimeConnectivityState.self) private var runtimeConnectivityState
    @Environment(\.requestReview) private var requestReview

    @AppStorage("stormSetupEnabled", store: UserDefaults.shared)
    private var stormSetupEnabled: Bool = false

    @AppStorage("detailedIngredientsEnabled", store: UserDefaults.shared)
    private var detailedIngredientsEnabled: Bool = false

    @AppStorage("onboardingComplete", store: UserDefaults.shared)
    private var onboardingComplete: Bool = false

    @Query(sort: [SortDescriptor(\ConvectiveOutlook.published, order: .reverse)])
    private var cachedOutlooks: [ConvectiveOutlook]
    @Query private var fireProjections: [HomeFireProjection]
    @Query private var acceptedFireSources: [SPCAcceptedFire]
    @Query private var acceptedDay1Sources: [SPCAcceptedDay1Convective]

    private let logger = Logger.appHomeRefresh
    private let locationReliabilityLogger = Logger.uiLocationReliability

    @State private var refreshPipeline: HomeRefreshPipeline
    @State private var selectedTab: HomeTab = .today
    @State private var selectedMapLayer: MapLayer = .categorical
    @State private var crossSurfaceNavigationRequest: HomeTabNavigationRequest?
    @State private var outlookNavigationState = HomeOutlookNavigationState()
    @State private var projectionRetentionTask: Task<Void, Never>?
    @State private var reviewRequestTask: Task<Void, Never>?
    @State private var showsLocationReliabilityRail: Bool = false
    @State private var locationReliabilityRailQualifyingDay: String?
    @State private var locationReliabilityRailLastEligibilityReason: LocationReliabilitySummaryRailEligibilityReason?
    @State private var showsLocationReliabilitySheet: Bool = false
    @State private var presentationExpiryTick: Date?
    @State private var fireRolloverTask: Task<Void, Never>?
    @State private var lastFireRolloverAttempt: HomeVisibleRevision.Fire.RolloverAttempt?
    @State private var fireRolloverResult: HomeFireProjectionRecord?
    @State private var fireRolloverOrigin: UUID?
    @State private var day1Evaluation: HomeVisibleRevision.Day1.Evaluation?
    private let fireReassessment: HomeVisibleRevision.Fire.ForegroundReassessment
    private var isUITestStaticMode: Bool {
        ProcessInfo.processInfo.environment["UI_TESTS_STATIC_HOME"] == "1"
    }

    private var isUITestForceReliabilityRail: Bool {
        ProcessInfo.processInfo.environment["UI_TESTS_FORCE_RELIABILITY_RAIL"] == "1"
    }

    private var isPreviewMode: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    private var currentContextRefreshKey: LocationContext.RefreshKey? {
        locationSession.currentContext?.refreshKey
    }

    private var currentProjectionKey: String? {
        locationSession.currentContext.map(HomeProjection.projectionKey(for:))
    }

    private var homeProjectionObservation: some View {
        let now = max(.now, presentationExpiryTick ?? .distantPast)
        let point = locationSession.acceptedCurrentPoint(at: now)
        let fireSource = acceptedFireSources.count == 1 ? acceptedFireSources.first : nil
        let usesRiskFixtures = isUITestStaticMode || isPreviewMode
        let acceptedLocation = usesRiskFixtures ? nil : locationSession.acceptedLocationForPresentation
        let historicalCutoff = selectedTab == .today && scenePhase == .active
            ? locationSession.historicalContextCutoff(at: now) : nil
        let isForeground = scenePhase == .active
        let expiredPoint = usesRiskFixtures ? nil : locationSession.expiredAssessmentPoint(at: now, foreground: isForeground)
        let canOfferFireRollover = !usesRiskFixtures && isForeground && selectedTab == .today
        let committedFire = fireProjections.count == 1 ? fireProjections.first?.record : nil
        let rolloverReadback = fireRolloverResult.flatMap { $0.applies(to: point, source: fireSource, at: now) ? $0 : nil }
        let exactFire = rolloverReadback ?? committedFire
        let hasExactFire = exactFire?.applies(to: point, source: fireSource, at: now) == true
        let rolloverRequest = HomeVisibleRevision.Fire.rolloverRequest(
            source: fireSource, point: point, isVisible: canOfferFireRollover, at: now,
            unfinishedOrigin: fireRolloverOrigin, hasExactFire: hasExactFire
        )
        let fire = usesRiskFixtures ? .legacy : HomeVisibleRevision.Fire.current(
            exactFire,
            point: point, source: fireSource, at: now,
            stationarySince: selectedTab == .today ? locationSession.stationaryEvidenceStart(for: point) : nil,
            historicalCutoff: historicalCutoff, completed: fireReassessment.completed,
            isForegroundResolving: isForeground && (
                point.map(fireReassessment.isResolving) == true
                    || (canOfferFireRollover && fireRolloverTask != nil)
            )
        )
        let day1Source = !usesRiskFixtures && acceptedDay1Sources.count == 1 ? acceptedDay1Sources.first : nil
        let day1Request = point.flatMap { point in
            day1Source.map { HomeVisibleRevision.Day1.Request(observation: point.withoutPlacemark, revision: $0.id) }
        }
        let canAssessDay1 = day1Source?.isEffective(at: now, newlyAcceptedSource: nil) == true
        let acceptedDay1 = refreshPipeline.acceptedDay1.flatMap { accepted in
            accepted.applicable(to: day1Source, at: now)
        }
        let priorDay1ObservationExpiry = day1Evaluation?.request.observation.timestamp
            .addingTimeInterval(LocationSession.foregroundMaximumAcceptedLocationAge)
        let day1 = usesRiskFixtures ? .regional : HomeVisibleRevision.Day1.select(
            request: day1Request, evaluation: day1Evaluation, canAssess: canAssessDay1,
            foreground: isForeground,
            stationaryEvidenceStart: now < (priorDay1ObservationExpiry ?? .distantPast)
                ? locationSession.stationaryEvidenceStart(for: point) : nil,
            coreAcceptance: acceptedDay1
        )
        let loadDay1 = isForeground && canAssessDay1 ? day1Request : nil
        let placemarkDeadline = acceptedLocation?.previousPlacemarkWhileResolving?.observedAt
            .addingTimeInterval(LocationSession.foregroundMaximumAcceptedLocationAge)
        let presentationDeadline = [locationSession.acceptedPointExpiresAt, fireSource?.expires,
                                    fire.observationExpiresAt, placemarkDeadline, day1Source?.expires,
                                    priorDay1ObservationExpiry]
            .compactMap { $0 }
            .filter { $0 > now }
            .min()
        return HomeProjectionObservation(
            projectionKey: currentProjectionKey,
            acceptedPointH3Cell: acceptedLocation?.h3Cell ?? point?.h3Cell
        ) { visibleRevision, startup in
            let presentation = Self.presentationSnapshot(
                now: now,
                visibleRevision: visibleRevision,
                startupProjection: startup,
                currentContext: locationSession.currentContext,
                pipeline: refreshPipeline,
                isUITestStaticMode: isUITestStaticMode,
                acceptedLocation: acceptedLocation,
                fire: fire, historicalCutoff: historicalCutoff, day1: day1, expiredPoint: expiredPoint
            )
            let readinessState = readinessState(presentation: presentation)
            let todayContentState = todayContentState(
                presentation: presentation,
                readinessState: readinessState
            )
            let localAlertsDisplayState = localAlertsDisplayState(
                presentation: presentation,
                todayContentState: todayContentState,
                readinessState: readinessState
            )
            let stormSetupProfileAnalysisResponse = stormSetupPreferences.effectiveDetailedIngredientsEnabled
                ? presentation.stormSetupCurrentResponse?.profileAnalysis
                : nil
            homeBody(
                presentation: presentation,
                readinessState: readinessState,
                todayContentState: todayContentState,
                localAlertsDisplayState: localAlertsDisplayState,
                stormSetupProfileAnalysisResponse: stormSetupProfileAnalysisResponse
            )
            .onChange(of: refreshPipeline.manualRefreshSuccessEvent) { _, event in
                guard event != nil else { return }
                scheduleReviewRequestIfEligible(presentation: presentation)
            }
            .onChange(of: presentation.alerts.map(\.id)) { _, _ in
                cancelPendingReviewRequest()
            }
        }
        .task(id: loadDay1) {
            guard let loadDay1, day1Evaluation?.request != loadDay1 else { return }
            let risk = await dependencies.homeProjectionStore.retainedDay1Risk(for: loadDay1.observation)
            guard !Task.isCancelled else { return }
            day1Evaluation = .init(request: loadDay1, risk: risk)
        }
        .onChange(of: rolloverRequest, initial: true) { _, request in
            if let request { offerFireRollover(request) }
        }
        .onChange(of: refreshPipeline.foregroundRefreshGeneration) { _, _ in
            if let rolloverRequest { offerFireRollover(rolloverRequest) }
        }
        .onChange(of: fireRolloverTask != nil) { _, isRunning in
            if !isRunning, let rolloverRequest { offerFireRollover(rolloverRequest) }
        }
        .onChange(of: hasExactFire) { _, hasExact in
            if hasExact { fireRolloverOrigin = nil }
        }
        .onChange(of: canOfferFireRollover) { _, canOffer in
            if !canOffer { fireRolloverTask?.cancel() }
        }
        .onDisappear { fireRolloverTask?.cancel() }
        .task(id: presentationDeadline) {
            guard let presentationDeadline else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, presentationDeadline.timeIntervalSinceNow)))
                presentationExpiryTick = presentationDeadline
            } catch { /* A new point or source replaces this deadline. */ }
        }
        .onChange(of: refreshPipeline.manualRefreshAccessibilityEvent) { _, event in
            guard let event else { return }
            AccessibilityNotification.Announcement(event.message).post()
        }
    }

    private func offerFireRollover(_ request: HomeVisibleRevision.Fire.RolloverRequest) {
        let now = Date.now
        guard fireRolloverTask == nil,
              lastFireRolloverAttempt.map({
                  $0.permits(request, at: now, cadence: HomeRefreshPipeline.foregroundRefreshCadence)
              }) ?? true else { return }
        lastFireRolloverAttempt = .init(request: request, startedAt: now)
        fireRolloverResult = nil
        let ingestion: HomeIngestionRequest = switch request {
        case .acquire:
            .init(trigger: .foregroundFireRollover)
        case .assess(_, let point):
            .init(trigger: .foregroundFireObservation, fireObservation: point)
        }
        if case .acquire(let revision) = request { fireRolloverOrigin = revision }
        let coordinator = dependencies.homeIngestionCoordinator
        let store = dependencies.homeProjectionStore
        fireRolloverTask = Task { @MainActor in
            defer { fireRolloverTask = nil }
            do {
                _ = try await coordinator.enqueueAndWait(ingestion)
                guard !Task.isCancelled, let point = locationSession.acceptedCurrentPoint(at: .now),
                      let projection = try await store.currentFireProjection(for: point),
                      !Task.isCancelled else { return }
                fireRolloverResult = projection
            } catch { /* Normal readiness falls back when the attempt ends without proof. */ }
        }
    }

    private var cachedOutlookSnapshot: ConvectiveOutlookCollectionSnapshot {
        ConvectiveOutlookCollectionSnapshot(rows: cachedOutlooks)
    }

    private var cachedOutlookDTOs: [ConvectiveOutlookDTO] {
        cachedOutlookSnapshot.outlooks
    }

    private var hasAcceptedEmptyOutlookSnapshot: Bool {
        refreshPipeline.hasAcceptedEmptyOutlookSnapshot || cachedOutlookSnapshot.isAcceptedEmpty
    }

    static func presentationSnapshot(
        now: Date,
        visibleRevision: HomeVisibleRevision?,
        startupProjection: HomeProjectionRecord?,
        currentContext: LocationContext?,
        pipeline: HomeRefreshPipeline,
        isUITestStaticMode: Bool,
        acceptedLocation: LocationSnapshot? = nil,
        fire: HomeVisibleRevision.Fire = .legacy,
        historicalCutoff: Date? = nil,
        day1: HomeVisibleRevision.Day1 = .regional,
        expiredPoint: LocationSession.ExpiredPoint? = nil
    ) -> HomePresentationSnapshot {
        let localReadiness: (day1: HomeVisibleRevision.Day1, fire: HomeVisibleRevision.Fire) = switch expiredPoint {
        case .restoring: (.pending, .resolving)
        case .unavailable: (.unavailable, .terminalUnavailable)
        case nil: (day1, fire)
        }
        // Production presents accepted revisions; avoid observing discarded static-test payloads.
        return HomePresentationSnapshot(
            visibleRevision: visibleRevision,
            newestStartupProjection: startupProjection,
            currentContext: currentContext,
            pipelineSnap: isUITestStaticMode ? pipeline.snap : nil,
            pipelineStormRisk: isUITestStaticMode ? pipeline.stormRisk : nil,
            pipelineSevereRisk: isUITestStaticMode ? pipeline.severeRisk : nil,
            pipelineFireRisk: isUITestStaticMode ? pipeline.fireRisk : nil,
            pipelineWeather: isUITestStaticMode ? pipeline.summaryWeather : nil,
            pipelineAirQuality: isUITestStaticMode ? pipeline.airQuality : nil,
            pipelineMesos: isUITestStaticMode ? pipeline.mesos : [],
            pipelineAlerts: isUITestStaticMode ? pipeline.alerts : [],
            resolvedLocationScopedRefreshKey: pipeline.lastResolvedLocationScopedRefreshKey,
            alertSnapshotRefreshKey: pipeline.alertSnapshotRefreshKey,
            pipelineStormSetup: isUITestStaticMode ? pipeline.stormSetup : nil,
            pipelineStormSetupCurrentResponse: isUITestStaticMode ? pipeline.stormSetupCurrentResponse : nil,
            stormSetupRefreshKey: isUITestStaticMode ? pipeline.stormSetupRefreshKey : nil,
            isUITestStaticMode: isUITestStaticMode,
            now: now,
            acceptedLocation: acceptedLocation,
            fire: localReadiness.fire,
            historicalCutoff: historicalCutoff,
            day1: localReadiness.day1
        )
    }

    private func scheduleReviewRequestIfEligible(presentation: HomePresentationSnapshot) {
        cancelPendingReviewRequest()

        let ledger = AppReviewRequestLedger.live()
        ledger.recordSuccessfulManualRefresh()
        guard let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              ledger.isEligible(
                appVersion: appVersion,
                onboardingComplete: onboardingComplete,
                hasActiveAlerts: !presentation.alerts.isEmpty
              ) else {
            return
        }

        reviewRequestTask = AppReviewRequestSchedule.makeTask(
            appVersion: appVersion,
            ledger: ledger,
            isStillEligible: {
                guard scenePhase == .active,
                      selectedTab == .today,
                      !refreshPipeline.isRefreshInFlight,
                      onboardingComplete,
                      refreshPipeline.alerts.isEmpty,
                      let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                      currentVersion == appVersion else {
                    return false
                }
                return ledger.isEligible(
                    appVersion: currentVersion,
                    onboardingComplete: onboardingComplete,
                    hasActiveAlerts: !refreshPipeline.alerts.isEmpty
                )
            },
            requestReview: { requestReview() }
        )
    }

    private func cancelPendingReviewRequest() {
        reviewRequestTask?.cancel()
        reviewRequestTask = nil
    }

    private var stormSetupPreferences: StormSetupPreferences {
        StormSetupPreferences(
            stormSetupEnabled: stormSetupEnabled,
            detailedIngredientsEnabled: detailedIngredientsEnabled
        )
    }

    private var displayedOutlook: ConvectiveOutlookDTO? {
        displayedOutlooks.first
    }

    private var displayedOutlooks: [ConvectiveOutlookDTO] {
        Self.preferredOutlooks(
            cachedOutlooks: cachedOutlookDTOs,
            liveOutlooks: refreshPipeline.outlooks,
            refreshStatus: refreshPipeline.outlookRefreshStatus,
            hasAcceptedEmptySnapshot: hasAcceptedEmptyOutlookSnapshot
        )
    }

    private func localAlertsDisplayState(
        presentation: HomePresentationSnapshot,
        todayContentState: TodayContentState,
        readinessState: SummaryReadinessState
    ) -> LocalAlertsDisplayState {
        LocalAlertsDisplayState.from(
            todayContentState: todayContentState,
            hasCachedProjection: presentation.projection != nil,
            isCurrentContextResolvedInPipeline: presentation.isCurrentContextCommittedAlertSnapshot || isUITestStaticMode,
            lastHotAlertsLoadAt: presentation.lastAcceptedAlertsLoadAt,
            hasActiveAlerts: !presentation.mesos.isEmpty || !presentation.alerts.isEmpty,
            didAlertRefreshFail: refreshPipeline.didManualAlertRefreshFail,
            isLocationUnavailable: readinessState == .locationUnavailable
        )
    }

    private func todayContentState(
        presentation: HomePresentationSnapshot,
        readinessState: SummaryReadinessState
    ) -> TodayContentState {
        TodayContentState.from(
            readinessState: readinessState,
            hasCachedContent: presentation.hasCachedContent,
            hasLiveContent: (presentation.projection == nil && presentation.isCurrentContextResolvedInPipeline) || (
                isUITestStaticMode && (
                    !refreshPipeline.mesos.isEmpty ||
                    !refreshPipeline.alerts.isEmpty ||
                    presentation.stormSetup != nil ||
                    ProcessInfo.processInfo.environment["UI_TESTS_STORM_SETUP_FIXTURE"] != nil
                )
            ),
            isRefreshing: refreshPipeline.isRefreshInFlight,
            isOffline: runtimeConnectivityState.isOffline,
            isInitialResolutionInFlight: refreshPipeline.isInitialCoreResolutionInFlight(
                for: currentProjectionKey
            ),
            isManualRefreshInFlight: refreshPipeline.isManualRefreshInFlight,
            didManualRefreshFail: refreshPipeline.didManualRefreshFail
        )
    }

    private func readinessState(presentation: HomePresentationSnapshot) -> SummaryReadinessState {
        if locationSession.authorizationStatus == .denied || locationSession.authorizationStatus == .restricted {
            return .locationUnavailable
        }

        return Self.readinessState(
            startupState: locationSession.startupState,
            hasContext: locationSession.currentContext != nil,
            hasResolvedLocalData: currentContextRefreshKey == refreshPipeline.lastResolvedLocationScopedRefreshKey,
            stormRisk: presentation.stormRisk,
            severeRisk: presentation.severeRisk,
            fireRisk: presentation.fireRisk,
            hasAcceptedLocation: presentation.hasAcceptedLocation
        )
    }

    init(
        initialSnap: LocationSnapshot? = nil,
        initialStormRisk: StormRiskLevel? = nil,
        initialSevereRisk: SevereWeatherThreat? = nil,
        initialFireRisk: FireRiskLevel? = nil,
        initialStormSetup: StormSetupDTO? = nil,
        initialStormSetupCurrentResponse: StormSetupCurrentResponse? = nil,
        initialStormSetupRefreshKey: LocationContext.RefreshKey? = nil,
        initialMesos: [MdDTO] = [],
        initialAlerts: [AlertDTO] = [],
        initialOutlooks: [ConvectiveOutlookDTO] = [],
        initialOutlook: ConvectiveOutlookDTO? = nil,
        initialRefreshInFlight: Bool = false,
        initialStormSetupRefreshInFlight: Bool = false,
        initialStormSetupAttemptResult: HomeStormSetupRefreshResult? = nil,
        fireReassessment: HomeVisibleRevision.Fire.ForegroundReassessment = .init()
    ) {
        self.fireReassessment = fireReassessment
        _refreshPipeline = State(
            initialValue: HomeRefreshPipeline(
                initialSnap: initialSnap,
                initialStormRisk: initialStormRisk,
                initialSevereRisk: initialSevereRisk,
                initialFireRisk: initialFireRisk,
                initialStormSetup: initialStormSetup,
                initialStormSetupCurrentResponse: initialStormSetupCurrentResponse,
                initialStormSetupRefreshKey: initialStormSetupRefreshKey,
                initialMesos: initialMesos,
                initialAlerts: initialAlerts,
                initialOutlooks: initialOutlooks,
                initialOutlook: initialOutlook,
                initialRefreshInFlight: initialRefreshInFlight,
                initialStormSetupRefreshInFlight: initialStormSetupRefreshInFlight,
                initialStormSetupAttemptResult: initialStormSetupAttemptResult
            )
        )
    }

    private var refreshEnvironment: HomeRefreshPipeline.Environment {
        HomeRefreshPipeline.Environment(
            logger: logger,
            sync: dependencies.spcSync,
            outlooks: dependencies.spcOutlook,
            coordinator: dependencies.homeIngestionCoordinator,
            locationSession: locationSession
        )
    }

    private var settingsTab: some View {
        NavigationStack {
            SettingsView()
                .background(.skyAwareBackground)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarBackground(.skyAwareBackground, for: .navigationBar)
        }
        .background(Color(.skyAwareBackground).ignoresSafeArea())
    }

    private func todayTab(
        presentation: HomePresentationSnapshot,
        readinessState: SummaryReadinessState,
        todayContentState: TodayContentState,
        localAlertsDisplayState: LocalAlertsDisplayState,
        stormSetupProfileAnalysisResponse: AnvilAnalyzeProfileResponse?
    ) -> some View {
        let resolutionState = summaryResolutionState(presentation: presentation)
        return TodayTabView(
            snap: presentation.locationSnapshot,
            locationDisplayName: presentation.locationDisplayName,
            isLocationNameUpdating: presentation.isLocationNameUpdating,
            stormSetup: presentation.stormSetup,
            stormSetupProfileAnalysisResponse: stormSetupProfileAnalysisResponse,
            stormSetupPreferences: stormSetupPreferences,
            stormRisk: presentation.stormRisk,
            severeRisk: presentation.severeRisk,
            fireRisk: presentation.fireRisk,
            previousFireRisk: presentation.previousFireRisk,
            mesos: presentation.mesos,
            alerts: presentation.alerts,
            outlook: displayedOutlook,
            outlookPresentationState: ConvectiveOutlookPresentationState.resolve(
                dtos: displayedOutlooks,
                refreshStatus: refreshPipeline.outlookRefreshStatus,
                hasAcceptedEmptySnapshot: hasAcceptedEmptyOutlookSnapshot,
                isOffline: runtimeConnectivityState.isOffline
            ),
            weather: presentation.weather,
            airQuality: presentation.airQuality,
            locationTimeZone: presentation.locationTimeZone,
            todayContentState: todayContentState,
            localAlertsDisplayState: localAlertsDisplayState,
            readinessState: readinessState,
            resolutionState: resolutionState,
            isRefreshInFlight: refreshPipeline.isRefreshInFlight,
            isStormSetupRefreshInFlight: refreshPipeline.isStormSetupRefreshInFlight
                && refreshPipeline.stormSetupActivityRefreshKey == locationSession.currentContext?.refreshKey,
            stormSetupAttemptResult: refreshPipeline.stormSetupRefreshKey == locationSession.currentContext?.refreshKey
                ? refreshPipeline.stormSetupAttemptResult : nil,
            showsOfflineToken: runtimeConnectivityState.isOffline,
            locationReliabilityRailState: showsLocationReliabilityRail
                ? SummaryView.LocationReliabilityRailState(
                    onOpen: openLocationReliabilityRail,
                    onDismiss: dismissLocationReliabilityRailForToday
                )
                : nil,
            onOpenMapLayer: openMap,
            onOpenAlerts: openAlertsTab,
            onOpenOutlooks: openOutlooksTab,
            refreshAction: {
                cancelPendingReviewRequest()
                await refreshPipeline.forceRefreshCurrentContext(
                    showsLoading: true,
                    environment: refreshEnvironment,
                    source: .today
                )
            },
            refreshStormSetupAction: {
                await refreshPipeline.refreshStormSetupManually(environment: refreshEnvironment)
            }
        )
        .modifier(SummaryIntensityModifier(
            request: SummaryIntensityRequest(
                projection: presentation.intensityProjection,
                location: presentation.locationSnapshot,
                threat: presentation.severeRisk,
                contentState: todayContentState
            ),
            refreshRevision: presentation.projection?.updatedAt,
            isRefreshing: refreshPipeline.isManualRefreshInFlight
        ))
    }

    private func alertsTab(
        presentation: HomePresentationSnapshot,
        localAlertsDisplayState: LocalAlertsDisplayState
    ) -> some View {
        NavigationStack {
            AlertView(
                mesos: presentation.mesos,
                alerts: presentation.alerts,
                localAlertsDisplayState: localAlertsDisplayState,
                focusedAlertRequest: remoteAlertPresentationState.focusRequest,
                onRefresh: {
                    logger.notice("Manual alerts refresh requested")
                    cancelPendingReviewRequest()
                    refreshPipeline.resetLocationRefreshContext()
                    await refreshPipeline.forceRefreshCurrentContext(
                        showsLoading: true,
                        environment: refreshEnvironment,
                        source: .alerts
                    )
                },
                onFocusedAlertRequestHandled: { requestID in
                    remoteAlertPresentationState.clearFocusRequest(id: requestID)
                }
            )
            .background(.skyAwareBackground)
            .navigationTitle("Active Alerts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(.skyAwareBackground, for: .navigationBar)
        }
        .background(Color(.skyAwareBackground).ignoresSafeArea())
    }

    private func mapTab(
        presentation: HomePresentationSnapshot,
        todayContentState: TodayContentState
    ) -> some View {
        MapScreenView(
            selectedLayer: $selectedMapLayer,
            isVisible: selectedTab == .map,
            foregroundRefreshGeneration: refreshPipeline.foregroundRefreshGeneration,
            navigationRequest: crossSurfaceNavigationRequest,
            onNavigationRequestHandled: { requestID in
                if crossSurfaceNavigationRequest?.id == requestID {
                    crossSurfaceNavigationRequest = nil
                }
            },
            onOpenOutlookDiscussion: openOutlookDiscussion,
            primaryAwareness: primaryAwarenessState(
                presentation: presentation,
                todayContentState: todayContentState
            )
        )
            .toolbar(.hidden, for: .navigationBar)
    }

    private func summaryResolutionState(presentation: HomePresentationSnapshot) -> SummaryResolutionState {
        var state = refreshPipeline.resolutionState
        state.localFireAssessment = presentation.localFireAssessment
        state.day1 = presentation.day1
        if scenePhase != .active || locationSession.acceptedCurrentPoint(at: .now) == nil {
            state.isDay1ProductResolving = false
            state.isFireProductResolving = false
        }
        return state
    }

    private func primaryAwarenessState(
        presentation: HomePresentationSnapshot,
        todayContentState: TodayContentState
    ) -> SummaryAwarenessPrimaryState {
        let resolutionState = summaryResolutionState(presentation: presentation)
        return SummaryAwarenessPrimaryState.resolve(
            stormRisk: presentation.stormRisk,
            severeRisk: presentation.severeRisk,
            fireRisk: presentation.fireRisk,
            alerts: presentation.alerts,
            todayContentState: todayContentState,
            isStormRiskResolving: resolutionState.isDay1Resolving(.stormRisk, offline: runtimeConnectivityState.isOffline),
            isSevereRiskResolving: resolutionState.isDay1Resolving(.severeRisk, offline: runtimeConnectivityState.isOffline),
            isFireRiskResolving: resolutionState.isFireRiskResolving,
            isOffline: runtimeConnectivityState.isOffline,
            isLocalFireAssessmentResolving: resolutionState.localFireAssessment == .pending,
            isLocalDay1AssessmentResolving: resolutionState.day1 == .pending
        )
    }

    private var outlooksTab: some View {
        NavigationStack(path: $outlookNavigationState.navigationPath) {
            ConvectiveOutlookView(
                dtos: displayedOutlooks,
                refreshStatus: refreshPipeline.outlookRefreshStatus,
                hasAcceptedEmptySnapshot: hasAcceptedEmptyOutlookSnapshot,
                isOffline: runtimeConnectivityState.isOffline,
                isVisible: selectedTab == .outlooks,
                navigationRequest: crossSurfaceNavigationRequest,
                navigationPath: $outlookNavigationState.navigationPath,
                selectedDay: $outlookNavigationState.selectedDay,
                onNavigationRequestHandled: { requestID in
                    if crossSurfaceNavigationRequest?.id == requestID {
                        crossSurfaceNavigationRequest = nil
                    }
                },
                onOpenMap: { day in openMap(day: day, layer: .categorical) },
                onRefresh: {
                    logger.notice("Manual convective outlook refresh requested")
                    await refreshPipeline.refreshOutlooksManually(environment: refreshEnvironment)
                }
            )
            .background(.skyAwareBackground)
            .navigationTitle("Convective Outlooks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(.skyAwareBackground, for: .navigationBar)
        }
        .background(Color(.skyAwareBackground).ignoresSafeArea())
    }

    var body: some View {
        homeProjectionObservation
    }

    @ViewBuilder
    private func homeBody(
        presentation: HomePresentationSnapshot,
        readinessState: SummaryReadinessState,
        todayContentState: TodayContentState,
        localAlertsDisplayState: LocalAlertsDisplayState,
        stormSetupProfileAnalysisResponse: AnvilAnalyzeProfileResponse?
    ) -> some View {
        ZStack {
            Color(.skyAwareBackground).ignoresSafeArea()

            TabView(selection: $selectedTab) {
                Tab("Today", systemImage: "clock.arrow.trianglehead.clockwise.rotate.90.path.dotted", value: .today) {
                    todayTab(
                        presentation: presentation,
                        readinessState: readinessState,
                        todayContentState: todayContentState,
                        localAlertsDisplayState: localAlertsDisplayState,
                        stormSetupProfileAnalysisResponse: stormSetupProfileAnalysisResponse
                    )
                }

                Tab("Alerts", systemImage: "exclamationmark.triangle", value: .alerts) {
                    alertsTab(presentation: presentation, localAlertsDisplayState: localAlertsDisplayState)
                }
                .badge(presentation.mesos.count + presentation.alerts.count)

                Tab("Map", systemImage: "map", value: .map) {
                    mapTab(presentation: presentation, todayContentState: todayContentState)
                }

                Tab("Outlooks", systemImage: "list.clipboard.fill", value: .outlooks) {
                    outlooksTab
                }

                Tab("Settings", systemImage: "gearshape", value: .settings) {
                    settingsTab
                }
            }
            .background(Color(.skyAwareBackground).ignoresSafeArea())
            .toolbarBackground(.visible, for: .tabBar)
            .toolbarBackground(.skyAwareBackground, for: .tabBar)
            .ignoresSafeArea(edges: .bottom)
            .onChange(of: selectedTab) { oldTab, newTab in
                cancelPendingReviewRequest()
                outlookNavigationState.tabSelectionChanged(
                    from: oldTab,
                    to: newTab
                )
            }
        }
        .tint(.skyAwareAccent)
        .task {
            if isPreviewMode { return }
            if isUITestStaticMode { return }
            refreshPipeline.updateEnvironment(refreshEnvironment)
            await refreshPipeline.handleScenePhaseChange(scenePhase, environment: refreshEnvironment)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                cancelPendingReviewRequest()
            }
            guard isUITestStaticMode == false else { return }
            Task {
                await refreshPipeline.handleScenePhaseChange(newPhase, environment: refreshEnvironment)
            }
        }
        .onChange(of: ContextObservation(
            key: currentContextRefreshKey,
            interruptionRevision: locationSession.contextInterruptionRevision
        ), initial: true) { _, observation in
            let newKey = observation.key
            projectionRetentionTask?.cancel()
            projectionRetentionTask = nil
            if isUITestStaticMode == false,
               let currentContext = locationSession.currentContext,
               currentContext.refreshKey == newKey {
                projectionRetentionTask = Task(priority: .utility) {
                    do {
                        try await Self.retainProjectionIfContextResolved(
                            currentContext,
                            for: newKey,
                            using: dependencies.homeProjectionStore
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        logger.error(
                            "Home projection retention cleanup failed: \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
            }
            guard isUITestStaticMode == false else { return }
            Task {
                await refreshPipeline.handleContextRefreshKeyChange(
                    newKey,
                    scenePhase: scenePhase,
                    environment: refreshEnvironment,
                    interruptionRevision: observation.interruptionRevision
                )
            }
        }
        .onDisappear {
            projectionRetentionTask?.cancel()
            cancelPendingReviewRequest()
        }
        .onChange(of: stormSetupEnabled) { oldValue, newValue in
            scheduleStormSetupSettingsRefreshIfNeeded(
                previousPreferences: .init(
                    stormSetupEnabled: oldValue,
                    detailedIngredientsEnabled: detailedIngredientsEnabled
                ),
                currentPreferences: .init(
                    stormSetupEnabled: newValue,
                    detailedIngredientsEnabled: detailedIngredientsEnabled
                )
            )
        }
        .onChange(of: detailedIngredientsEnabled) { oldValue, newValue in
            scheduleStormSetupSettingsRefreshIfNeeded(
                previousPreferences: .init(
                    stormSetupEnabled: stormSetupEnabled,
                    detailedIngredientsEnabled: oldValue
                ),
                currentPreferences: .init(
                    stormSetupEnabled: stormSetupEnabled,
                    detailedIngredientsEnabled: newValue
                )
            )
        }
        .onChange(of: remoteAlertPresentationState.focusRequest?.id) { _, newValue in
            guard newValue != nil else { return }
            selectedTab = .alerts
        }
        .onChange(of: locationSession.reliabilityState) { _, _ in
            refreshLocationReliabilityRail(presentation: presentation)
        }
        .onChange(of: presentation.stormRisk) { _, _ in
            refreshLocationReliabilityRail(presentation: presentation)
        }
        .onChange(of: presentation.severeRisk) { _, _ in
            refreshLocationReliabilityRail(presentation: presentation)
        }
        .task {
            refreshLocationReliabilityRail(presentation: presentation)
        }
        .sheet(isPresented: $showsLocationReliabilitySheet) {
            LocationReliabilitySummaryExplanationSheet(
                reliability: locationSession.reliabilityState,
                onEnableAlways: enableAlwaysFromReliabilitySheet,
                onNotNow: dismissLocationReliabilitySheetForToday
            )
        }
        .onOpenURL { url in
            guard let tab = Self.tabSelection(forIncomingURL: url) else {
                return
            }

            selectedTab = tab
        }
    }

    private func scheduleStormSetupSettingsRefreshIfNeeded(
        previousPreferences: StormSetupPreferences,
        currentPreferences: StormSetupPreferences
    ) {
        guard Self.shouldScheduleStormSetupSettingsRefresh(
            previousPreferences: previousPreferences,
            currentPreferences: currentPreferences,
            hasCurrentLocationContext: locationSession.currentContext != nil,
            isPreviewMode: isPreviewMode,
            isUITestStaticMode: isUITestStaticMode
        ) else {
            return
        }

        refreshPipeline.updateEnvironment(refreshEnvironment)
        Task {
            await refreshPipeline.enqueueRefresh(.timer, environment: refreshEnvironment)
        }
    }
}

struct HomeProjectionObservation: View {
    struct Snapshot: Equatable {
        let current: HomeProjectionRecord?
        let latestObserved: HomeProjectionRecord?
    }

    @Query private var projections: [HomeProjection]
    @State private var acceptedRevision: HomeVisibleRevision?

    private let projectionKey: String?
    private let acceptedPointH3Cell: Int64?
    private let content: (HomeVisibleRevision?, HomeProjectionRecord?) -> AnyView

    init<Content: View>(
        projectionKey: String?,
        acceptedPointH3Cell: Int64? = nil,
        @ViewBuilder content: @escaping (HomeVisibleRevision?, HomeProjectionRecord?) -> Content
    ) {
        self.projectionKey = projectionKey
        self.acceptedPointH3Cell = acceptedPointH3Cell
        self.content = { revision, startup in
            AnyView(content(revision, startup))
        }
        _projections = Query(HomeProjection.orderedProjectionsDescriptor())
    }

    static func snapshot(in projections: [HomeProjection], projectionKey: String?) -> Snapshot {
        Snapshot(
            current: projectionKey == nil
                ? nil
                : Self.newestDisplayReadyProjection(in: projections.filter { $0.projectionKey == projectionKey }),
            latestObserved: Self.newestDisplayReadyProjection(in: projections)
        )
    }

    static func newestDisplayReadyProjection(in projections: [HomeProjection]) -> HomeProjectionRecord? {
        HomeProjectionRecord.newestDisplayReady(in: projections.map(\.record))
    }

    private func visibleRevision(for snapshot: Snapshot) -> HomeVisibleRevision? {
        HomeVisibleRevision.derive(
            previous: acceptedRevision,
            observed: projectionKey == nil ? snapshot.latestObserved : snapshot.current,
            projectionKey: projectionKey ?? snapshot.latestObserved?.projectionKey,
            allowsAlertOnlyPresentation: projectionKey != nil,
            acceptedPointH3Cell: acceptedPointH3Cell
        )
    }

    var body: some View {
        // Conversion decodes persisted enrichment; share one sample across rendering and observation.
        let snapshot = Self.snapshot(in: projections, projectionKey: projectionKey)
        content(visibleRevision(for: snapshot), snapshot.latestObserved)
            .onChange(of: snapshot, initial: true) { _, _ in
                acceptedRevision = visibleRevision(for: snapshot)
            }
            .onChange(of: projectionKey) { _, _ in
                acceptedRevision = visibleRevision(for: snapshot)
            }
    }

}

extension HomeView {
    private func openMap(_ layer: MapLayer) {
        selectedMapLayer = layer
        selectedTab = .map
    }

    private func openMap(day: SPCForecastDay, layer: MapLayer) {
        selectedMapLayer = layer
        crossSurfaceNavigationRequest = HomeTabNavigationRequest(destination: .map(day: day, layer: layer))
        selectedTab = .map
    }

    private func openOutlookDiscussion(_ request: HomeTabNavigationRequest) {
        outlookNavigationState.prepareExplicitOutlooksEntry(request)
        crossSurfaceNavigationRequest = request
        selectedTab = .outlooks
    }

    private func openAlertsTab() {
        selectedTab = .alerts
    }

    private func openOutlooksTab() {
        selectedTab = .outlooks
    }

    enum HomeTab: Hashable {
        case today
        case alerts
        case map
        case outlooks
        case settings
    }

    static func retainProjectionIfContextResolved(
        _ context: LocationContext?,
        for refreshKey: LocationContext.RefreshKey?,
        using store: HomeProjectionStore,
        now: Date = .now
    ) async throws {
        guard let context, context.refreshKey == refreshKey else { return }
        try await store.retainRecentProjections(forActiveContext: context, now: now)
        await Task.yield()
        try Task.checkCancellation()
        try await store.retainRecentProjections(forActiveContext: context, now: now)
    }

    static func tabSelection(forIncomingURL url: URL) -> HomeTab? {
        guard let destination = WidgetRouteURL.destination(from: url) else {
            return nil
        }

        switch destination {
        case .summary:
            return .today
        }
    }

    private func refreshLocationReliabilityRail(presentation: HomePresentationSnapshot) {
        if isUITestForceReliabilityRail {
            let qualifyingDay = LocationReliabilitySummaryRailEligibility.localDayString(
                for: .now,
                timeZone: .autoupdatingCurrent
            )
            if showsLocationReliabilityRail == false {
                locationReliabilityLogger.debug("Forcing location reliability rail visible for UI test coverage")
            }
            showsLocationReliabilityRail = true
            locationReliabilityRailQualifyingDay = qualifyingDay
            locationReliabilityRailLastEligibilityReason = .eligible
            return
        }

        let now = Date.now
        let timeZone = TimeZone.autoupdatingCurrent
        let reliability = locationSession.reliabilityState
        let ledger = LocationReliabilityAskLedger.live()
        let decision = LocationReliabilitySummaryRailEligibility.decision(
            reliability: reliability,
            stormRisk: presentation.stormRisk,
            severeRisk: presentation.severeRisk,
            ledger: ledger.snapshot(),
            now: now,
            timeZone: timeZone
        )

        guard decision.isEligible else {
            if locationReliabilityRailLastEligibilityReason != decision.reason {
                locationReliabilityLogger.debug(
                    "Location reliability rail not shown reason=\(decision.reason.logName, privacy: .public)"
                )
                locationReliabilityRailLastEligibilityReason = decision.reason
            }
            showsLocationReliabilityRail = false
            locationReliabilityRailQualifyingDay = nil
            return
        }

        let qualifyingDay = LocationReliabilitySummaryRailEligibility.localDayString(for: now, timeZone: timeZone)
        let shouldRecordImpression = locationReliabilityRailQualifyingDay != qualifyingDay

        if showsLocationReliabilityRail == false {
            let snapshot = ledger.snapshot()
            locationReliabilityLogger.notice(
                "Showing location reliability rail qualifyingDay=\(qualifyingDay, privacy: .public) authorization=\(reliability.authorization.logName, privacy: .public) accuracy=\(reliability.accuracy.logName, privacy: .public) stormRisk=\(String(describing: presentation.stormRisk), privacy: .public) severeRisk=\(String(describing: presentation.severeRisk), privacy: .public) askCount=\(snapshot.askCount, privacy: .public)"
            )
        }

        showsLocationReliabilityRail = true
        locationReliabilityRailQualifyingDay = qualifyingDay
        locationReliabilityRailLastEligibilityReason = .eligible

        if shouldRecordImpression {
            ledger.recordCountedRailImpression(at: now, qualifyingDay: qualifyingDay)
            let updatedSnapshot = ledger.snapshot()
            locationReliabilityLogger.info(
                "Counted location reliability rail impression qualifyingDay=\(qualifyingDay, privacy: .public) askCount=\(updatedSnapshot.askCount, privacy: .public)"
            )
        }
    }

    private func dismissLocationReliabilityRailForToday() {
        let now = Date.now
        let timeZone = TimeZone.autoupdatingCurrent
        let qualifyingDay = LocationReliabilitySummaryRailEligibility.localDayString(for: now, timeZone: timeZone)
        let ledger = LocationReliabilityAskLedger.live()
        ledger.recordSameDaySuppression(qualifyingDay: qualifyingDay)
        locationReliabilityLogger.notice("Dismissed location reliability rail for qualifyingDay=\(qualifyingDay, privacy: .public)")
        showsLocationReliabilityRail = false
        locationReliabilityRailQualifyingDay = nil
    }

    private func openLocationReliabilityRail() {
        recordLocationReliabilitySameDaySuppression()
        locationReliabilityLogger.notice("Opened location reliability explanation sheet from the summary rail")
        showsLocationReliabilitySheet = true
        showsLocationReliabilityRail = false
        locationReliabilityRailQualifyingDay = nil
    }

    private func dismissLocationReliabilitySheetForToday() {
        recordLocationReliabilitySameDaySuppression()
        locationReliabilityLogger.info("Deferred the location reliability explanation sheet for today")
        showsLocationReliabilitySheet = false
    }

    private func enableAlwaysFromReliabilitySheet() {
        recordLocationReliabilitySameDaySuppression()
        locationSession.openSettings()
        locationReliabilityLogger.notice("Opened system Settings from the location reliability sheet")
        showsLocationReliabilitySheet = false
    }

    private func recordLocationReliabilitySameDaySuppression(now: Date = .now, timeZone: TimeZone = .autoupdatingCurrent) {
        let qualifyingDay = LocationReliabilitySummaryRailEligibility.localDayString(for: now, timeZone: timeZone)
        LocationReliabilityAskLedger.live().recordSameDaySuppression(qualifyingDay: qualifyingDay)
    }

}

struct HomeTabNavigationRequest: Identifiable, Equatable {
    enum Destination: Equatable {
        case map(day: SPCForecastDay, layer: MapLayer)
        case outlooks(day: SPCForecastDay, opensLatestDiscussion: Bool)
    }

    let id = UUID()
    let destination: Destination
}

struct HomeOutlookNavigationState {
    var selectedDay: SPCForecastDay = .day1
    var navigationPath: [ConvectiveOutlookDTO] = []
    private(set) var pendingExplicitEntryRequestID: UUID?

    mutating func prepareExplicitOutlooksEntry(_ request: HomeTabNavigationRequest) {
        guard case let .outlooks(day, _) = request.destination else { return }
        pendingExplicitEntryRequestID = request.id
        selectedDay = day
        navigationPath = []
    }

    mutating func tabSelectionChanged(
        from oldTab: HomeView.HomeTab,
        to newTab: HomeView.HomeTab
    ) {
        guard oldTab != newTab else { return }

        if oldTab == .outlooks, newTab != .outlooks {
            navigationPath = []
            return
        }

        guard newTab == .outlooks else { return }
        if pendingExplicitEntryRequestID != nil {
            pendingExplicitEntryRequestID = nil
            return
        }
        selectedDay = .day1
        navigationPath = []
    }
}

struct HomeTabNavigationRequestGate {
    private(set) var handledRequestID: UUID? = nil
    private(set) var pendingRequestID: UUID? = nil

    mutating func markPending(_ requestID: UUID) {
        guard handledRequestID != requestID else { return }
        pendingRequestID = requestID
    }

    mutating func claim(_ requestID: UUID) -> Bool {
        guard handledRequestID != requestID else { return false }
        handledRequestID = requestID
        if pendingRequestID == requestID {
            pendingRequestID = nil
        }
        return true
    }

    mutating func cancelPending(_ requestID: UUID) -> Bool {
        guard pendingRequestID == requestID else { return false }
        pendingRequestID = nil
        handledRequestID = requestID
        return true
    }
}
