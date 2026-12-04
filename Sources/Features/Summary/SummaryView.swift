//
//  SummaryView.swift
//  SkyAware
//
//  Created by Justin Rooks on 7/9/25.
//

import Foundation
import OSLog
import SwiftUI
import ArcusCore

enum SummaryReadinessState: Equatable {
    case loadingLocation
    case resolvingLocalContext
    case loadingLocalData
    case ready
    case locationUnavailable

    var statusText: String {
        switch self {
        case .loadingLocation:
            "Finding your location…"
        case .resolvingLocalContext:
            "Getting your area ready…"
        case .loadingLocalData:
            "Bringing in your conditions…"
        case .ready:
            "Ready"
        case .locationUnavailable:
            "Location not available"
        }
    }
}

enum SummaryContentPresentationState: Equatable {
    case current
    case stale
    case resolving
    case unavailable
    case confirmedEmpty

    static func from(
        isOffline: Bool,
        hasContent: Bool,
        isResolving: Bool,
        isConfirmedEmpty: Bool = false
    ) -> SummaryContentPresentationState {
        if hasContent {
            return isOffline ? .stale : .current
        }

        if isResolving && isOffline == false {
            return .resolving
        }

        if isConfirmedEmpty {
            return .confirmedEmpty
        }

        return .unavailable
    }

    var badgeText: String? {
        switch self {
        case .current, .confirmedEmpty, .resolving:
            return nil
        case .stale:
            return "Offline"
        case .unavailable:
            return "Unavailable"
        }
    }

    var badgeSymbolName: String {
        switch self {
        case .stale:
            return "wifi.slash"
        case .unavailable:
            return "exclamationmark.circle"
        case .current, .resolving, .confirmedEmpty:
            return "circle.fill"
        }
    }

    var accessibilityLabel: String? {
        switch self {
        case .stale:
            return "Offline. Showing saved local data."
        case .unavailable:
            return "Unavailable. No saved local data."
        case .current, .resolving, .confirmedEmpty:
            return nil
        }
    }
}

struct SummaryAvailabilityBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    let state: SummaryContentPresentationState

    var body: some View {
        if let badgeText = state.badgeText {
            Label(badgeText, systemImage: state.badgeSymbolName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                )
                .accessibilityLabel(state.accessibilityLabel ?? badgeText)
        }
    }
}

struct SummaryView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private static let performanceSignposter = OSSignposter(logger: Logger.appHomeRefresh)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    struct LocationReliabilityRailState {
        let onOpen: () -> Void
        let onDismiss: () -> Void
    }

    let snap: LocationSnapshot?
    let locationDisplayName: String?
    let stormSetup: StormSetupDTO?
    let stormSetupProfileAnalysisResponse: AnvilAnalyzeProfileResponse?
    let stormSetupPreferences: StormSetupPreferences
    let stormRisk: StormRiskLevel?
    let severeRisk: SevereWeatherThreat?
    let fireRisk: FireRiskLevel?
    let previousFireRisk: FireRiskLevel?
    let mesos: [MdDTO]
    let alerts: [AlertDTO]
    let outlook: ConvectiveOutlookDTO?
    let outlookPresentationState: ConvectiveOutlookPresentationState
    let weather: SummaryWeather?
    let airQuality: AirQualityCurrentResponse?
    let locationTimeZone: TimeZone
    let todayContentState: TodayContentState
    @State private var hasRenderedTodayContent = false
    let localAlertsDisplayState: LocalAlertsDisplayState
    let readinessState: SummaryReadinessState
    let resolutionState: SummaryResolutionState
    let isRefreshInFlight: Bool
    let stormSetupAttemptResult: HomeStormSetupRefreshResult?
    let isStormSetupRefreshInFlight: Bool
    let showsOfflineToken: Bool
    let locationReliabilityRailState: LocationReliabilityRailState?
    let onOpenMapLayer: (MapLayer) -> Void
    let onOpenAlerts: () -> Void
    let onOpenOutlooks: () -> Void
    let onSelectAlert: ((AlertDTO) -> Void)?
    let onRefreshStormSetup: () async -> Void
    let locationUnavailableState: SummaryLocationUnavailableState
    let onRecoverLocation: () async -> Void

#if DEBUG
    @AppStorage("stormSetupForceDisplay", store: UserDefaults.shared)
    private var stormSetupForceDisplay: Bool = false
#endif

    init(
        snap: LocationSnapshot? = nil,
        locationDisplayName: String? = nil,
        stormSetup: StormSetupDTO? = nil,
        stormSetupProfileAnalysisResponse: AnvilAnalyzeProfileResponse? = nil,
        stormSetupPreferences: StormSetupPreferences = StormSetupPreferences(),
        stormRisk: StormRiskLevel? = nil,
        severeRisk: SevereWeatherThreat? = nil,
        fireRisk: FireRiskLevel? = nil,
        previousFireRisk: FireRiskLevel? = nil,
        mesos: [MdDTO] = [],
        alerts: [AlertDTO] = [],
        outlook: ConvectiveOutlookDTO? = nil,
        outlookPresentationState: ConvectiveOutlookPresentationState = .loading,
        weather: SummaryWeather? = nil,
        airQuality: AirQualityCurrentResponse? = nil,
        locationTimeZone: TimeZone = .autoupdatingCurrent,
        todayContentState: TodayContentState,
        localAlertsDisplayState: LocalAlertsDisplayState,
        readinessState: SummaryReadinessState,
        resolutionState: SummaryResolutionState,
        isRefreshInFlight: Bool = false,
        isStormSetupRefreshInFlight: Bool = false,
        stormSetupAttemptResult: HomeStormSetupRefreshResult? = nil,
        showsOfflineToken: Bool,
        locationReliabilityRailState: LocationReliabilityRailState? = nil,
        onOpenMapLayer: @escaping (MapLayer) -> Void,
        onOpenAlerts: @escaping () -> Void,
        onOpenOutlooks: @escaping () -> Void,
        onSelectAlert: ((AlertDTO) -> Void)? = nil,
        onRefreshStormSetup: @escaping () async -> Void = {},
        locationUnavailableState: SummaryLocationUnavailableState = .fixUnavailable,
        onRecoverLocation: @escaping () async -> Void = {}
    ) {
        self.snap = snap
        self.locationDisplayName = locationDisplayName
        self.stormSetup = stormSetup
        self.stormSetupProfileAnalysisResponse = stormSetupProfileAnalysisResponse
        self.stormSetupPreferences = stormSetupPreferences
        self.stormRisk = stormRisk
        self.severeRisk = severeRisk
        self.fireRisk = fireRisk
        self.previousFireRisk = previousFireRisk
        self.mesos = mesos
        self.alerts = alerts
        self.outlook = outlook
        self.outlookPresentationState = outlookPresentationState
        self.weather = weather
        self.airQuality = airQuality
        self.locationTimeZone = locationTimeZone
        self.todayContentState = todayContentState
        self.localAlertsDisplayState = localAlertsDisplayState
        self.readinessState = readinessState
        self.resolutionState = resolutionState
        self.isRefreshInFlight = isRefreshInFlight
        self.isStormSetupRefreshInFlight = isStormSetupRefreshInFlight
        self.stormSetupAttemptResult = stormSetupAttemptResult
        self.showsOfflineToken = showsOfflineToken
        self.locationReliabilityRailState = locationReliabilityRailState
        self.onOpenMapLayer = onOpenMapLayer
        self.onOpenAlerts = onOpenAlerts
        self.onOpenOutlooks = onOpenOutlooks
        self.onSelectAlert = onSelectAlert
        self.onRefreshStormSetup = onRefreshStormSetup
        self.locationUnavailableState = locationUnavailableState
        self.onRecoverLocation = onRecoverLocation
    }

    private var isWeatherLoading: Bool {
        weather == nil
    }

    private var statusText: String {
        Self.locationStatusText(snapshot: snap, readinessState: readinessState, displayName: locationDisplayName)
    }

    static func locationStatusText(
        snapshot: LocationSnapshot?,
        readinessState: SummaryReadinessState,
        displayName: String? = nil
    ) -> String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        if let placemark = snapshot?.placemarkSummary?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           placemark.isEmpty == false {
            return placemark
        }

        if readinessState == .locationUnavailable { return "Location not available" }
        if snapshot != nil { return "Current location" }
        return readinessState == .ready ? "Location not available" : readinessState.statusText
    }

    private var isLocationUnavailable: Bool {
        readinessState == .locationUnavailable
    }

    enum StormSetupSlotState: Equatable {
        case hidden
        case status(StormSetupSummaryState)
        case visible(StormSetupDetailPresentation)

        var sectionSlot: SummaryStormSetupSlot {
            switch self {
            case .hidden:
                .hidden
            case .status:
                .status
            case .visible(_):
                SummaryStormSetupSlot.visible
            }
        }
    }

    private var hasActiveAlerts: Bool {
        !mesos.isEmpty || !alerts.isEmpty
    }

    private var localAlertsPresentationState: LocalAlertsPresentationState {
        localAlertsDisplayState.presentationState
    }

    @ViewBuilder
    private func riskSnapshotContent(winter: TodayWinterImpactsDisplay?) -> some View {
        VStack(spacing: 12) {
            PrimaryAwarenessPanel(
                stormRisk: stormRisk,
                severeRisk: severeRisk,
                fireRisk: fireRisk,
                alerts: alerts,
                todayContentState: todayContentState,
                resolutionState: resolutionState,
                showsOfflineToken: showsOfflineToken,
                onOpenMapLayer: onOpenMapLayer,
                onOpenAlerts: onOpenAlerts,
                winter: winter,
                previousFireRisk: previousFireRisk
            )
        }
    }

    @ViewBuilder
    private func summaryContent(now: Date) -> some View {
        // TODO (Future): Consider an AI-augmented local outlook
        // summary that explains meaningful forecast changes affecting
        // the user's location. Deterministic comparisons of accepted
        // SPC data must establish actual risk changes; on-device AI
        // may explain supported changes in plain language.
        // This is exploratory, not an approved feature.
        let stormSetupSlotState = stormSetupSlotState(now: now)
        let sectionPlan = Self.sectionPlan(
            localAlertsDisplayState: localAlertsDisplayState,
            stormSetupSlot: stormSetupSlotState.sectionSlot,
            hasLocationReliabilityRail: locationReliabilityRailState != nil
        )

        ForEach(sectionPlan.sections) { section in
            sectionView(for: section, stormSetupSlotState: stormSetupSlotState)
        }
    }

    var body: some View {
        let _ = recordPerformanceRenderIfNeeded()
        let now = Date()
        VStack(spacing: 16) {
            summaryContent(now: now)
                .transition(.summaryContentEntrance(reduceMotion: reduceMotion))

            Spacer(minLength: 14)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 20)
        .onChange(of: todayContentState, initial: true) {
            switch todayContentState {
            case .noCacheResolving, .unavailable:
                break
            case .current, .degraded, .cachedRefreshing, .quietRefreshing, .staleRefreshing, .refreshFailedWithCache:
                hasRenderedTodayContent = true
            }
        }
    }

    private func recordPerformanceRenderIfNeeded() {
        guard todayContentState == .current || todayContentState == .degraded else { return }
        Self.performanceSignposter.emitEvent("Today Summary Render")
    }

    private func emptySectionCard(title: String, message: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .todaySectionLabel()
            Text(message)
                .font(.subheadline)
                .todaySupportingText()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .todayCardBackground(
            cornerRadius: SkyAwareRadius.card,
            darkShadowOpacity: 0.06,
            darkShadowRadius: 6,
            darkShadowY: 2
        )
    }

    private var locationUnavailableCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label { Text(locationUnavailableState.title) } icon: { Image(systemName: "location.slash") }
                .todaySectionLabel()
            Text(locationUnavailableState.message)
                .font(.subheadline)
                .todaySupportingText()
            Button {
                Task { await onRecoverLocation() }
            } label: {
                Text(locationUnavailableState.actionTitle)
            }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
            .disabled(isRefreshInFlight)
            .accessibilityIdentifier("summary-location-recovery")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .todayCardBackground(cornerRadius: SkyAwareRadius.card, darkShadowOpacity: 0.06,
                             darkShadowRadius: 6, darkShadowY: 2)
    }

    private func unavailableContentCard(message: String, symbol: String) -> some View {
        Label(message, systemImage: symbol)
            .font(.subheadline)
            .todaySupportingText()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .todayCardBackground(
                cornerRadius: SkyAwareRadius.card,
                darkShadowOpacity: 0.06,
                darkShadowRadius: 6,
                darkShadowY: 2
            )
    }

    @ViewBuilder
    private func sectionView(
        for section: SummarySectionKind,
        stormSetupSlotState: StormSetupSlotState
    ) -> some View {
        switch section {
        case .currentConditions:
            SummaryStatus(
                statusText: statusText,
                weather: weather,
                isWeatherActive: resolutionState.showsActivity(.conditions),
                todayContentState: todayContentState,
                showsOfflineToken: showsOfflineToken,
                isLocationUnavailable: isLocationUnavailable,
                locationUnavailableState: locationUnavailableState
            )

        case .primaryAwareness:
            TodayWinterImpactsSection(
                // Home uses the autoupdating device zone when no location zone is established.
                timeZone: locationTimeZone == .autoupdatingCurrent ? nil : locationTimeZone
            ) { winter in
                if isLocationUnavailable {
                    VStack(spacing: 0) {
                        locationUnavailableCard
                        if let winter {
                            WinterImpactsRailButton(
                                winter: winter, winterOwnsHero: false
                            )
                        }
                    }
                } else {
                    riskSnapshotContent(winter: winter)
                }
            }

        case .localAlerts:
            localAlertsSection
            if hasRenderedTodayContent && !isLocationUnavailable {
                WinterImpactsDiscoveryTip()
            }

        case .stormSetup:
            Group {
                switch stormSetupSlotState {
                case .hidden:
                    EmptyView()

                case .status(let state):
                    if let presentation = state.statusPresentation {
                        StormSetupSummaryStatusCard(presentation: presentation)
                    }

                case .visible(let presentation):
                    NavigationLink {
                        StormSetupDetailView(
                            presentation: presentation,
                            isRefreshing: isStormSetupRefreshInFlight,
                            onRefresh: onRefreshStormSetup
                        )
                    } label: {
                        StormSetupSummaryCard(presentation: presentation.summaryPresentation)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("summary-storm-setup-card")
                    .overlay(alignment: .topTrailing) {
                        TodayActivityDot(
                            isActive: isStormSetupRefreshInFlight && !showsOfflineToken && !isLocationUnavailable,
                            accessibilityLabel: "Refreshing Storm Setup"
                        )
                        .padding(.trailing, 38)
                        .padding(.top, 30)
                    }
                    .transition(.opacity)
                }
            }

        case .atmosphericConditions:
            if isLocationUnavailable == false {
                VStack(alignment: .leading, spacing: 8) {
                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            Text("Atmospheric Conditions")
                        } else {
                            Label("Atmospheric Conditions", systemImage: "barometer")
                        }
                    }
                    .todaySectionLabel()
                    .fixedSize(horizontal: false, vertical: true)

                    AtmosphericConditionsCard(weather: weather, airQuality: airQuality, isOffline: showsOfflineToken)
                        .allowsHitTesting(!isWeatherLoading)
                        .placeholder(isWeatherLoading && showsOfflineToken == false, animated: true)
                        .summaryResolving(
                            resolutionState.isResolving(.atmosphere) && showsOfflineToken == false,
                            todayContentState: todayContentState,
                            style: .subtle
                        )
                }
            }

        case .locationReliability:
            if let locationReliabilityRailState {
                LocationReliabilitySummaryRailView(
                    onOpen: locationReliabilityRailState.onOpen,
                    onDismiss: locationReliabilityRailState.onDismiss
                )
            }

        case .attribution:
            AttributionView()
        }
    }

    @ViewBuilder
    private var localAlertsSection: some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))

        VStack(alignment: .leading, spacing: 8) {
            headerLayout {
                HStack(spacing: 8) {
                    Label("Local Alerts", systemImage: "exclamationmark.triangle.fill")
                        .todaySectionLabel()
                        .fixedSize(horizontal: false, vertical: true)
                    TodayActivityDot(
                        isActive: resolutionState.showsActivity(.alerts) && !showsOfflineToken
                            && (localAlertsPresentationState == .alerts || localAlertsPresentationState == .empty),
                        accessibilityLabel: "Checking local alerts"
                    )
                }

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 12)
                }

//                if ActiveAlertSummaryView.showsAlertCenter(
//                    for: localAlertsDisplayState,
//                    hasRenderableAlerts: hasActiveAlerts,
//                    isOffline: localAlertsDisplayState.showsOfflineStatusCopy
//                ) {
//                    Button(action: onOpenAlerts) {
//                        HStack(spacing: 6) {
//                            Text("Alert Center")
//                            Image(systemName: "arrow.right")
//                                .font(.caption.weight(.semibold))
//                        }
//                        .font(.caption.weight(.semibold))
//                        .foregroundStyle(.secondary)
//                        .padding(.horizontal, 10)
//                        .padding(.vertical, 6)
//                        .skyAwareChip(cornerRadius: SkyAwareRadius.chipCompact, tint: .white.opacity(0.10))
//                        .frame(minHeight: 44)
//                        .contentShape(Rectangle())
//                    }
//                    .buttonStyle(
//                        SkyAwarePressableButtonStyle(
//                            cornerRadius: SkyAwareRadius.chipCompact,
//                            pressedScale: 0.985,
//                            pressedOverlayOpacity: 0.08
//                        )
//                    )
//                    .accessibilityHint("Opens the full alerts tab.")
//                }
            }

            switch localAlertsPresentationState {
            case .unavailable:
                if localAlertsDisplayState == .unavailable(reason: .locationUnavailable) {
                    unavailableContentCard(
                        message: "Active alerts appear after SkyAware resolves your local county and fire zone.",
                        symbol: "location.slash"
                    )
                } else {
                    unavailableContentCard(
                        message: "SkyAware has not confirmed the current local alert state. Check again when the feed is available.",
                        symbol: "cloud.slash"
                    )
                }

            case .loading, .alerts, .empty:
                ActiveAlertSummaryView(
                    mesos: mesos,
                    alerts: alerts,
                    localAlertsDisplayState: localAlertsDisplayState,
                    todayContentState: todayContentState,
                    isOffline: localAlertsDisplayState.showsOfflineStatusCopy,
                    onSelectAlert: onSelectAlert
                )
                .summaryResolving(
                    localAlertsDisplayState.usesSummaryResolvingTreatment &&
                    resolutionState.isResolving(.alerts),
                    todayContentState: todayContentState,
                    style: .subtle
                )
            }
        }
    }

    private func stormSetupDetailPresentation(now: Date) -> StormSetupDetailPresentation? {
        guard let stormSetup else {
            return nil
        }

#if DEBUG
        if stormSetupForceDisplay {
            return StormSetupDetailPresentation(
                dto: stormSetup,
                preferences: stormSetupPreferences,
                forecastLocationTimeZone: locationTimeZone,
                profileAnalysisResponse: stormSetupProfileAnalysisResponse,
                dewPointFahrenheit: currentDewPointFahrenheit,
                now: now
            )
        }
#endif

        let selectionInput = StormSetupPolicyInput(
            preferences: stormSetupPreferences,
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            hasQualifyingConvectiveAlert: StormSetupAlertEligibility.hasQualifyingAlert(in: alerts, now: now),
            hasActiveMeso: !mesos.isEmpty,
            assessmentOverall: StormSetupAssessment(dto: stormSetup).assessment.overall,
            payloadExpiresAt: stormSetup.freshness.expiresAt,
            now: now
        )

        guard StormSetupDisplayPolicy.shouldShow(selectionInput) else {
            return nil
        }

        return StormSetupDetailPresentation(
            dto: stormSetup,
            preferences: stormSetupPreferences,
            forecastLocationTimeZone: locationTimeZone,
            profileAnalysisResponse: stormSetupProfileAnalysisResponse,
            dewPointFahrenheit: currentDewPointFahrenheit,
            now: now
        )
    }

    private var currentDewPointFahrenheit: Double? {
        guard let weather else { return nil }
        let value = weather.dewPoint.converted(to: .fahrenheit).value
        return value.isFinite ? value : nil
    }

    private func stormSetupSlotState(now: Date) -> StormSetupSlotState {
#if DEBUG
        let isForcedPresentation = stormSetupForceDisplay
#else
        let isForcedPresentation = false
#endif

        let presentation = stormSetupDetailPresentation(now: now)
        let policyInput = StormSetupPolicyInput(
            preferences: stormSetupPreferences,
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            hasQualifyingConvectiveAlert: StormSetupAlertEligibility.hasQualifyingAlert(in: alerts, now: now),
            hasActiveMeso: !mesos.isEmpty,
            assessmentOverall: stormSetup.map { StormSetupAssessment(dto: $0).assessment.overall },
            payloadExpiresAt: stormSetup?.freshness.expiresAt,
            now: now
        )

        return Self.stormSetupSlotState(
            summaryState: .select(.init(
                policyInput: policyInput,
                hasDisplayableGuidance: presentation != nil,
                isRefreshInFlight: isStormSetupRefreshInFlight,
                isLocationUnavailable: isLocationUnavailable,
                isForcedPresentation: isForcedPresentation,
                attemptResult: stormSetupAttemptResult
            )),
            presentation: presentation
        )
    }

    static func stormSetupSlotState(
        summaryState: StormSetupSummaryState,
        presentation: StormSetupDetailPresentation?
    ) -> StormSetupSlotState {
        if summaryState == .guidance, let presentation {
            return .visible(presentation)
        }

        switch summaryState {
        case .hidden:
            return .hidden
        case .guidance:
            return .status(.unavailable)
        case .analyzing, .notAnalyzed, .noNotableSetup, .analysisNotNeeded, .unavailable:
            return .status(summaryState)
        }
    }

    static func sectionPlan(
        localAlertsDisplayState: LocalAlertsDisplayState,
        stormSetupSlot: SummaryStormSetupSlot,
        hasLocationReliabilityRail: Bool
    ) -> SummarySectionPlan {
        SummarySectionPlan.make(
            localAlertsDisplayState: localAlertsDisplayState,
            stormSetupSlot: stormSetupSlot,
            hasLocationReliabilityRail: hasLocationReliabilityRail
        )
    }

    static func showsRiskResolvingPlaceholder(
        hasRiskValue: Bool,
        todayContentState: TodayContentState,
        showsOfflineToken: Bool
    ) -> Bool {
        guard showsOfflineToken == false, hasRiskValue == false else {
            return false
        }
        return todayContentState.showsResolvingSurface
    }
}

private struct SummaryContentEntranceModifier: ViewModifier {
    let blurRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .blur(radius: blurRadius)
            .opacity(blurRadius == 0 ? 1 : 0)
    }
}

private extension AnyTransition {
    static func summaryContentEntrance(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }

        return .modifier(
            active: SummaryContentEntranceModifier(blurRadius: SkyAwareMotion.resolvingBlur),
            identity: SummaryContentEntranceModifier(blurRadius: 0)
        )
    }
}

private struct WinterImpactsDiscoveryTip: View {
    @Environment(\.dependencies) private var dependencies
    @AppStorage("onboardingComplete", store: UserDefaults.shared) private var onboardingComplete = false
    @AppStorage(WinterImpactsPreference.enabledKey, store: UserDefaults.shared) private var choice: Bool?
    @AppStorage(WinterImpactsPreference.discoveryDismissedKey, store: UserDefaults.shared) private var dismissed = false
    @State private var showsExplanation = false

    var body: some View {
        Group {
            if let controller = dependencies.winterImpactsPreference,
               WinterImpactsPreference.offersDiscovery(
                   onboardingComplete: onboardingComplete, choice: choice, dismissed: dismissed
               ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Winter weather on your radar?")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Button {
                        showsExplanation = true
                    } label: {
                        Text("Explore Winter Impacts")
                            .underline()
                            .foregroundStyle(Color.primary)
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("winter-impacts-explore")
                    Button("Dismiss introduction") { controller.preference.dismissDiscovery() }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("winter-impacts-dismiss")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .cardBackground(cornerRadius: SkyAwareRadius.card)
                .alert("Winter Impacts", isPresented: $showsExplanation) {
                    Button("Turn On") { controller.setChoice(true) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("See where snow, ice, and blowing snow could cause impacts, based on NOAA’s Winter Storm Severity Index. You can change this anytime in Settings.")
                }
            }
        }
    }
}
