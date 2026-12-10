import ArcusCore
import Foundation

extension HomeView {
    /// The complete location-scoped value visible on the Today and Alerts surfaces.
    ///
    /// This is deliberately a value transformation: callers copy their current persisted and
    /// pipeline inputs here after sampling time, while ownership of those inputs remains outside.
    struct HomePresentationSnapshot {
        let projection: HomeProjectionRecord?
        let locationSnapshot: LocationSnapshot?
        let locationDisplayName: String?
        let isLocationNameUpdating: Bool
        let stormRisk: StormRiskLevel?
        let severeRisk: SevereWeatherThreat?
        let day1: SummaryResolutionState.Day1Readiness
        let intensityProjection: HomeProjectionRecord?
        let fireRisk: FireRiskLevel?
        let previousFireRisk: FireRiskLevel?
        let localFireAssessment: SummaryResolutionState.LocalFireAssessment
        let hasAcceptedLocation: Bool
        let weather: SummaryWeather?
        let airQuality: AirQualityCurrentResponse?
        let mesos: [MdDTO]
        let alerts: [AlertDTO]
        let lastAcceptedAlertsLoadAt: Date?
        let stormSetup: StormSetupDTO?
        let stormSetupCurrentResponse: StormSetupCurrentResponse?
        let locationTimeZone: TimeZone
        let isCurrentContextResolvedInPipeline: Bool
        let isCurrentContextCommittedAlertSnapshot: Bool

        var hasCachedContent: Bool {
            projection != nil || fireRisk != nil || previousFireRisk != nil
                || (day1 == .settled && (stormRisk != nil || severeRisk != nil))
        }

        init(
            visibleRevision: HomeVisibleRevision?,
            newestStartupProjection: HomeProjectionRecord?,
            currentContext: LocationContext?,
            pipelineSnap: LocationSnapshot?,
            pipelineStormRisk: StormRiskLevel?,
            pipelineSevereRisk: SevereWeatherThreat?,
            pipelineFireRisk: FireRiskLevel?,
            pipelineWeather: SummaryWeather?,
            pipelineAirQuality: AirQualityCurrentResponse?,
            pipelineMesos: [MdDTO],
            pipelineAlerts: [AlertDTO],
            resolvedLocationScopedRefreshKey: LocationContext.RefreshKey?,
            alertSnapshotRefreshKey: LocationContext.RefreshKey?,
            pipelineStormSetup: StormSetupDTO?,
            pipelineStormSetupCurrentResponse: StormSetupCurrentResponse?,
            stormSetupRefreshKey: LocationContext.RefreshKey?,
            isUITestStaticMode: Bool,
            now: Date,
            acceptedLocation: LocationSnapshot? = nil,
            fire: HomeVisibleRevision.Fire = .legacy,
            historicalCutoff: Date? = nil,
            day1: HomeVisibleRevision.Day1 = .regional
        ) {
            func appliesToAcceptedLocation(_ h3Cell: Int64) -> Bool {
                acceptedLocation?.h3Cell.map { $0 == h3Cell } ?? true
            }
            // Movement is known before regional context finishes resolving.
            let visibleRevision = visibleRevision.flatMap { revision in
                appliesToAcceptedLocation(revision.core.h3Cell) ? revision : nil
            }
            let currentContext = currentContext.flatMap { context in
                appliesToAcceptedLocation(context.h3Cell) ? context : nil
            }
            let projection = visibleRevision?.core
            let currentRefreshKey = currentContext?.refreshKey
            let isResolved = currentRefreshKey == resolvedLocationScopedRefreshKey && currentRefreshKey != nil
            let currentAlertsAreCommitted = currentRefreshKey == alertSnapshotRefreshKey && currentRefreshKey != nil
            let enrichment = visibleRevision?.enrichment ?? projection
            let response = HomeView.selectStormSetupCurrentResponse(
                projection: enrichment,
                currentContext: currentContext,
                pipelineValue: isUITestStaticMode ? pipelineStormSetupCurrentResponse : nil,
                pipelineRefreshKey: isUITestStaticMode ? stormSetupRefreshKey : nil,
                now: now
            )

            self.projection = projection
            self.hasAcceptedLocation = acceptedLocation != nil
            let acceptedDisplay = visibleRevision?.locationDisplay ?? projection
            let acceptedName = acceptedDisplay?.placemarkSummary
            var displaySnapshot = acceptedLocation ?? projection?.locationSnapshot
            if let point = displaySnapshot {
                let displayCandidates = [currentContext?.snapshot, acceptedDisplay?.locationSnapshot]
                let matchingName = displayCandidates.compactMap { candidate -> String? in
                    guard let candidate, point.h3Cell == candidate.h3Cell, point.timestamp == candidate.timestamp,
                          point.coordinates.latitude == candidate.coordinates.latitude,
                          point.coordinates.longitude == candidate.coordinates.longitude,
                          let name = candidate.placemarkSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty else { return nil }
                    return name
                }.first
                if let matchingName { displaySnapshot?.placemarkSummary = matchingName }
            }
            self.locationSnapshot = displaySnapshot ?? (isUITestStaticMode ? pipelineSnap : nil)
            var retainsPendingName = false
            if acceptedLocation != nil {
                let name = displaySnapshot?.placemarkSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let name, !name.isEmpty {
                    locationDisplayName = name
                } else if let previous = acceptedLocation?.previousPlacemarkWhileResolving,
                          let historicalCutoff, previous.observedAt >= historicalCutoff,
                          now < previous.observedAt + LocationSession.foregroundMaximumAcceptedLocationAge,
                          !previous.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    locationDisplayName = previous.name
                    retainsPendingName = true
                } else {
                    locationDisplayName = "Current location"
                }
            } else if let projection, let currentContext,
               HomeProjection.projectionKey(for: currentContext) == projection.projectionKey,
               currentContext.snapshot.timestamp >= (visibleRevision?.locationDisplay?.locationTimestamp ?? projection.locationTimestamp) {
                // The current observation is authoritative even before its weather is accepted.
                // An explicit fallback prevents Summary from reviving the cached snapshot's name.
                let name = currentContext.snapshot.placemarkSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sameCaptureName = currentContext.snapshot.timestamp == acceptedDisplay?.locationTimestamp
                    ? acceptedName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                locationDisplayName = name?.isEmpty == false ? name
                    : (sameCaptureName?.isEmpty == false ? sameCaptureName : "Current location")
            } else {
                locationDisplayName = acceptedName
            }
            isLocationNameUpdating = retainsPendingName
            switch day1 {
            case .regional:
                self.day1 = .untracked
                self.stormRisk = visibleRevision?.stormRisk ?? (isUITestStaticMode ? pipelineStormRisk : nil)
                self.severeRisk = visibleRevision?.severeRisk ?? (isUITestStaticMode ? pipelineSevereRisk : nil)
                self.intensityProjection = projection
            case .pending, .unavailable:
                self.day1 = day1 == .pending ? .pending : .settled
                self.stormRisk = nil
                self.severeRisk = nil
                self.intensityProjection = nil
            case .current(let risk):
                self.day1 = .settled
                self.stormRisk = risk.storm
                self.severeRisk = risk.severe
                self.intensityProjection = projection?.convectiveSourceToken == risk.source.persistenceToken ? projection : nil
            }
            switch fire {
            case .legacy:
                self.localFireAssessment = .untracked
                self.fireRisk = visibleRevision?.fireRisk ?? (isUITestStaticMode ? pipelineFireRisk : nil)
                self.previousFireRisk = nil
            case .resolving, .terminalUnavailable:
                self.localFireAssessment = fire == .resolving ? .pending : .terminalUnavailable
                self.fireRisk = nil
                self.previousFireRisk = nil
            case .point(let assessment):
                self.localFireAssessment = assessment.map { $0.risk == nil ? .terminalUnavailable : .untracked } ?? .untracked
                self.fireRisk = assessment?.risk
                self.previousFireRisk = nil
            case .historical(let assessment):
                self.localFireAssessment = .untracked
                self.fireRisk = nil
                self.previousFireRisk = assessment.risk
            }
            self.weather = visibleRevision?.weather ?? (isUITestStaticMode ? pipelineWeather : nil)
            self.airQuality = visibleRevision?.airQuality ?? (isUITestStaticMode ? pipelineAirQuality : nil)
            self.mesos = isUITestStaticMode && !pipelineMesos.isEmpty
                ? pipelineMesos
                : visibleRevision?.activeMesos ?? []
            self.alerts = isUITestStaticMode && !pipelineAlerts.isEmpty
                ? pipelineAlerts
                : visibleRevision?.activeAlerts ?? []
            self.lastAcceptedAlertsLoadAt = (visibleRevision?.alerts ?? projection)?.lastHotAlertsLoadAt
            self.stormSetupCurrentResponse = response
            self.stormSetup = response.map(StormSetupDTO.init(response:)) ?? HomeView.selectStormSetup(
                projection: enrichment,
                currentContext: currentContext,
                pipelineValue: isUITestStaticMode ? pipelineStormSetup : nil,
                pipelineRefreshKey: isUITestStaticMode ? stormSetupRefreshKey : nil,
                now: now
            )
            self.locationTimeZone = HomeView.resolveLocationTimeZone(
                selectedProjection: projection,
                currentContext: currentContext,
                newestStartupProjection: newestStartupProjection.flatMap {
                    appliesToAcceptedLocation($0.h3Cell) ? $0 : nil
                }
            )
            self.isCurrentContextResolvedInPipeline = isResolved
            self.isCurrentContextCommittedAlertSnapshot = currentAlertsAreCommitted
        }
    }

    nonisolated static func selectProjection(
        from projections: [HomeProjectionRecord],
        currentContext: LocationContext?
    ) -> HomeProjectionRecord? {
        if let currentContext {
            let projectionKey = HomeProjection.projectionKey(for: currentContext)
            return projections.first(where: {
                $0.projectionKey == projectionKey && $0.isDisplayReady
            })
        }

        return projections
            .filter(\.isDisplayReady)
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    nonisolated static func selectStormSetup(
        projection: HomeProjectionRecord?,
        currentContext: LocationContext?,
        pipelineValue: StormSetupDTO?,
        pipelineRefreshKey: LocationContext.RefreshKey?,
        now: Date
    ) -> StormSetupDTO? {
        if let currentContext {
            let currentRefreshKey = currentContext.refreshKey
            if pipelineRefreshKey == currentRefreshKey,
               let pipelineValue,
               pipelineValue.freshness.expiresAt > now,
               pipelineValue.h3Cell == currentContext.h3Cell {
                return pipelineValue
            }

            guard let projection,
                  projection.projectionKey == HomeProjection.projectionKey(for: currentContext),
                  let stormSetup = projection.stormSetup,
                  stormSetup.freshness.expiresAt > now,
                  stormSetup.h3Cell == currentContext.h3Cell else {
                return nil
            }

            return stormSetup
        }

        guard let stormSetup = projection?.stormSetup,
              stormSetup.freshness.expiresAt > now else {
            return nil
        }

        return stormSetup
    }

    nonisolated static func selectStormSetupCurrentResponse(
        projection: HomeProjectionRecord?,
        currentContext: LocationContext?,
        pipelineValue: StormSetupCurrentResponse?,
        pipelineRefreshKey: LocationContext.RefreshKey?,
        now: Date
    ) -> StormSetupCurrentResponse? {
        if let currentContext {
            let currentRefreshKey = currentContext.refreshKey
            if pipelineRefreshKey == currentRefreshKey,
               let pipelineValue,
               pipelineValue.setup.freshness.expiresAt > now,
               pipelineValue.setup.h3Cell == currentContext.h3Cell {
                return pipelineValue
            }

            guard let projection,
                  projection.projectionKey == HomeProjection.projectionKey(for: currentContext),
                  let response = projection.stormSetupCurrentResponse,
                  response.setup.freshness.expiresAt > now,
                  response.setup.h3Cell == currentContext.h3Cell else {
                return nil
            }
            return response
        }

        guard let response = projection?.stormSetupCurrentResponse,
              response.setup.freshness.expiresAt > now else {
            return nil
        }
        return response
    }

    nonisolated static func resolveLocationTimeZone(
        selectedProjection: HomeProjectionRecord?,
        currentContext: LocationContext?,
        newestStartupProjection: HomeProjectionRecord?,
        fallback: TimeZone = .autoupdatingCurrent
    ) -> TimeZone {
        if let timeZoneIdentifier = selectedProjection?.timeZoneId,
           let timeZone = TimeZone(identifier: timeZoneIdentifier) {
            return timeZone
        }

        if let currentContext,
           let timeZoneIdentifier = currentContext.grid.timeZoneId,
           let timeZone = TimeZone(identifier: timeZoneIdentifier) {
            return timeZone
        }

        if currentContext == nil,
           let timeZoneIdentifier = newestStartupProjection?.timeZoneId,
           let timeZone = TimeZone(identifier: timeZoneIdentifier) {
            return timeZone
        }

        return fallback
    }

    nonisolated static func selectProjection(
        from projections: [HomeProjection],
        currentContext: LocationContext?
    ) -> HomeProjection? {
        if let currentContext {
            let projectionKey = HomeProjection.projectionKey(for: currentContext)
            return projections.first(where: {
                $0.projectionKey == projectionKey && $0.record.isDisplayReady
            })
        }

        return projections
            .filter { $0.record.isDisplayReady }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    static func showsBootstrapLoading(
        readinessState: SummaryReadinessState,
        isRefreshInFlight: Bool,
        hasProjection: Bool
    ) -> Bool {
        readinessState != .locationUnavailable &&
        hasProjection == false &&
        (isRefreshInFlight || readinessState != .ready)
    }

    static func shouldScheduleStormSetupSettingsRefresh(
        previousPreferences: StormSetupPreferences,
        currentPreferences: StormSetupPreferences,
        hasCurrentLocationContext: Bool,
        isPreviewMode: Bool,
        isUITestStaticMode: Bool
    ) -> Bool {
        guard hasCurrentLocationContext, isPreviewMode == false, isUITestStaticMode == false else {
            return false
        }

        let stormSetupWasEnabled = previousPreferences.stormSetupEnabled
        let stormSetupIsEnabled = currentPreferences.stormSetupEnabled
        let detailedIngredientsWereEnabled = previousPreferences.detailedIngredientsEnabled
        let detailedIngredientsAreEnabled = currentPreferences.detailedIngredientsEnabled

        return (stormSetupWasEnabled == false && stormSetupIsEnabled) ||
            (detailedIngredientsWereEnabled == false && detailedIngredientsAreEnabled && stormSetupIsEnabled)
    }

    static func preferredOutlooks(
        cachedOutlooks: [ConvectiveOutlookDTO],
        liveOutlooks: [ConvectiveOutlookDTO],
        refreshStatus: ConvectiveOutlookRefreshStatus,
        hasAcceptedEmptySnapshot: Bool = false
    ) -> [ConvectiveOutlookDTO] {
        if case .success(hasContent: true) = refreshStatus, liveOutlooks.isEmpty == false {
            return liveOutlooks
        }
        if hasAcceptedEmptySnapshot { return [] }
        if case .success(hasContent: false) = refreshStatus { return [] }
        return liveOutlooks.isEmpty ? cachedOutlooks : liveOutlooks
    }
}
