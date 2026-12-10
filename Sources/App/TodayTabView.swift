import ArcusCore
import Foundation
import SwiftUI

struct TodayTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(LocationSession.self) private var locationSession: LocationSession?
    @State private var visibleWeatherState = TodayVisibleWeatherState()
    @State private var selectedSummaryAlert: AlertDTO?
    @State private var selectedSummaryAlertDetent: PresentationDetent = .medium

    let snap: LocationSnapshot?
    var locationDisplayName: String? = nil
    var isLocationNameUpdating = false
    let stormSetup: StormSetupDTO?
    let stormSetupProfileAnalysisResponse: AnvilAnalyzeProfileResponse?
    let stormSetupPreferences: StormSetupPreferences
    let stormRisk: StormRiskLevel?
    let severeRisk: SevereWeatherThreat?
    let fireRisk: FireRiskLevel?
    var previousFireRisk: FireRiskLevel? = nil
    let mesos: [MdDTO]
    let alerts: [AlertDTO]
    let outlook: ConvectiveOutlookDTO?
    let outlookPresentationState: ConvectiveOutlookPresentationState
    let weather: SummaryWeather?
    let airQuality: AirQualityCurrentResponse?
    let locationTimeZone: TimeZone
    let todayContentState: TodayContentState
    let localAlertsDisplayState: LocalAlertsDisplayState
    let readinessState: SummaryReadinessState
    let resolutionState: SummaryResolutionState
    let isRefreshInFlight: Bool
    let isStormSetupRefreshInFlight: Bool
    var stormSetupAttemptResult: HomeStormSetupRefreshResult? = nil
    let showsOfflineToken: Bool
    let locationReliabilityRailState: SummaryView.LocationReliabilityRailState?
    let onOpenMapLayer: (MapLayer) -> Void
    let onOpenAlerts: () -> Void
    let onOpenOutlooks: () -> Void
    let refreshAction: () async -> Void
    let refreshStormSetupAction: () async -> Void

    private var locationUnavailableState: SummaryLocationUnavailableState {
        locationSession.map { SummaryLocationUnavailableState(reliability: $0.reliabilityState) } ?? .fixUnavailable
    }

    private func recoverLocation() async {
        switch locationUnavailableState {
        case .permissionNotRequested:
            locationSession?.requestInteractiveAuthorization()
        case .permissionDenied, .preciseLocationRequired:
            locationSession?.openSettings()
        case .fixUnavailable:
            await refreshAction()
        }
    }

    private var weatherLocationIdentity: SummaryWeatherLocationIdentity? {
        SummaryWeatherLocationIdentity(snapshot: snap)
    }

    private var visibleWeather: SummaryWeather? {
        TodayVisibleWeatherState.resolve(
            liveWeather: weather,
            displayedWeather: visibleWeatherState.weather,
            isRefreshing: isRefreshInFlight,
            displayedWeatherLocationIdentity: visibleWeatherState.locationIdentity,
            weatherLocationIdentity: weatherLocationIdentity
        ).weather
    }

    private var visibleWeatherTaskState: TodayVisibleWeatherStateTaskState {
        TodayVisibleWeatherStateTaskState(
            liveWeather: weather,
            isRefreshing: isRefreshInFlight,
            weatherLocationIdentity: weatherLocationIdentity
        )
    }

    private var showsResolvingSurface: Bool {
#if DEBUG
        todayContentState.showsResolvingSurface || TodayResolvingPreviewOverride.isEnabled(
            environment: ProcessInfo.processInfo.environment
        )
#else
        todayContentState.showsResolvingSurface
#endif
    }

    var body: some View {
        let canvas = TodaySurfaceStyle.canvas(for: colorScheme)
        NavigationStack {
            if showsResolvingSurface {
                LoadingView()
                    .toolbar(.hidden, for: .navigationBar)
                    .accessibilityIdentifier("today-no-cache-resolving")
                    .background(canvas)
            } else {
                ScrollView {
                    SummaryView(
                        snap: snap,
                        locationDisplayName: locationDisplayName,
                        isLocationNameUpdating: isLocationNameUpdating,
                        stormSetup: stormSetup,
                        stormSetupProfileAnalysisResponse: stormSetupProfileAnalysisResponse,
                        stormSetupPreferences: stormSetupPreferences,
                        stormRisk: stormRisk,
                        severeRisk: severeRisk,
                        fireRisk: fireRisk,
                        previousFireRisk: previousFireRisk,
                        mesos: mesos,
                        alerts: alerts,
                        outlook: outlook,
                        outlookPresentationState: outlookPresentationState,
                        weather: visibleWeather,
                        airQuality: airQuality,
                        locationTimeZone: locationTimeZone,
                        todayContentState: todayContentState,
                        localAlertsDisplayState: localAlertsDisplayState,
                        readinessState: readinessState,
                        resolutionState: resolutionState,
                        isRefreshInFlight: isRefreshInFlight,
                        isStormSetupRefreshInFlight: isStormSetupRefreshInFlight,
                        stormSetupAttemptResult: stormSetupAttemptResult,
                        showsOfflineToken: showsOfflineToken,
                        locationReliabilityRailState: locationReliabilityRailState,
                        onOpenMapLayer: onOpenMapLayer,
                        onOpenAlerts: onOpenAlerts,
                        onOpenOutlooks: onOpenOutlooks,
                        onSelectAlert: { alert in
                            selectedSummaryAlertDetent = .medium
                            selectedSummaryAlert = alert
                        },
                        onRefreshStormSetup: refreshStormSetupAction,
                        locationUnavailableState: locationUnavailableState,
                        onRecoverLocation: recoverLocation
                    )
                        .toolbar(.hidden, for: .navigationBar)
                        .background(canvas)
                }
                .accessibilityIdentifier("summary-scroll")
                .background(canvas.ignoresSafeArea())
                .refreshable {
                    await refreshAction()
                }
            }
        }
        .background(canvas.ignoresSafeArea())
        .modifier(TodayWinterImpactsScope())
        .sheet(item: $selectedSummaryAlert) { alert in
            NavigationStack {
                GeometryReader { geometry in
                    let isExpanded = selectedSummaryAlertDetent == .large
                    ScrollView {
                        ReconciledAlertDetailView(alert: alert, layout: .sheet, isExpanded: isExpanded)
                            .padding(.top, 8)
                            .padding(.horizontal, 6)
                            .frame(
                                maxWidth: .infinity,
                                minHeight: geometry.size.height,
                                maxHeight: isExpanded ? nil : geometry.size.height,
                                alignment: .top
                            )
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .background(.skyAwareBackground)
                }
                .navigationBarTitleDisplayMode(.inline)
            }
            .accessibilityIdentifier("summary-watch-detail-sheet")
            .presentationDetents([.medium, .large], selection: $selectedSummaryAlertDetent)
            .presentationDragIndicator(.visible)
        }
        .task(id: visibleWeatherTaskState) {
            visibleWeatherState = TodayVisibleWeatherState.resolve(
                liveWeather: weather,
                displayedWeather: visibleWeatherState.weather,
                isRefreshing: isRefreshInFlight,
                displayedWeatherLocationIdentity: visibleWeatherState.locationIdentity,
                weatherLocationIdentity: weatherLocationIdentity
            )
        }
    }
}

#if DEBUG
enum TodayResolvingPreviewOverride {
    static func isEnabled(environment: [String: String]) -> Bool {
        environment["SKYAWARE_DEBUG_SHOW_NO_CACHE_RESOLVING"] == "1"
    }
}
#endif

private struct TodayVisibleWeatherStateTaskState: Equatable {
    let liveWeather: SummaryWeather?
    let isRefreshing: Bool
    let weatherLocationIdentity: SummaryWeatherLocationIdentity?
}
