import Foundation
import CoreLocation
import SwiftUI
import Testing
@testable import SkyAware

@Suite("Today Resolving Surface State")
@MainActor
struct TodayResolvingSurfaceStateTests {
    @Test("authorized unavailable fix offers retry instead of permission instructions",
          arguments: [CLAuthorizationStatus.authorizedAlways, .authorizedWhenInUse])
    func authorizedFixUnavailable(status: CLAuthorizationStatus) {
        let state = SummaryLocationUnavailableState(reliability: .init(
            authorizationStatus: status, accuracyAuthorization: .fullAccuracy))
        #expect(state == .fixUnavailable)
        #expect(String(localized: state.title) == "Location Unavailable")
        #expect(String(localized: state.actionTitle) == "Try Again")
    }

    @Test("denied and restricted access direct the user to Settings",
          arguments: [CLAuthorizationStatus.denied, .restricted])
    func deniedPermission(status: CLAuthorizationStatus) {
        let state = SummaryLocationUnavailableState(reliability: .init(
            authorizationStatus: status, accuracyAuthorization: .reducedAccuracy))
        #expect(state == .permissionDenied)
        #expect(String(localized: state.actionTitle) == "Open Settings")
    }

    @Test("permission not requested offers authorization and reduced accuracy offers Settings")
    func permissionAndPrecisionActions() {
        let initial = SummaryLocationUnavailableState(reliability: .init(
            authorizationStatus: .notDetermined, accuracyAuthorization: nil))
        #expect(initial == .permissionNotRequested)
        #expect(String(localized: initial.actionTitle) == "Enable Location")
        let reduced = SummaryLocationUnavailableState(reliability: .init(
            authorizationStatus: .authorizedAlways, accuracyAuthorization: .reducedAccuracy))
        #expect(reduced == .preciseLocationRequired)
        #expect(String(localized: reduced.actionTitle) == "Open Settings")
        #expect(SummaryLocationUnavailableState(reliability: .init(
            authorizationStatus: .authorizedWhenInUse, accuracyAuthorization: nil)) == .fixUnavailable)
    }

    @Test("no content with active refresh shows full-screen resolving")
    func showsEmptyResolving_noContentActiveRefresh() {
        #expect(
            TodayContentState.from(
                readinessState: .ready,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: true,
                isOffline: false
            ).showsResolvingSurface
        )
    }

    @Test("terminal no-cache local data state shows unavailable")
    func terminalNoCacheLocalDataAttempt_showsUnavailable() {
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: false,
                isOffline: false
            ) == .unavailable
        )
    }

    @Test("meaningful content suppresses full-screen resolving even during refresh")
    func showsEmptyResolving_contentDuringRefresh() {
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: true,
                hasLiveContent: false,
                isRefreshing: true,
                isOffline: false
            ).showsResolvingSurface == false
        )
    }

    @Test("location unavailable suppresses full-screen resolving")
    func showsEmptyResolving_locationUnavailable() {
        #expect(
            TodayContentState.from(
                readinessState: .locationUnavailable,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: false,
                isOffline: false
            ).showsResolvingSurface == false
        )
    }

    @Test("current conditions only show local activity with readable online weather", arguments: [false, true])
    func currentConditionsActivity_requiresReadableWeather(isActive: Bool) {
        let weather = SummaryWeather(
            temperature: .init(value: 70, unit: .fahrenheit),
            symbolName: "sun.max",
            conditionText: "Sunny",
            asOf: .distantPast,
            dewPoint: .init(value: 50, unit: .fahrenheit),
            humidity: 0.5,
            windSpeed: .init(value: 5, unit: .milesPerHour),
            windGust: nil,
            windDirection: "N",
            pressure: .init(value: 1015, unit: .hectopascals),
            pressureTrend: "Steady"
        )
        let status = SummaryStatus(
            statusText: "Bennett, CO", weather: weather, isWeatherActive: isActive,
            todayContentState: .quietRefreshing, showsOfflineToken: false, isLocationUnavailable: false
        )

        #expect(status.showsWeatherActivity == isActive)
        #expect(status.headerStatusMessage == nil)
    }

    @Test("settled and manually refreshing headers omit routine narration", arguments: [
        TodayContentState.current, .quietRefreshing, .cachedRefreshing
    ])
    func routineStates_haveNoHeaderNarration(state: TodayContentState) {
        let status = SummaryStatus(
            statusText: "Bennett, CO", weather: nil, isWeatherActive: true,
            todayContentState: state, showsOfflineToken: false, isLocationUnavailable: false
        )

        #expect(status.headerStatusMessage == nil)
        #expect(status.showsWeatherActivity == false)
    }

    @Test("offline and unavailable states retain priority over manual failure copy")
    func manualFailureCopy_isOnlyShownWhenOnlineAndAvailable() {
        for (offline, unavailable) in [(false, false), (true, false), (false, true)] {
            let status = SummaryStatus(
                statusText: "Bennett, CO", weather: nil,
                todayContentState: .refreshFailedWithCache, showsOfflineToken: offline,
                isLocationUnavailable: unavailable
            )

            #expect(status.headerStatusMessage == (offline || unavailable
                ? nil : "Couldn't update. Showing saved conditions."))
        }
    }
}

@Suite("Today Location Label Presentation")
@MainActor
struct TodayLocationLabelPresentationTests {
    @Test("accepted location without a placemark uses a stable location label")
    func readyWithoutPlacemarkShowsLocationResolutionCopy() {
        #expect(
            SummaryView.locationStatusText(
                snapshot: makeLocationSnapshot(placemarkSummary: nil),
                readinessState: .ready
            ) == "Current location"
        )
        #expect(
            SummaryView.locationStatusText(snapshot: nil, readinessState: .ready) == "Location not available"
        )
    }

    @Test("no-snapshot readiness states describe their actual work")
    func intermediateReadinessStatesUseLocationPlaceholder() {
        for readinessState in [
            SummaryReadinessState.loadingLocation,
            .resolvingLocalContext,
            .loadingLocalData
        ] {
            #expect(
                SummaryView.locationStatusText(snapshot: nil, readinessState: readinessState)
                    == readinessState.statusText
            )
        }
    }

    @Test("valid accepted placemark takes precedence over readiness activity")
    func acceptedPlacemarkTakesPrecedenceOverReadinessActivity() {
        let snapshot = makeLocationSnapshot(placemarkSummary: "Bennett, CO")

        #expect(SummaryView.locationStatusText(snapshot: snapshot, readinessState: .ready) == "Bennett, CO")
        #expect(
            SummaryView.locationStatusText(snapshot: snapshot, readinessState: .loadingLocalData)
                == "Bennett, CO"
        )
    }

    @Test("location unavailable keeps the existing unavailable label")
    func unavailableLocationKeepsUnavailableLabel() {
        #expect(
            SummaryView.locationStatusText(snapshot: nil, readinessState: .locationUnavailable)
                == "Location not available"
        )
    }

    @Test("applicable cached placemark remains visible during refresh")
    func cachedPlacemarkRemainsVisibleDuringRefresh() {
        let acceptedCachedSnapshot = makeLocationSnapshot(placemarkSummary: "Bennett, CO")

        #expect(
            SummaryView.locationStatusText(snapshot: acceptedCachedSnapshot, readinessState: .loadingLocalData)
                == "Bennett, CO"
        )
    }

    @Test("location change does not retain the previous placemark")
    func locationChangeDoesNotRetainPreviousPlacemark() {
        let previousLocation = makeLocationSnapshot(placemarkSummary: "Bennett, CO", latitude: 39.75)
        let newLocationWithoutPlacemark = makeLocationSnapshot(placemarkSummary: nil, latitude: 40.01)

        #expect(SummaryView.locationStatusText(snapshot: previousLocation, readinessState: .ready) == "Bennett, CO")
        #expect(
            SummaryView.locationStatusText(snapshot: newLocationWithoutPlacemark, readinessState: .ready)
                == "Current location"
        )
    }

    @Test("blank placemark is treated as unresolved")
    func blankPlacemarkIsTreatedAsUnresolved() {
        #expect(
            SummaryView.locationStatusText(
                snapshot: makeLocationSnapshot(placemarkSummary: "   "),
                readinessState: .ready
            ) == "Current location"
        )
    }

    @Test("scoped display name takes precedence without modifying the accepted snapshot")
    func scopedDisplayNameOverridesUnnamedSnapshot() {
        let snapshot = makeLocationSnapshot(placemarkSummary: nil)
        #expect(SummaryView.locationStatusText(snapshot: snapshot, readinessState: .ready,
                                              displayName: "New City") == "New City")
        #expect(snapshot.placemarkSummary == nil)
        #expect(SummaryView.locationStatusText(snapshot: snapshot, readinessState: .ready,
                                              displayName: "   ") == "Current location")
    }

    private func makeLocationSnapshot(
        placemarkSummary: String?,
        latitude: Double = 39.75
    ) -> LocationSnapshot {
        LocationSnapshot(
            coordinates: CLLocationCoordinate2D(latitude: latitude, longitude: -104.44),
            timestamp: Date(timeIntervalSince1970: 1_790_000_000),
            accuracy: 20,
            placemarkSummary: placemarkSummary,
            h3Cell: nil
        )
    }
}


@Suite("SummaryView Risk Placeholder Presentation")
@MainActor
struct SummaryViewRiskPlaceholderPresentationTests {
    @Test("nil risk shows resolving placeholder only during no-cache resolving")
    func riskPlaceholder_nilRiskWhileNoCacheResolving() {
        #expect(
            SummaryView.showsRiskResolvingPlaceholder(
                hasRiskValue: false,
                todayContentState: .noCacheResolving,
                showsOfflineToken: false
            )
        )
    }

    @Test("nil risk stays hidden during cached refreshes")
    func riskPlaceholder_nilRiskDuringCachedRefresh() {
        #expect(
            SummaryView.showsRiskResolvingPlaceholder(
                hasRiskValue: false,
                todayContentState: .cachedRefreshing,
                showsOfflineToken: false,
            ) == false
        )
    }

    @Test("nil risk does not show resolving placeholder after completed local data attempt")
    func riskPlaceholder_nilRiskWhenReadyAfterCompletedAttempt() {
        #expect(
            SummaryView.showsRiskResolvingPlaceholder(
                hasRiskValue: false,
                todayContentState: .current,
                showsOfflineToken: false
            ) == false
        )
    }

    @Test("offline bypasses resolving placeholder behavior")
    func riskPlaceholder_offlineBypassesResolvingPlaceholder() {
        #expect(
            SummaryView.showsRiskResolvingPlaceholder(
                hasRiskValue: false,
                todayContentState: .noCacheResolving,
                showsOfflineToken: true
            ) == false
        )
    }
}


@Suite("Summary View Storm Setup Slot State")
@MainActor
struct SummaryViewStormSetupSlotStateTests {
    @Test("composed Storm Setup state reserves every enabled section state")
    func composedStateAndPlanRespectSlotContract() {
        let cases: [(String, SummaryView.StormSetupSlotState, Bool)] = [
            ("analyzing", .status(.analyzing), true),
            ("no notable setup", .status(.noNotableSetup), true),
            ("analysis not needed", .status(.analysisNotNeeded), true),
            ("unavailable", .status(.unavailable), true),
            ("hidden", .hidden, false)
        ]

        for (_, slot, shouldInclude) in cases {
            let plan = SummaryView.sectionPlan(
                localAlertsDisplayState: .current(content: .empty, source: .cached),
                stormSetupSlot: slot.sectionSlot,
                hasLocationReliabilityRail: true
            )
            #expect(plan.sections.contains(.stormSetup) == shouldInclude)
        }
    }

}


@Suite("Summary Content Presentation State")
@MainActor
struct SummaryContentPresentationStateTests {
    @Test("online content stays current")
    func presentationState_onlineContentIsCurrent() {
        #expect(
            SummaryContentPresentationState.from(
                isOffline: false,
                hasContent: true,
                isResolving: false
            ) == .current
        )
    }

    @Test("offline content becomes stale")
    func presentationState_offlineContentIsStale() {
        #expect(
            SummaryContentPresentationState.from(
                isOffline: true,
                hasContent: true,
                isResolving: false
            ) == .stale
        )
    }

    @Test("resolving content remains resolving while online and empty")
    func presentationState_resolvingContentIsResolving() {
        #expect(
            SummaryContentPresentationState.from(
                isOffline: false,
                hasContent: false,
                isResolving: true
            ) == .resolving
        )
    }

    @Test("offline without content is unavailable")
    func presentationState_offlineWithoutContentIsUnavailable() {
        #expect(
            SummaryContentPresentationState.from(
                isOffline: true,
                hasContent: false,
                isResolving: true
            ) == .unavailable
        )
    }

    @Test("confirmed empty beats unavailable when the latest successful result is empty")
    func presentationState_confirmedEmptyWins() {
        #expect(
            SummaryContentPresentationState.from(
                isOffline: false,
                hasContent: false,
                isResolving: false,
                isConfirmedEmpty: true
            ) == .confirmedEmpty
        )
    }
}


@Suite("Summary Resolution State")
struct SummaryResolutionStateTests {
    @Test("a location stage can resolve sections without showing provider activity")
    func locationResolution_isDistinctFromActivity() {
        let state = SummaryResolutionState(resolvingSections: [.conditions, .stormRisk, .alerts])

        #expect(state.isResolving(.conditions))
        #expect(state.isResolving(.stormRisk))
        #expect(state.isResolving(.alerts))
        for section in SummarySection.resolveForwardSections {
            #expect(state.showsActivity(section) == false)
        }
    }

    @Test("active shared work maps to one presentation boundary")
    func sharedWeatherActivity_hasOneAnchor() {
        let state = SummaryResolutionState(
            resolvingSections: [.conditions, .atmosphere],
            activeSections: [.conditions]
        )

        #expect(state.isResolving(.atmosphere))
        #expect(state.showsActivity(.conditions))
        #expect(state.showsActivity(.atmosphere) == false)
    }
}
