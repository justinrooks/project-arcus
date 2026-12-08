import Foundation
import CoreLocation
import SwiftUI
import SwiftData
import UIKit
import Testing
import Observation
import ArcusCore
@testable import SkyAware

@Suite("HomeView Refresh Triggers")
@MainActor
struct HomeViewRefreshTriggerTests {
    private func makeSnapshot(lat: Double, lon: Double, timestamp: TimeInterval) -> LocationSnapshot {
        LocationSnapshot(
            coordinates: .init(latitude: lat, longitude: lon),
            timestamp: Date(timeIntervalSince1970: timestamp),
            accuracy: 50,
            placemarkSummary: nil,
            h3Cell: nil
        )
    }

    @Test("foreground refresh triggers map to the unified ingestion triggers")
    func refreshTrigger_mapsToUnifiedIngestionTrigger() {
        #expect(HomeView.RefreshTrigger.sceneActive.ingestionTrigger == .foregroundActivate)
        #expect(HomeView.RefreshTrigger.manual.ingestionTrigger == .manualRefresh)
        #expect(HomeView.RefreshTrigger.contextChanged.ingestionTrigger == .foregroundLocationChange)
        #expect(HomeView.RefreshTrigger.timer.ingestionTrigger == .sessionTick)
    }

    @Test("duplicate activation refresh is skipped for the same snapshot")
    func duplicateActivationRefresh_isSkippedForSameSnapshot() {
        let snapshot = makeSnapshot(lat: 39.75, lon: -104.44, timestamp: 100)
        let lastRefresh = RefreshContext(
            coordinates: snapshot.coordinates,
            refreshedAt: snapshot.timestamp
        )

        #expect(
            HomeView.shouldPerformLocationRefresh(
                lastRefreshContext: lastRefresh,
                snapshot: snapshot,
                force: false
            ) == false
        )
    }

    @Test("force refresh still bypasses duplicate suppression")
    func forceRefresh_bypassesDuplicateSuppression() {
        let snapshot = makeSnapshot(lat: 39.75, lon: -104.44, timestamp: 100)
        let lastRefresh = RefreshContext(
            coordinates: snapshot.coordinates,
            refreshedAt: snapshot.timestamp
        )

        #expect(
            HomeView.shouldPerformLocationRefresh(
                lastRefreshContext: lastRefresh,
                snapshot: snapshot,
                force: true
            )
        )
    }

    @Test("maps startup location acquisition states into loading location readiness")
    func readinessState_mapsLocationAcquisitionStates() {
        #expect(
            HomeView.readinessState(
                startupState: .idle,
                hasContext: false,
                hasResolvedLocalData: false,
                stormRisk: nil,
                severeRisk: nil,
                fireRisk: nil
            ) == .loadingLocation
        )
        #expect(
            HomeView.readinessState(
                startupState: .acquiringLocation,
                hasContext: false,
                hasResolvedLocalData: false,
                stormRisk: nil,
                severeRisk: nil,
                fireRisk: nil
            ) == .loadingLocation
        )
    }

    @Test("maps resolving context into local context readiness")
    func readinessState_mapsResolvingContext() {
        #expect(
            HomeView.readinessState(
                startupState: .resolvingContext,
                hasContext: false,
                hasResolvedLocalData: false,
                stormRisk: nil,
                severeRisk: nil,
                fireRisk: nil
            ) == .resolvingLocalContext
        )
    }

    @Test("maps ready state with missing local risks into loading local data")
    func readinessState_mapsReadyWithMissingRiskData() {
        #expect(
            HomeView.readinessState(
                startupState: .ready,
                hasContext: true,
                hasResolvedLocalData: false,
                stormRisk: .slight,
                severeRisk: nil,
                fireRisk: .elevated
            ) == .loadingLocalData
        )
    }

    @Test("maps completed local data attempt with missing risks into ready")
    func readinessState_mapsCompletedAttemptWithMissingRiskData() {
        #expect(
            HomeView.readinessState(
                startupState: .ready,
                hasContext: true,
                hasResolvedLocalData: true,
                stormRisk: nil,
                severeRisk: nil,
                fireRisk: nil
            ) == .ready
        )
    }

    @Test("maps failed startup into location unavailable readiness")
    func readinessState_mapsFailure() {
        #expect(
            HomeView.readinessState(
                startupState: .failed("location-unavailable"),
                hasContext: false,
                hasResolvedLocalData: false,
                stormRisk: nil,
                severeRisk: nil,
                fireRisk: nil
            ) == .locationUnavailable
        )
    }
}

@Suite("Home visible revision contract")
struct HomeVisibleRevisionTests {
    private let key = "h3:1|county:COC001|forecast:COZ001|fire:COZ201"

    @Test("a matching successful Day 1 core acknowledgment recovers a failed retained assessment", arguments: [false, true])
    @MainActor
    func day1CoreAcknowledgmentRecoversRetainedFailure(undated: Bool) throws {
        typealias Day1 = HomeVisibleRevision.Day1
        let now = Date(timeIntervalSince1970: 1_000)
        let source = SPCAcceptedDay1Convective(
            issued: undated ? nil : now - 100, valid: undated ? nil : now - 50, expires: undated ? nil : now + 50,
            acceptedAt: now - 10, stormCount: undated ? 0 : 1, severeCount: 0
        )
        let identity = try #require(source.source)
        let point = LocationSnapshot(
            coordinates: .init(latitude: 39, longitude: -104), timestamp: now - 5, accuracy: 5, h3Cell: 1
        )
        let request = Day1.Request(observation: point, revision: source.id)
        let failure = Day1.Evaluation(request: request, risk: nil)
        let risk = SPCDay1LocalRisk(
            revision: source.id, source: identity, acceptedAt: source.acceptedAt,
            storm: undated ? .allClear : .slight, severe: .allClear, latitude: 39, longitude: -104
        )
        let accepted = Day1.Accepted(observation: point, risk: risk)
        func select(
            _ request: Day1.Request?, _ evidence: Day1.Accepted?, at time: Date = now
        ) -> Day1 {
            .select(
                request: request, evaluation: failure,
                canAssess: source.isEffective(at: time, newlyAcceptedSource: nil), foreground: false,
                coreAcceptance: evidence?.applicable(to: source, at: time)
            )
        }

        #expect(select(request, nil) == .unavailable)
        #expect(select(request, accepted) == .current(risk))
        #expect(select(nil, accepted) == .unavailable)
        #expect(select(.init(observation: point, revision: UUID()), accepted) == .unavailable)
        let recapture = LocationSnapshot(
            coordinates: point.coordinates, timestamp: point.timestamp + 1, accuracy: point.accuracy, h3Cell: point.h3Cell
        )
        #expect(select(.init(observation: recapture, revision: source.id), accepted) == .unavailable)
        #expect(select(request, accepted, at: now - 11) == .unavailable)
        if !undated { #expect(select(request, accepted, at: now + 50) == .unavailable) }
    }

    @Test("Today uses one exact-point Day 1 readiness for both rows and the hero", arguments: [false, true], [false, true])
    @MainActor
    func day1Handoff(crossesCell: Bool, offline: Bool) throws {
        typealias Day1 = HomeVisibleRevision.Day1
        let old = record(at: 100, stormRisk: .slight)
        let previous = HomeVisibleRevision.derive(previous: nil, observed: old, projectionKey: key)
        let destination = LocationSnapshot(
            coordinates: .init(latitude: 39.00001, longitude: -104),
            timestamp: .init(timeIntervalSince1970: 110), accuracy: 5, h3Cell: crossesCell ? 2 : 1
        )
        let revision = UUID()
        let source = SpcMapSourceIdentity.forecast(issued: old.updatedAt, valid: old.updatedAt, expires: .distantFuture)
        let first = Day1.Request(observation: old.locationSnapshot, revision: revision)
        let next = Day1.Request(observation: destination, revision: revision)
        let priorRisk = SPCDay1LocalRisk(
            revision: revision, source: source, acceptedAt: old.updatedAt,
            storm: .slight, severe: .allClear, latitude: old.latitude, longitude: old.longitude
        )
        let replacementRisk = SPCDay1LocalRisk(
            revision: revision, source: source, acceptedAt: old.updatedAt,
            storm: .allClear, severe: .allClear, latitude: destination.coordinates.latitude, longitude: -104
        )
        func panel(_ day1: Day1, productResolving: Bool = false) -> PrimaryAwarenessPanel {
            let presentation = HomeView.presentationSnapshot(
                now: destination.timestamp, visibleRevision: previous, startupProjection: nil, currentContext: nil,
                pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: destination, day1: day1
            )
            return PrimaryAwarenessPanel(
                stormRisk: presentation.stormRisk, severeRisk: presentation.severeRisk, fireRisk: .clear,
                alerts: [], todayContentState: offline ? .degraded : .quietRefreshing,
                resolutionState: .init(
                    resolvingSections: [.fireRisk, .atmosphere], day1: presentation.day1,
                    isDay1ProductResolving: productResolving
                ),
                showsOfflineToken: offline, onOpenMapLayer: { _ in }, onOpenAlerts: {}
            )
        }
        let previousEvaluation = Day1.Evaluation(request: first, risk: priorRisk)
        #expect(Day1.select(request: first, evaluation: previousEvaluation, canAssess: true, foreground: true) == .current(priorRisk))
        let pending = panel(.select(request: next, evaluation: previousEvaluation, canAssess: true, foreground: true))
        #expect(pending.stormRisk == nil && pending.severeRisk == nil)
        #expect(pending.primaryState.source == .loading)
        #expect(pending.stormCardValue == "Getting risk…")
        #expect(pending.severeCardValue == "Getting risk…")

        let replacement = Day1.Evaluation(request: next, risk: replacementRisk)
        let current = panel(.select(request: next, evaluation: replacement, canAssess: true, foreground: true))
        #expect(current.primaryState == .quiet)
        #expect(current.stormRisk == .allClear && current.severeRisk == .allClear)
        let failed = Day1.select(
            request: next, evaluation: .init(request: next, risk: nil), canAssess: true, foreground: true
        )
        let terminal = panel(failed)
        #expect(terminal.primaryState == .unavailable)
        #expect(terminal.stormCardValue == "Unavailable")
        #expect(terminal.severeCardValue == "Unavailable")
        #expect(panel(failed, productResolving: true).primaryState.source == (offline ? .unavailable : .loading))
        #expect(Day1.select(request: next, evaluation: replacement, canAssess: false, foreground: true) == .unavailable)
        #expect(Day1.select(request: nil, evaluation: replacement, canAssess: true, foreground: true) == .unavailable)

        let newerSource = Day1.Request(observation: destination, revision: UUID())
        #expect(Day1.select(request: newerSource, evaluation: replacement, canAssess: true, foreground: true) == .pending)
        let wrongRevision = Day1.Evaluation(request: newerSource, risk: replacementRisk)
        #expect(Day1.select(request: newerSource, evaluation: wrongRevision, canAssess: true, foreground: true) == .unavailable)

        let undatedRisk = SPCDay1LocalRisk(
            revision: revision, source: .acceptedAllClear(at: old.updatedAt), acceptedAt: old.updatedAt,
            storm: .allClear, severe: .allClear, latitude: destination.coordinates.latitude, longitude: -104
        )
        let accepted = Day1.Accepted(observation: destination, risk: undatedRisk)
        #expect(Day1.select(request: next, evaluation: nil, canAssess: false, foreground: true, coreAcceptance: accepted)
                == .current(undatedRisk))
        let recapture = LocationSnapshot(
            coordinates: destination.coordinates, timestamp: destination.timestamp + 1,
            accuracy: destination.accuracy, h3Cell: destination.h3Cell
        )
        let stationary = Day1.Request(observation: recapture, revision: revision)
        #expect(Day1.select(
            request: stationary, evaluation: replacement, canAssess: true, foreground: true,
            stationaryEvidenceStart: destination.timestamp
        ) == .current(replacementRisk))
        #expect(Day1.select(
            request: stationary, evaluation: replacement, canAssess: true, foreground: true,
            stationaryEvidenceStart: recapture.timestamp
        ) == .pending)
        #expect(Day1.select(
            request: stationary, evaluation: nil, canAssess: false, foreground: true, coreAcceptance: accepted
        ) == .unavailable)

        if crossesCell && !offline {
            for (step, panel) in [("pending", pending), ("current", current), ("unavailable", terminal)] {
                let renderer = ImageRenderer(content: panel.frame(width: 360).padding().environment(\.colorScheme, .light))
                renderer.scale = 2
                let image = try #require(renderer.uiImage?.pngData())
                Attachment.record(image, named: "day1-\(step).png")
            }
        }
    }

    @Test @MainActor func initialFirePendingIsScopedToTheEligibleObservation() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let first = LocationSnapshot(
            coordinates: .init(latitude: 39, longitude: -105), timestamp: now - 10, accuracy: 5, h3Cell: 1
        )
        let next = LocationSnapshot(
            coordinates: .init(latitude: 39.00001, longitude: -105), timestamp: now, accuracy: 5, h3Cell: 1
        )
        var reassessment = HomeVisibleRevision.Fire.ForegroundReassessment()
        func fire(_ point: LocationSnapshot?, foreground: Bool = true) -> HomeVisibleRevision.Fire {
            .current(
                nil, point: point, source: nil, at: now, completed: reassessment.completed,
                isForegroundResolving: foreground && point.map(reassessment.isResolving) == true
            )
        }
        #expect(fire(first) == .resolving)
        let initialOffer = reassessment.begin(first)
        let initial = try #require(initialOffer)
        let pending = fire(first)
        reassessment.finish(initial, projection: nil)
        #expect(fire(first) == .terminalUnavailable)
        let unavailable = fire(first)
        _ = reassessment.begin(nil)
        let retryOffer = reassessment.begin(first)
        let retry = try #require(retryOffer)
        reassessment.finish(initial, projection: nil)
        #expect(fire(first) == .resolving)
        let replacementOffer = reassessment.begin(next)
        let replacement = try #require(replacementOffer)
        reassessment.finish(retry, projection: nil)
        #expect(fire(next) == .resolving)
        #expect(fire(next, foreground: false) == .point(nil))
        #expect(fire(nil) == .point(nil))
        reassessment.finish(replacement, projection: nil)
        #expect(fire(next) == .terminalUnavailable)

        func panel(
            for fire: HomeVisibleRevision.Fire, fireProductsResolving: Bool = false, offline: Bool = false
        ) -> PrimaryAwarenessPanel {
            let presentation = HomeView.presentationSnapshot(
                now: now, visibleRevision: nil, startupProjection: nil, currentContext: nil,
                pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: first, fire: fire
            )
            return PrimaryAwarenessPanel(
                stormRisk: .allClear, severeRisk: .allClear, fireRisk: presentation.fireRisk,
                alerts: [], todayContentState: .noCacheResolving,
                resolutionState: .init(
                    resolvingSections: [.conditions, .alerts, .fireRisk],
                    localFireAssessment: presentation.localFireAssessment,
                    isFireProductResolving: fireProductsResolving
                ),
                showsOfflineToken: offline, onOpenMapLayer: { _ in }, onOpenAlerts: {}
            )
        }
        #expect(panel(for: pending).fireValue == "Getting risk…")
        #expect(panel(for: pending).primaryState.source == .loading)
        #expect(panel(for: unavailable).fireValue == "Unavailable")
        #expect(panel(for: unavailable).primaryState.source == .unavailable)
        #expect(panel(for: unavailable, fireProductsResolving: true).fireValue == "Getting risk…")
        #expect(panel(for: unavailable, fireProductsResolving: true).primaryState.source == .loading)
        #expect(panel(for: pending, offline: true).fireValue == "Getting risk…")
        #expect(panel(for: unavailable, fireProductsResolving: true, offline: true).fireValue == "Unavailable")
    }

    @Test("repository observation promotes core only at an accepted core boundary")
    func observedRevisionPromotesAtomically() {
        let old = record(at: 100, stormRisk: .slight)
        let hotOnly = record(at: 200, acceptedWeather: false, acceptedRisks: false, acceptedAlerts: true)
        let enrichmentOnly = record(at: 300, acceptedWeather: false, acceptedRisks: false, acceptedEnrichment: true)
        let accepted = record(at: 400, stormRisk: .enhanced)

        let warm = HomeVisibleRevision.derive(previous: nil, observed: old, projectionKey: key)
        #expect(warm?.core == old)
        let alerts = HomeVisibleRevision.derive(previous: warm, observed: hotOnly, projectionKey: key)
        #expect(alerts?.core == old)
        #expect(alerts?.alerts == hotOnly)
        let enriched = HomeVisibleRevision.derive(previous: alerts, observed: enrichmentOnly, projectionKey: key)
        #expect(enriched?.core == old)
        #expect(enriched?.enrichment == enrichmentOnly)
        let promoted = HomeVisibleRevision.derive(previous: enriched, observed: accepted, projectionKey: key)
        #expect(promoted?.core == accepted)
        #expect(promoted?.stormRisk == .enhanced)
    }

    @Test("cold start, failed read, and location transition respect the visible context")
    func observedRevisionPreservesAcceptedContext() {
        let hotOnly = record(at: 100, acceptedWeather: false, acceptedRisks: false, acceptedAlerts: true)
        let accepted = record(at: 200, stormRisk: .slight)
        let otherKey = "h3:2|county:COC003|forecast:COZ002|fire:COZ202"
        let other = record(at: 300, key: otherKey, stormRisk: .enhanced)

        #expect(HomeVisibleRevision.derive(previous: nil, observed: nil, projectionKey: key) == nil)
        #expect(HomeVisibleRevision.derive(previous: nil, observed: hotOnly, projectionKey: key) == nil)
        let warm = HomeVisibleRevision.derive(previous: nil, observed: accepted, projectionKey: key)
        #expect(HomeVisibleRevision.derive(previous: warm, observed: nil, projectionKey: key) == warm)
        #expect(HomeVisibleRevision.derive(previous: warm, observed: accepted, projectionKey: otherKey) == nil)
        #expect(HomeVisibleRevision.derive(previous: warm, observed: other, projectionKey: otherKey)?.core == other)
        #expect(HomeVisibleRevision.derive(previous: nil, observed: accepted, projectionKey: accepted.projectionKey)?.core == accepted)
    }

    @Test(
        "accepted core replaces cache only after a coherent persistence acknowledgement",
        arguments: HomeVisiblePresentation.RefreshSource.allCases
    )
    func acceptedCorePromotesForEveryRefreshSource(source: HomeVisiblePresentation.RefreshSource) {
        let cached = record(at: 100, stormRisk: .slight)
        let accepted = record(at: 200)
        let attemptID = UUID()
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(cached))
        state.apply(.refreshStarted(id: attemptID, source: source, projectionKey: key))

        #expect(state.phase == .cachedRefreshing)
        #expect(state.revision?.core == cached)
        #expect(state.refreshSource == source)

        state.apply(.coreAccepted(.init(record: accepted, riskProfileChange: nil), .init(weather: .some(nil))))
        #expect(state.revision?.core == accepted)
        #expect(state.isRefreshing)
        state.apply(.refreshFinished(id: attemptID))
        #expect(state.phase == .current)
    }

    @Test("accepted risk replacement is atomic and remains visible after refresh failure")
    func acceptedRiskReplacementRemainsAtomic() {
        let cached = record(at: 100, stormRisk: .slight)
        let replacement = record(at: 200, stormRisk: .enhanced)
        let attemptID = UUID()
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(cached))
        state.apply(.refreshStarted(id: attemptID, source: .manual, projectionKey: key))

        #expect(state.revision?.stormRisk == .slight)
        #expect(state.phase == .cachedRefreshing)
        state.apply(.coreAccepted(
            .init(record: replacement, riskProfileChange: nil),
            .init(weather: .some(nil))
        ))
        #expect(state.revision?.stormRisk == .enhanced)
        #expect(state.revision?.core == replacement)
        #expect(state.phase == .cachedRefreshing)

        state.apply(.failed(id: attemptID))
        #expect(state.phase == .failureWithCache)
        #expect(state.revision?.stormRisk == .enhanced)
    }

    @Test("location transition uses only matching accepted content and distinguishes empty from failure")
    func locationTransitionRequiresMatchingAcceptedContent() {
        let old = record(at: 100, stormRisk: .slight)
        let newKey = "h3:2|county:COC003|forecast:COZ002|fire:COZ202"
        let matching = record(at: 200, key: newKey, stormRisk: .enhanced)
        let empty = record(
            at: 300,
            key: newKey,
            acceptedWeather: true,
            acceptedRisks: true,
            acceptedAlerts: true
        )
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(old))
        state.apply(.contextChanged(projectionKey: newKey))
        #expect(state.revision == nil)
        #expect(state.phase == .noCacheResolving)

        state.apply(.persistedFallback(old))
        #expect(state.revision == nil)
        state.apply(.persistedFallback(matching))
        #expect(state.revision?.stormRisk == .enhanced)
        #expect(state.phase == .current)

        state.apply(.contextChanged(projectionKey: newKey))
        state.apply(.coreAccepted(
            .init(record: empty, riskProfileChange: nil),
            .init(weather: .some(nil))
        ))
        #expect(state.phase == .authoritativeEmpty)
        let attemptID = UUID()
        state.apply(.refreshStarted(id: attemptID, source: .manual, projectionKey: newKey))
        state.apply(.failed(id: attemptID))
        #expect(state.phase == .failureWithCache)
        #expect(state.revision?.isAuthoritativelyEmpty == true)
    }

    @Test("a hot alert prime cannot certify or replace the core revision")
    func hotPrimeCannotCertifyCore() {
        let cached = record(at: 100, stormRisk: .slight)
        let alertPrime = record(at: 200, acceptedAlerts: true)
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(cached))
        state.apply(.coreAccepted(
            .init(record: alertPrime, riskProfileChange: nil),
            .init(hotAlerts: (alerts: [], mesos: []))
        ))
        #expect(state.revision?.core == cached)

        state.apply(.alertsAccepted(alertPrime))
        #expect(state.revision?.core == cached)
        #expect(state.revision?.alerts == alertPrime)
        state.apply(.persistedFallback(alertPrime))
        #expect(state.revision?.core == cached)

        var noCore = HomeVisiblePresentation(contextKey: key)
        noCore.apply(.persistedFallback(record(
            at: 100,
            acceptedWeather: false,
            acceptedRisks: false,
            acceptedAlerts: true
        )))
        noCore.apply(.alertsAccepted(alertPrime))
        #expect(noCore.revision == nil)
        #expect(noCore.phase == .noCacheResolving)
    }

    @Test("a same-context attempt preserves cache through failure and rejection")
    func sameContextFailuresPreserveCache() {
        let cached = record(at: 100, stormRisk: .slight)
        let failedAttempt = UUID()
        let rejectedAttempt = UUID()
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(cached))
        state.apply(.refreshStarted(id: failedAttempt, source: .manual, projectionKey: key))
        state.apply(.failed(id: failedAttempt))
        #expect(state.phase == .failureWithCache)
        #expect(state.revision?.core == cached)

        state.apply(.refreshStarted(id: rejectedAttempt, source: .timer, projectionKey: key))
        state.apply(.rejected(id: rejectedAttempt))
        #expect(state.phase == .failureWithCache)
        #expect(state.revision?.core == cached)
    }

    @Test("location changes reject prior location content and late old-context acceptance")
    func locationChangeRejectsOldContext() {
        let old = record(at: 100, stormRisk: .slight)
        let newKey = "h3:2|county:COC003|forecast:COZ002|fire:COZ202"
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(old))
        state.apply(.contextChanged(projectionKey: newKey))
        #expect(state.revision == nil)
        #expect(state.phase == .noCacheResolving)

        state.apply(.coreAccepted(.init(record: old, riskProfileChange: nil), .init(weather: .some(nil))))
        state.apply(.persistedFallback(old))
        #expect(state.revision == nil)

        let new = record(at: 150, key: newKey, stormRisk: .slight)
        state.apply(.persistedFallback(new))
        #expect(state.revision?.core == new)
    }

    @Test("accepted empty requires all core and alert acceptance markers")
    func emptyIsDistinctFromUnloadedAndFailure() {
        var state = HomeVisiblePresentation(contextKey: key)
        #expect(state.phase == .noCacheResolving)
        state.apply(.persistedFallback(record(at: 100, acceptedWeather: true, acceptedRisks: false)))
        #expect(state.phase == .current)
        let empty = record(at: 200, acceptedWeather: true, acceptedRisks: true, acceptedAlerts: true)
        state.apply(.coreAccepted(.init(record: empty, riskProfileChange: nil), .init(weather: .some(nil))))
        #expect(state.phase == .authoritativeEmpty)
        let attemptID = UUID()
        state.apply(.refreshStarted(id: attemptID, source: .manual, projectionKey: key))
        state.apply(.failed(id: attemptID))
        #expect(state.phase == .failureWithCache)
    }

    @Test("older accepted core and fallback cannot replace a newer same-context revision")
    func olderCoreCannotReplaceNewerCore() {
        let newer = record(at: 200, stormRisk: .slight)
        let older = record(at: 100)
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.coreAccepted(.init(record: newer, riskProfileChange: nil), .init(weather: .some(nil))))
        state.apply(.coreAccepted(.init(record: older, riskProfileChange: nil), .init(weather: .some(nil))))
        state.apply(.persistedFallback(older))
        #expect(state.revision?.core == newer)
    }

    @Test("late terminal events from an old context cannot change the current attempt")
    func lateAttemptCannotChangeNewContext() {
        let oldAttempt = UUID()
        let newAttempt = UUID()
        let newKey = "h3:2|county:COC003|forecast:COZ002|fire:COZ202"
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.refreshStarted(id: oldAttempt, source: .foregroundActivate, projectionKey: key))
        state.apply(.contextChanged(projectionKey: newKey))
        state.apply(.refreshStarted(id: oldAttempt, source: .foregroundActivate, projectionKey: key))
        #expect(state.activeAttemptID == nil)
        state.apply(.refreshStarted(id: newAttempt, source: .manual, projectionKey: newKey))

        state.apply(.refreshFinished(id: oldAttempt))
        state.apply(.failed(id: oldAttempt))
        state.apply(.rejected(id: oldAttempt))
        state.apply(.offline(id: oldAttempt))
        #expect(state.isRefreshing)
        #expect(state.refreshSource == .manual)
        #expect(state.activeAttemptID == newAttempt)
        #expect(state.phase == .noCacheResolving)

        state.apply(.refreshFinished(id: newAttempt))
        #expect(state.isRefreshing == false)
        #expect(state.activeAttemptID == nil)
    }

    @Test("optional enrichment and alerts cannot change accepted core risk")
    func enrichmentDoesNotChangeCore() {
        let core = record(at: 100, stormRisk: .slight)
        let enriched = record(at: 200, acceptedAlerts: true, acceptedEnrichment: true)
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(core))
        state.apply(.enrichmentAccepted(enriched))
        state.apply(.alertsAccepted(enriched))
        #expect(state.revision?.stormRisk == .slight)
        #expect(state.revision?.core == core)
        #expect(state.revision?.enrichment == enriched)
    }

    @Test("offline, unavailable location, and unavailable persistence remain distinct")
    func availabilityStates() {
        let cached = record(at: 100, stormRisk: .slight)
        let attemptID = UUID()
        var state = HomeVisiblePresentation(contextKey: key)
        state.apply(.persistedFallback(cached))
        state.apply(.connectivityChanged(isOffline: true))
        #expect(state.phase == .staleOffline)
        state.apply(.connectivityChanged(isOffline: false))
        #expect(state.phase == .current)
        state.apply(.refreshStarted(id: attemptID, source: .manual, projectionKey: key))
        state.apply(.offline(id: attemptID))
        #expect(state.phase == .staleOffline)
        #expect(state.revision?.core == cached)
        let recoveryAttempt = UUID()
        state.apply(.refreshStarted(id: recoveryAttempt, source: .timer, projectionKey: key))
        state.apply(.persistenceUnavailable(projectionKey: key))
        #expect(state.phase == .persistenceUnavailable)
        #expect(state.revision?.core == cached)
        state.apply(.persistenceRecovered(projectionKey: "other-location"))
        #expect(state.phase == .persistenceUnavailable)
        state.apply(.persistenceRecovered(projectionKey: key))
        state.apply(.refreshFinished(id: recoveryAttempt))
        #expect(state.phase == .current)
        #expect(state.revision?.core == cached)
        state.apply(.locationUnavailable)
        #expect(state.phase == .locationUnavailable)
        #expect(state.revision == nil)

        var unresolved = HomeVisiblePresentation()
        unresolved.apply(.persistenceUnavailable(projectionKey: nil))
        #expect(unresolved.phase == .persistenceUnavailable)
        unresolved.apply(.persistenceRecovered(projectionKey: nil))
        #expect(unresolved.phase == .noCacheResolving)
    }

    private func record(
        at timestamp: TimeInterval,
        key projectionKey: String? = nil,
        stormRisk: StormRiskLevel? = nil,
        acceptedWeather: Bool = true,
        acceptedRisks: Bool = true,
        acceptedAlerts: Bool = false,
        acceptedEnrichment: Bool = false
    ) -> HomeProjectionRecord {
        let date = Date(timeIntervalSince1970: timestamp)
        return HomeProjectionRecord(
            id: UUID(),
            projectionKey: projectionKey ?? key,
            latitude: 39,
            longitude: -104,
            h3Cell: 1,
            countyCode: "COC001",
            forecastZone: "COZ001",
            fireZone: "COZ201",
            placemarkSummary: nil,
            timeZoneId: "America/Denver",
            locationTimestamp: date,
            createdAt: date,
            updatedAt: date,
            lastViewedAt: date,
            weather: nil,
            stormRisk: stormRisk,
            severeRisk: nil,
            fireRisk: nil,
            activeAlerts: [],
            activeMesos: [],
            lastHotAlertsLoadAt: acceptedAlerts ? date : nil,
            lastSlowProductsLoadAt: acceptedRisks ? date : nil,
            lastWeatherLoadAt: acceptedWeather ? date : nil,
            lastAirQualityLoadAt: acceptedEnrichment ? date : nil
        )
    }
}


@Suite("HomeView Projection Launch")
@MainActor
struct HomeViewProjectionLaunchTests {
    @Test("cached launch prefers the projection for the current resolved context")
    func cachedLaunch_prefersCurrentContextProjection() {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let matching = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let newerFallback = makeProjectionRecord(
            context: makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200"),
            updatedAt: Date(timeIntervalSince1970: 200)
        )

        let selected = HomeView.selectProjection(
            from: [newerFallback, matching],
            currentContext: currentContext
        )

        #expect(selected == matching)
    }

    @Test("launch falls back to the newest cached projection while context is still resolving")
    func cachedLaunch_fallsBackToLatestProjectionWhileContextUnavailable() {
        let older = makeProjectionRecord(
            context: makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214"),
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let newer = makeProjectionRecord(
            context: makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200"),
            updatedAt: Date(timeIntervalSince1970: 200)
        )

        let selected = HomeView.selectProjection(
            from: [older, newer],
            currentContext: nil
        )

        #expect(selected == newer)
    }

    @Test("bootstrap loading stays visible until a cached projection exists")
    func bootstrapLoading_requiresCachedProjection() {
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .loadingLocalData,
                isRefreshInFlight: false,
                hasProjection: false
            )
        )
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .loadingLocalData,
                isRefreshInFlight: false,
                hasProjection: true
            ) == false
        )
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .locationUnavailable,
                isRefreshInFlight: false,
                hasProjection: false
            ) == false
        )
    }

    @Test("bootstrap loading remains visible with no cache during active refresh even when readiness is ready")
    func bootstrapLoading_noCacheActiveRefresh() {
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .ready,
                isRefreshInFlight: true,
                hasProjection: false
            )
        )
    }

    @Test("bootstrap loading hides when no cache is present but readiness is ready and refresh is idle")
    func bootstrapLoading_noCacheReadyIdle() {
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .ready,
                isRefreshInFlight: false,
                hasProjection: false
            ) == false
        )
    }

    @Test("bootstrap loading stays hidden while cached projection is available during active refresh")
    func bootstrapLoading_cacheActiveRefresh() {
        #expect(
            HomeView.showsBootstrapLoading(
                readinessState: .loadingLocalData,
                isRefreshInFlight: true,
                hasProjection: true
            ) == false
        )
    }

    @Test("storm setup selection prefers the current projection until a matching pipeline value exists")
    func stormSetupSelection_prefersCurrentProjectionUntilMatchingPipelineExists() {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let stormSetup = makeStormSetupDTO(h3Cell: currentContext.h3Cell, expiresAt: Date(timeIntervalSince1970: 500))
        let projection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100),
            stormSetup: stormSetup
        )

        let selected = HomeView.selectStormSetup(
            projection: projection,
            currentContext: currentContext,
            pipelineValue: nil,
            pipelineRefreshKey: nil,
            now: Date(timeIntervalSince1970: 200)
        )

        #expect(selected == stormSetup)
    }

    @Test("storm setup selection prefers a matching pipeline value and falls back to the projection when needed")
    func stormSetupSelection_prefersMatchingPipelineAndFallsBackToProjection() {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let projectionStormSetup = makeStormSetupDTO(
            h3Cell: currentContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "projection guidance"
        )
        let pipelineStormSetup = makeStormSetupDTO(
            h3Cell: currentContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 600),
            summary: "pipeline guidance"
        )
        let projection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100),
            stormSetup: projectionStormSetup
        )

        let selectedPipeline = HomeView.selectStormSetup(
            projection: projection,
            currentContext: currentContext,
            pipelineValue: pipelineStormSetup,
            pipelineRefreshKey: currentContext.refreshKey,
            now: Date(timeIntervalSince1970: 200)
        )
        #expect(selectedPipeline == pipelineStormSetup)

        let selectedFallback = HomeView.selectStormSetup(
            projection: projection,
            currentContext: currentContext,
            pipelineValue: nil,
            pipelineRefreshKey: currentContext.refreshKey,
            now: Date(timeIntervalSince1970: 200)
        )
        #expect(selectedFallback == projectionStormSetup)
    }

    @Test("storm setup selection rejects wrong refresh keys, h3 mismatches, and expired guidance")
    func stormSetupSelection_rejectsWrongKeyH3MismatchAndExpiredGuidance() {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let otherContext = makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200")
        let validStormSetup = makeStormSetupDTO(h3Cell: currentContext.h3Cell, expiresAt: Date(timeIntervalSince1970: 500))
        let wrongH3StormSetup = makeStormSetupDTO(h3Cell: otherContext.h3Cell, expiresAt: Date(timeIntervalSince1970: 500))
        let expiredStormSetup = makeStormSetupDTO(h3Cell: currentContext.h3Cell, expiresAt: Date(timeIntervalSince1970: 150))
        let projection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100),
            stormSetup: validStormSetup
        )
        let expiredProjection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 50),
            stormSetup: expiredStormSetup
        )

        #expect(
            HomeView.selectStormSetup(
                projection: projection,
                currentContext: currentContext,
                pipelineValue: validStormSetup,
                pipelineRefreshKey: otherContext.refreshKey,
                now: Date(timeIntervalSince1970: 200)
            ) == validStormSetup
        )

        #expect(
            HomeView.selectStormSetup(
                projection: projection,
                currentContext: currentContext,
                pipelineValue: wrongH3StormSetup,
                pipelineRefreshKey: currentContext.refreshKey,
                now: Date(timeIntervalSince1970: 200)
            ) == validStormSetup
        )

        #expect(
            HomeView.selectStormSetup(
                projection: expiredProjection,
                currentContext: currentContext,
                pipelineValue: expiredStormSetup,
                pipelineRefreshKey: currentContext.refreshKey,
                now: Date(timeIntervalSince1970: 150)
            ) == nil
        )

        #expect(
            HomeView.selectStormSetup(
                projection: projection,
                currentContext: currentContext,
                pipelineValue: nil,
                pipelineRefreshKey: nil,
                now: Date(timeIntervalSince1970: 200)
            ) == validStormSetup
        )

        let otherProjection = makeProjectionRecord(
            context: otherContext,
            updatedAt: Date(timeIntervalSince1970: 200),
            stormSetup: nil
        )
        #expect(
            HomeView.selectStormSetup(
                projection: otherProjection,
                currentContext: currentContext,
                pipelineValue: nil,
                pipelineRefreshKey: nil,
                now: Date(timeIntervalSince1970: 200)
            ) == nil
        )
    }

    @Test("storm setup selection uses newest startup projection safely when no context exists")
    func stormSetupSelection_usesNewestStartupProjectionWithoutContext() {
        let older = makeProjectionRecord(
            context: makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214"),
            updatedAt: Date(timeIntervalSince1970: 100),
            stormSetup: makeStormSetupDTO(h3Cell: 111, expiresAt: Date(timeIntervalSince1970: 500))
        )
        let newer = makeProjectionRecord(
            context: makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200"),
            updatedAt: Date(timeIntervalSince1970: 200),
            stormSetup: makeStormSetupDTO(h3Cell: 222, expiresAt: Date(timeIntervalSince1970: 600))
        )

        let selected = HomeView.selectStormSetup(
            projection: newer,
            currentContext: nil,
            pipelineValue: nil,
            pipelineRefreshKey: nil,
            now: Date(timeIntervalSince1970: 250)
        )

        #expect(selected == newer.stormSetup)
        #expect(
            HomeView.selectStormSetup(
                projection: older,
                currentContext: nil,
                pipelineValue: nil,
                pipelineRefreshKey: nil,
                now: Date(timeIntervalSince1970: 250)
            ) == older.stormSetup
        )
    }

    @Test("location time zone resolution falls back deterministically")
    func locationTimeZoneResolution_fallsBackDeterministically() {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let projection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100),
            timeZoneId: "Invalid/TimeZone"
        )
        let fallback = TimeZone(secondsFromGMT: 0)!
        let selected = HomeView.resolveLocationTimeZone(
            selectedProjection: projection,
            currentContext: currentContext,
            newestStartupProjection: nil,
            fallback: fallback
        )

        #expect(selected.identifier == currentContext.grid.timeZoneId)

        let startupProjection = makeProjectionRecord(
            context: makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200"),
            updatedAt: Date(timeIntervalSince1970: 200),
            timeZoneId: "America/Chicago"
        )
        let startupSelected = HomeView.resolveLocationTimeZone(
            selectedProjection: nil,
            currentContext: nil,
            newestStartupProjection: startupProjection,
            fallback: fallback
        )
        #expect(startupSelected.identifier == "America/Chicago")

        let fallbackSelected = HomeView.resolveLocationTimeZone(
            selectedProjection: nil,
            currentContext: nil,
            newestStartupProjection: makeProjectionRecord(
                context: currentContext,
                updatedAt: Date(timeIntervalSince1970: 100),
                timeZoneId: "Invalid/TimeZone"
            ),
            fallback: fallback
        )
        #expect(fallbackSelected == fallback)
    }

    @Test("storm setup settings schedule only qualifying enablement transitions")
    func stormSetupSettings_scheduleOnlyQualifyingEnablementTransitions() {
        let preferences = StormSetupPreferences(stormSetupEnabled: false, detailedIngredientsEnabled: true)
        #expect(preferences.effectiveDetailedIngredientsEnabled == false)

        let cases: [(String, StormSetupPreferences, StormSetupPreferences, Bool, Bool, Bool, Bool)] = [
            ("Storm Setup enable with context", .init(), .init(stormSetupEnabled: true), true, false, false, true),
            (
                "Storm Setup re-enable preserves stored Detailed Ingredients",
                .init(detailedIngredientsEnabled: true),
                .init(stormSetupEnabled: true, detailedIngredientsEnabled: true),
                true,
                false,
                false,
                true
            ),
            ("Storm Setup enable without context", .init(), .init(stormSetupEnabled: true), false, false, false, false),
            ("Storm Setup disable", .init(stormSetupEnabled: true), .init(), true, false, false, false),
            ("unchanged Storm Setup", .init(stormSetupEnabled: true), .init(stormSetupEnabled: true), true, false, false, false),
            (
                "Detailed Ingredients enable with Storm Setup",
                .init(stormSetupEnabled: true),
                .init(stormSetupEnabled: true, detailedIngredientsEnabled: true),
                true,
                false,
                false,
                true
            ),
            (
                "Detailed Ingredients enable without Storm Setup",
                .init(),
                .init(detailedIngredientsEnabled: true),
                true,
                false,
                false,
                false
            ),
            (
                "Detailed Ingredients disable",
                .init(stormSetupEnabled: true, detailedIngredientsEnabled: true),
                .init(stormSetupEnabled: true),
                true,
                false,
                false,
                false
            ),
            ("preview mode", .init(), .init(stormSetupEnabled: true), true, true, false, false),
            ("static UI-test mode", .init(), .init(stormSetupEnabled: true), true, false, true, false)
        ]

        for (name, previous, current, hasContext, isPreview, isStaticTest, expected) in cases {
            #expect(
                HomeView.shouldScheduleStormSetupSettingsRefresh(
                    previousPreferences: previous,
                    currentPreferences: current,
                    hasCurrentLocationContext: hasContext,
                    isPreviewMode: isPreview,
                    isUITestStaticMode: isStaticTest
                ) == expected,
                "\\(name)"
            )
        }
    }
}

extension HomeViewProjectionLaunchTests {
    @Test("newer unnamed current observation hides cached name before weather acceptance")
    func unnamedCurrentCaptureDoesNotReviveCachedName() {
        let a = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let weather = SummaryWeather(temperature: .init(value: 75, unit: .fahrenheit), symbolName: "sun.max",
            conditionText: "Clear", asOf: .init(timeIntervalSince1970: 200),
            dewPoint: .init(value: 50, unit: .fahrenheit), humidity: 0.4,
            windSpeed: .init(value: 5, unit: .milesPerHour), windGust: nil, windDirection: "N",
            pressure: .init(value: 30, unit: .inchesOfMercury), pressureTrend: "steady", visibility: nil)
        let cached = makeProjectionRecord(context: a, updatedAt: .init(timeIntervalSince1970: 200), weather: weather)
        let visible = HomeVisibleRevision.derive(previous: nil, observed: cached, projectionKey: cached.projectionKey)
        let b = LocationContext(snapshot: .init(
            coordinates: .init(latitude: a.snapshot.coordinates.latitude + 0.0001, longitude: a.snapshot.coordinates.longitude),
            timestamp: a.snapshot.timestamp.addingTimeInterval(1), accuracy: a.snapshot.accuracy,
            placemarkSummary: nil, h3Cell: a.h3Cell), h3Cell: a.h3Cell, grid: a.grid)
        func presentation(_ context: LocationContext, revision: HomeVisibleRevision? = nil) -> HomeView.HomePresentationSnapshot {
            .init(visibleRevision: revision ?? visible, newestStartupProjection: cached, currentContext: context,
                pipelineSnap: nil, pipelineStormRisk: nil, pipelineSevereRisk: nil, pipelineFireRisk: nil,
                pipelineWeather: nil, pipelineAirQuality: nil, pipelineMesos: [], pipelineAlerts: [],
                resolvedLocationScopedRefreshKey: nil, alertSnapshotRefreshKey: nil, pipelineStormSetup: nil,
                pipelineStormSetupCurrentResponse: nil, stormSetupRefreshKey: nil, isUITestStaticMode: false, now: .now)
        }
        var unnamedA = a.snapshot
        unnamedA.placemarkSummary = nil
        #expect(presentation(.init(snapshot: unnamedA, h3Cell: a.h3Cell, grid: a.grid)).locationDisplayName == "Bennett, CO")
        let waiting = presentation(b)
        #expect(waiting.locationSnapshot?.placemarkSummary == "Bennett, CO")
        #expect(SummaryView.locationStatusText(snapshot: waiting.locationSnapshot, readinessState: .ready,
                                             displayName: waiting.locationDisplayName) == "Current location")
        #expect(waiting.projection == cached)
        #expect(waiting.weather == weather)
        #expect(waiting.locationSnapshot?.timestamp == a.snapshot.timestamp)
        var namedB = b.snapshot
        namedB.placemarkSummary = "City B"
        let current = LocationContext(snapshot: namedB, h3Cell: b.h3Cell, grid: b.grid)
        #expect(presentation(current).locationDisplayName == "City B")
        let namedRecord = makeProjectionRecord(context: current, updatedAt: cached.updatedAt, weather: weather)
        let namedRevision = HomeVisibleRevision.derive(previous: visible, observed: namedRecord, projectionKey: cached.projectionKey)
        #expect(presentation(a, revision: namedRevision).locationDisplayName == "City B")
        #expect(namedRevision?.core == cached)
    }

    @Test("newer unnamed accepted capture retires the old name until its own enrichment arrives")
    func acceptedUnnamedCaptureRetiresPriorDisplayName() {
        let a = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let weather = SummaryWeather(temperature: .init(value: 75, unit: .fahrenheit), symbolName: "sun.max",
            conditionText: "Clear", asOf: .init(timeIntervalSince1970: 201),
            dewPoint: .init(value: 50, unit: .fahrenheit), humidity: 0.4,
            windSpeed: .init(value: 5, unit: .milesPerHour), windGust: nil, windDirection: "N",
            pressure: .init(value: 30, unit: .inchesOfMercury), pressureTrend: "steady", visibility: nil)
        let recordA = makeProjectionRecord(context: a, updatedAt: .init(timeIntervalSince1970: 200))
        let acceptedA = HomeVisibleRevision.derive(previous: nil, observed: recordA, projectionKey: recordA.projectionKey)
        let snapshotB = LocationSnapshot(coordinates: a.snapshot.coordinates,
            timestamp: a.snapshot.timestamp.addingTimeInterval(1), accuracy: a.snapshot.accuracy,
            placemarkSummary: nil, h3Cell: a.h3Cell)
        let b = LocationContext(snapshot: snapshotB, h3Cell: a.h3Cell, grid: a.grid)
        let recordB = makeProjectionRecord(context: b, updatedAt: .init(timeIntervalSince1970: 201), weather: weather)
        let acceptedB = HomeVisibleRevision.derive(previous: acceptedA, observed: recordB, projectionKey: recordB.projectionKey)
        func presentation(_ revision: HomeVisibleRevision?) -> HomeView.HomePresentationSnapshot {
            .init(visibleRevision: revision, newestStartupProjection: recordB, currentContext: nil,
                pipelineSnap: nil, pipelineStormRisk: nil, pipelineSevereRisk: nil, pipelineFireRisk: nil,
                pipelineWeather: nil, pipelineAirQuality: nil, pipelineMesos: [], pipelineAlerts: [],
                resolvedLocationScopedRefreshKey: nil, alertSnapshotRefreshKey: nil, pipelineStormSetup: nil,
                pipelineStormSetupCurrentResponse: nil, stormSetupRefreshKey: nil, isUITestStaticMode: false, now: .now)
        }
        let interim = presentation(acceptedB)
        #expect(acceptedB?.core == recordB)
        #expect(interim.locationDisplayName == nil)
        #expect(SummaryView.locationStatusText(snapshot: interim.locationSnapshot, readinessState: .ready,
                                             displayName: interim.locationDisplayName) == "Current location")
        let stale = HomeVisibleRevision.derive(previous: acceptedB, observed: recordA, projectionKey: recordB.projectionKey)
        #expect(presentation(stale).locationDisplayName == nil)
        var namedB = snapshotB
        namedB.placemarkSummary = "City B"
        let enriched = makeProjectionRecord(context: .init(snapshot: namedB, h3Cell: b.h3Cell, grid: b.grid),
            updatedAt: recordB.updatedAt, weather: weather)
        let named = HomeVisibleRevision.derive(previous: stale, observed: enriched, projectionKey: recordB.projectionKey)
        #expect(presentation(named).locationDisplayName == "City B")
        #expect(named?.core == recordB)
        #expect(presentation(named).weather == weather)
        #expect(presentation(named).locationSnapshot?.timestamp == snapshotB.timestamp)
    }

    @Test("late placemark reaches Today without promoting a new weather revision")
    func latePlacemarkReachesPresentation() {
        let named = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        var snapshot = named.snapshot
        snapshot.placemarkSummary = nil
        let unresolved = LocationContext(snapshot: snapshot, h3Cell: named.h3Cell, grid: named.grid)
        let accepted = makeProjectionRecord(context: unresolved, updatedAt: Date(timeIntervalSince1970: 200))
        let revision = HomeVisibleRevision(core: accepted, alerts: nil, enrichment: nil)
        func presentation(_ context: LocationContext?, visible: HomeVisibleRevision? = nil) -> HomeView.HomePresentationSnapshot {
            .init(visibleRevision: visible ?? revision, newestStartupProjection: accepted, currentContext: context,
                pipelineSnap: nil, pipelineStormRisk: nil, pipelineSevereRisk: nil, pipelineFireRisk: nil,
                pipelineWeather: nil, pipelineAirQuality: nil, pipelineMesos: [], pipelineAlerts: [],
                resolvedLocationScopedRefreshKey: nil, alertSnapshotRefreshKey: nil, pipelineStormSetup: nil,
                pipelineStormSetupCurrentResponse: nil, stormSetupRefreshKey: nil, isUITestStaticMode: false, now: .now)
        }
        #expect(presentation(unresolved).locationSnapshot?.placemarkSummary == nil)
        #expect(presentation(named).locationSnapshot?.placemarkSummary == "Bennett, CO")
        #expect(presentation(named).projection == accepted)
        #expect(presentation(named).weather == revision.weather)
        let newerSnapshot = LocationSnapshot(coordinates: named.snapshot.coordinates,
            timestamp: named.snapshot.timestamp.addingTimeInterval(1), accuracy: named.snapshot.accuracy,
            placemarkSummary: "New City", h3Cell: named.h3Cell)
        let newer = LocationContext(snapshot: newerSnapshot, h3Cell: named.h3Cell, grid: named.grid)
        #expect(presentation(newer).locationSnapshot?.placemarkSummary == nil)
        #expect(presentation(newer).locationDisplayName == "New City")
        #expect(presentation(newer).locationSnapshot?.timestamp == accepted.locationTimestamp)
        let observed = makeProjectionRecord(context: newer, updatedAt: accepted.updatedAt)
        let derived = HomeVisibleRevision.derive(previous: revision, observed: observed, projectionKey: accepted.projectionKey)
        #expect(derived?.core == accepted)
        #expect(presentation(nil, visible: derived).locationDisplayName == "New City")
        #expect(presentation(nil, visible: derived).weather == revision.weather)
        let older = makeProjectionRecord(context: named, updatedAt: accepted.updatedAt)
        let outOfOrder = HomeVisibleRevision.derive(previous: derived, observed: older, projectionKey: accepted.projectionKey)
        #expect(outOfOrder?.locationDisplay?.placemarkSummary == "New City")
        for wrong in [makeContext(h3Cell: 222, countyCode: "COC005", fireZone: "COZ214"),
                      makeContext(h3Cell: 111, countyCode: "COC999", fireZone: "COZ214"),
                      makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ999")] {
            #expect(presentation(wrong).locationDisplayName == nil)
        }
    }

}

    private func makeContext(
        h3Cell: Int64,
        countyCode: String,
        fireZone: String
    ) -> LocationContext {
        let snapshot = LocationSnapshot(
            coordinates: .init(latitude: 39.75, longitude: -104.44),
            timestamp: Date(timeIntervalSince1970: 100),
            accuracy: 25,
            placemarkSummary: "Bennett, CO",
            h3Cell: h3Cell
        )
        let grid = GridPointSnapshot(
            nwsId: "BOU/10,20",
            latitude: 39.75,
            longitude: -104.44,
            gridId: "BOU",
            gridX: 10,
            gridY: 20,
            forecastURL: nil,
            forecastHourlyURL: nil,
            forecastGridDataURL: nil,
            observationStationsURL: nil,
            city: "Bennett",
            state: "CO",
            timeZoneId: "America/Denver",
            radarStationId: nil,
            forecastZone: "COZ038",
            countyCode: countyCode,
            fireZone: fireZone,
            countyLabel: "Arapahoe",
            fireZoneLabel: "Front Range"
        )
        return LocationContext(snapshot: snapshot, h3Cell: h3Cell, grid: grid)
    }

    private func makeProjectionRecord(
        context: LocationContext,
        updatedAt: Date,
        weather: SummaryWeather? = nil,
        stormSetup: StormSetupDTO? = nil,
        airQuality: AirQualityCurrentResponse? = nil,
        timeZoneId: String? = nil,
        activeAlerts: [AlertDTO] = [],
        activeMesos: [MdDTO] = []
    ) -> HomeProjectionRecord {
        HomeProjectionRecord(
            id: UUID(),
            projectionKey: HomeProjection.projectionKey(for: context),
            latitude: context.snapshot.coordinates.latitude,
            longitude: context.snapshot.coordinates.longitude,
            h3Cell: context.h3Cell,
            countyCode: context.grid.countyCode ?? "",
            forecastZone: context.grid.forecastZone,
            fireZone: context.grid.fireZone ?? "",
            placemarkSummary: context.snapshot.placemarkSummary,
            timeZoneId: timeZoneId ?? context.grid.timeZoneId,
            locationTimestamp: context.snapshot.timestamp,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            lastViewedAt: updatedAt,
            weather: weather,
            stormRisk: nil,
            severeRisk: nil,
            fireRisk: nil,
            activeAlerts: activeAlerts,
            activeMesos: activeMesos,
            lastHotAlertsLoadAt: updatedAt,
            lastSlowProductsLoadAt: updatedAt,
            lastWeatherLoadAt: updatedAt,
            airQuality: airQuality,
            lastAirQualityLoadAt: airQuality == nil ? nil : updatedAt,
            stormSetup: stormSetup,
            lastStormSetupLoadAt: stormSetup == nil ? nil : updatedAt
        )
    }

    

    

    private func makeStormSetupDTO(
        h3Cell: Int64,
        expiresAt: Date,
        summary: String = "guidance"
    ) -> StormSetupDTO {
        StormSetupDTO(
            h3Cell: h3Cell,
            freshness: .init(
                isStale: false,
                isDegraded: false,
                modelRunTime: Date(timeIntervalSince1970: 100),
                sourceValidTime: Date(timeIntervalSince1970: 100),
                forecastHour: 1,
                fetchedAt: Date(timeIntervalSince1970: 100),
                expiresAt: expiresAt
            ),
            source: .init(
                model: "HRRR",
                product: "Storm Setup",
                domain: "severe",
                fieldSetVersion: "1",
                sourceKind: "production",
                runTime: Date(timeIntervalSince1970: 100),
                validTime: Date(timeIntervalSince1970: 100),
                forecastHour: 1,
                bbox: .init(toplat: 41.5, leftlon: -104.3, rightlon: -96.2, bottomlat: 36.8),
                primaryDownloadURL: "https://example.com/storm-setup"
            ),
            raw: .init(
                mlcapeJkg: 1850,
                mucapeJkg: 2200.5,
                sbcapeJkg: 1700,
                mlcinJkg: -42,
                srh01kmM2s2: 125.5,
                srh03kmM2s2: 175,
                shear06kmKt: 42,
                mllclM: 980,
                tempDewPtDeltaF: 4.5,
                threeCapeJkg: 95
            ),
            assessment: .init(
                overall: "supportive",
                summary: summary,
                instability: "supportive",
                moisture: "supportive",
                lowLevelRotation: "supportive",
                deepShear: "supportive",
                cloudBase: "supportive",
                capInhibition: "supportive",
                limitingFactors: ["capping"],
                confidence: "high",
                primaryDrivers: ["instability"],
                stormMode: "supportive",
                stormModeHint: "supportive",
                trend: "supportive",
                compositeSignal: "supportive"
            ),
            anvilEvidence: .init(
                status: "available",
                scp: .init(support: "supportive"),
                stp: .init(support: "supportive"),
                ship: .init(support: "supportive"),
                diagnostics: .init(
                    hasEffectiveLayer: true,
                    hasStormMotion: false,
                    qualityProfileLevelCount: 3,
                    warnings: ["watch heating"]
                )
            ),
            centroid: .init(latitude: 39.5, longitude: -100.0),
            surfaceHeightMslM: 1132.4
        )
}

@Suite("HomeView Keyed Projection Observation")
@MainActor
struct HomeViewKeyedProjectionObservationTests {
    @MainActor
    private final class ObservationRecorder {
        var snapshots: [HomeProjectionObservation.Snapshot] = []
        var contentIdentityTokens: [UUID] = []
        var isMounted = false
    }

    @MainActor
    @Observable
    final class ProjectionKeyState {
        var projectionKey: String?

        init(projectionKey: String?) {
            self.projectionKey = projectionKey
        }
    }

    private struct ObservationHost: View {
        let state: ProjectionKeyState
        let recorder: ObservationRecorder

        var body: some View {
            HomeProjectionObservation(projectionKey: state.projectionKey) { revision, startup in
                let snapshot = HomeProjectionObservation.Snapshot(current: revision?.core, latestObserved: startup)
                ObservationContentProbe(snapshot: snapshot, recorder: recorder)
            }
        }
    }

    private struct ObservationContentProbe: View {
        let snapshot: HomeProjectionObservation.Snapshot
        let recorder: ObservationRecorder
        @State private var identityToken = UUID()

        var body: some View {
            Text("\(snapshot.current?.id.uuidString ?? "missing") / \(snapshot.latestObserved?.id.uuidString ?? "missing")")
                .onAppear {
                    recorder.isMounted = true
                    recorder.snapshots.append(snapshot)
                    recorder.contentIdentityTokens.append(identityToken)
                }
                .onChange(of: snapshot) { _, newSnapshot in
                    recorder.snapshots.append(newSnapshot)
                    recorder.contentIdentityTokens.append(identityToken)
                }
                .onDisappear {
                    recorder.isMounted = false
                }
        }
    }

    @Test("observation publishes warm startup, keyed travel, replacement, and fallback deletion")
    func observationPublishesRetainedProjectionTransitions() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let modelContext = ModelContext(container)
        let currentLocation = makeContext(h3Cell: 511, countyCode: "COC005", fireZone: "COZ214")
        let travelLocation = makeContext(h3Cell: 522, countyCode: "COC001", fireZone: "COZ200")
        let missingLocation = makeContext(h3Cell: 533, countyCode: "COC031", fireZone: "COZ201")
        let currentProjection = makeProjection(
            in: modelContext,
            location: currentLocation,
            updatedAt: Date(timeIntervalSince1970: 100),
            isDisplayReady: true
        )
        let travelProjection = makeProjection(
            in: modelContext,
            location: travelLocation,
            updatedAt: Date(timeIntervalSince1970: 200),
            isDisplayReady: true
        )
        try modelContext.save()

        let recorder = ObservationRecorder()
        let keyState = ProjectionKeyState(projectionKey: nil)
        // A standalone context owns its container, including while SwiftUI retires the query observer.
        let queryContext = ModelContext(container)
        let host = UIHostingController(
            rootView: AnyView(
                ObservationHost(state: keyState, recorder: recorder).environment(\.modelContext, queryContext)
            )
        )
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        defer {
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            window.rootViewController = nil
        }
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        try await waitForEmission(in: recorder, afterCount: 0) {
            $0.current?.id == travelProjection.id && $0.latestObserved?.id == travelProjection.id
        }
        #expect(recorder.snapshots.last?.latestObserved?.id == travelProjection.id)

        keyState.projectionKey = HomeProjection.projectionKey(for: currentLocation)
        try await waitForEmission(in: recorder, afterCount: recorder.snapshots.count) {
            $0.current?.id == currentProjection.id
        }
        keyState.projectionKey = HomeProjection.projectionKey(for: travelLocation)
        try await waitForEmission(in: recorder, afterCount: recorder.snapshots.count) {
            $0.current?.id == travelProjection.id
        }
        keyState.projectionKey = HomeProjection.projectionKey(for: missingLocation)
        try await waitForEmission(in: recorder, afterCount: recorder.snapshots.count) { $0.current == nil }

        keyState.projectionKey = HomeProjection.projectionKey(for: currentLocation)
        try await waitForEmission(in: recorder, afterCount: recorder.snapshots.count) {
            $0.current?.id == currentProjection.id
        }
        #expect(Set(recorder.contentIdentityTokens).count == 1)

        var priorEmissionCount = recorder.snapshots.count
        let replacement = makeProjection(
            in: modelContext,
            location: currentLocation,
            updatedAt: Date(timeIntervalSince1970: 300),
            isDisplayReady: true
        )
        try modelContext.save()
        priorEmissionCount = recorder.snapshots.count
        try await waitForEmission(in: recorder, afterCount: priorEmissionCount) { $0.current?.id == replacement.id }

        let newerStartupFallback = makeProjection(
            in: modelContext,
            location: missingLocation,
            updatedAt: Date(timeIntervalSince1970: 400),
            isDisplayReady: true
        )
        try modelContext.save()
        priorEmissionCount = recorder.snapshots.count
        try await waitForEmission(in: recorder, afterCount: priorEmissionCount) {
            $0.latestObserved?.id == newerStartupFallback.id
        }
        modelContext.delete(newerStartupFallback)
        try modelContext.save()
        priorEmissionCount = recorder.snapshots.count
        try await waitForEmission(in: recorder, afterCount: priorEmissionCount) {
            $0.latestObserved?.id == replacement.id
        }
        try await dismissObservation(host, window: window, recorder: recorder, context: queryContext)
    }

    @Test("initial warm revision survives its first same-context observation gap")
    func initialWarmRevisionSurvivesFirstGap() async throws {
        try await verifyInitialWarmRevisionSurvivesFirstGap()
    }

    private func verifyInitialWarmRevisionSurvivesFirstGap() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let modelContext = ModelContext(container)
        let location = makeContext(h3Cell: 611, countyCode: "COC005", fireZone: "COZ214")
        let other = makeContext(h3Cell: 622, countyCode: "COC001", fireZone: "COZ200")
        let cached = makeProjection(
            in: modelContext,
            location: location,
            updatedAt: Date(timeIntervalSince1970: 100),
            isDisplayReady: true
        )
        try modelContext.save()

        let recorder = ObservationRecorder()
        let keyState = ProjectionKeyState(projectionKey: HomeProjection.projectionKey(for: location))
        // A standalone context owns its container, including while SwiftUI retires the query observer.
        let queryContext = ModelContext(container)
        let host = UIHostingController(
            rootView: AnyView(
                ObservationHost(state: keyState, recorder: recorder).environment(\.modelContext, queryContext)
            )
        )
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        defer {
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            window.rootViewController = nil
        }
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await waitForEmission(in: recorder, afterCount: 0) { $0.current?.id == cached.id }

        modelContext.delete(cached)
        try modelContext.save()
        let beforeGap = recorder.snapshots.count
        try await waitForEmission(in: recorder, afterCount: beforeGap) {
            $0.current?.id == cached.id && $0.latestObserved == nil
        }

        keyState.projectionKey = HomeProjection.projectionKey(for: other)
        try await waitForEmission(in: recorder, afterCount: recorder.snapshots.count) { $0.current == nil }
        try await dismissObservation(host, window: window, recorder: recorder, context: queryContext)
    }

    @Test("dismissed query hosts leave no observers referencing a released context")
    func dismissedObservation_allowsUnrelatedContainerSaves() async throws {
        for _ in 0..<5 {
            try await verifyInitialWarmRevisionSurvivesFirstGap()
            try autoreleasepool {
                let container = try TestStore.container(for: [HomeProjection.self])
                let context = ModelContext(container)
                _ = makeProjection(
                    in: context,
                    location: makeContext(h3Cell: 711, countyCode: "COC005", fireZone: "COZ214"),
                    updatedAt: Date(timeIntervalSince1970: 100),
                    isDisplayReady: true
                )
                try context.save()
            }
        }
    }

    @Test("projection query observes all sorted rows and preserves readiness selection")
    func projectionQuery_observesAllRowsAndReplacesOlderValues() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let modelContext = ModelContext(container)
        let currentLocation = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let travelLocation = makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200")
        let placeholderLocation = makeContext(h3Cell: 444, countyCode: "COC047", fireZone: "COZ202")

        _ = makeProjection(
            in: modelContext,
            location: currentLocation,
            updatedAt: Date(timeIntervalSince1970: 100),
            isDisplayReady: true
        )
        let replacementCurrent = makeProjection(
            in: modelContext,
            location: currentLocation,
            updatedAt: Date(timeIntervalSince1970: 300),
            isDisplayReady: true
        )
        let newestOtherLocation = makeProjection(
            in: modelContext,
            location: travelLocation,
            updatedAt: Date(timeIntervalSince1970: 200),
            isDisplayReady: true
        )
        let unreadyPlaceholder = makeProjection(
            in: modelContext,
            location: placeholderLocation,
            updatedAt: Date(timeIntervalSince1970: 400),
            isDisplayReady: false
        )
        for offset in 1...55 {
            _ = makeProjection(
                in: modelContext,
                location: placeholderLocation,
                updatedAt: Date(timeIntervalSince1970: TimeInterval(offset)),
                isDisplayReady: false
            )
        }
        try modelContext.save()

        let descriptor = HomeProjection.orderedProjectionsDescriptor()
        let allCandidates = try modelContext.fetch(descriptor)
        #expect(descriptor.predicate == nil)
        #expect(descriptor.fetchLimit == nil)
        #expect(allCandidates.count == 59)
        #expect(allCandidates.contains(where: { $0.id == unreadyPlaceholder.id }))
        let currentCandidates = allCandidates.filter {
            $0.projectionKey == HomeProjection.projectionKey(for: currentLocation)
        }
        #expect(
            HomeProjectionObservation.newestDisplayReadyProjection(in: currentCandidates)?.id == replacementCurrent.id
        )
        #expect(
            HomeProjectionObservation.newestDisplayReadyProjection(in: allCandidates)?.id == replacementCurrent.id
        )

        let store = HomeProjectionStore(modelContainer: container)
        await store.resetOperationMetricsForTesting()
        let newestReady = try await store.newestDisplayReadyProjection()
        #expect(newestReady?.id == replacementCurrent.id)
        let storeMetrics = await store.operationMetricsForTesting()
        #expect(storeMetrics.rowsFetched == allCandidates.count)
        #expect(
            HomeView.selectProjection(
                from: [newestReady].compactMap { $0 },
                currentContext: nil
            ) == replacementCurrent.record
        )

        let travelCandidates = allCandidates.filter {
            $0.projectionKey == HomeProjection.projectionKey(for: travelLocation)
        }
        #expect(HomeProjectionObservation.newestDisplayReadyProjection(in: travelCandidates)?.id == newestOtherLocation.id)

        let missingCandidates = allCandidates.filter {
            $0.projectionKey == HomeProjection.projectionKey(
                for: makeContext(h3Cell: 333, countyCode: "COC031", fireZone: "COZ201")
            )
        }
        #expect(missingCandidates.isEmpty)

        modelContext.delete(replacementCurrent)
        try modelContext.save()
        let fallbackAfterDeletion = try modelContext.fetch(HomeProjection.orderedProjectionsDescriptor())
        #expect(
            HomeProjectionObservation.newestDisplayReadyProjection(in: fallbackAfterDeletion)?.id == newestOtherLocation.id
        )
    }

    private func dismissObservation(
        _ host: UIHostingController<AnyView>,
        window: UIWindow,
        recorder: ObservationRecorder,
        context: ModelContext
    ) async throws {
        host.rootView = AnyView(EmptyView())
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        for _ in 0..<100 {
            if recorder.isMounted == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(recorder.isMounted == false, "Query host must disappear before its context is released")
        window.isHidden = true
        window.rootViewController = nil
        withExtendedLifetime(context) {}
    }

    private func makeProjection(
        in modelContext: ModelContext,
        location: LocationContext,
        updatedAt: Date,
        isDisplayReady: Bool
    ) -> HomeProjection {
        let projection = HomeProjection(context: location, createdAt: updatedAt)
        projection.updatedAt = updatedAt
        if isDisplayReady {
            projection.lastHotAlertsLoadAt = updatedAt
            projection.lastSlowProductsLoadAt = updatedAt
        }
        modelContext.insert(projection)
        return projection
    }

    private func waitForEmission(
        in recorder: ObservationRecorder,
        afterCount: Int,
        matching predicate: (HomeProjectionObservation.Snapshot) -> Bool
    ) async throws {
        for _ in 0..<100 {
            if recorder.snapshots.dropFirst(afterCount).contains(where: predicate) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for a matching Home projection observation")
    }
}


@Suite("HomeView Outlook Display")
@MainActor
struct HomeViewOutlookDisplayTests {
    @Test("detail Back and Outlooks root reattachment preserve the selected forecast day", arguments: [
        SPCForecastDay.day2, .day3
    ])
    func detailBackAndRootReattachmentPreserveDay(day: SPCForecastDay) {
        var state = HomeOutlookNavigationState(selectedDay: day, navigationPath: [makeOutlook(day: day)])

        // Back pops the detail path; root reattachment does not represent a tab transition.
        state.navigationPath = []
        state.tabSelectionChanged(from: .outlooks, to: .outlooks)

        #expect(state.selectedDay == day)
        #expect(state.navigationPath.isEmpty)
    }

    @Test("actual Outlooks tab exit clears retained detail and preserves the selected day", arguments: [
        SPCForecastDay.day2, .day3
    ])
    func outlooksTabExitClearsPathAndPreservesDay(day: SPCForecastDay) {
        var state = HomeOutlookNavigationState(selectedDay: day, navigationPath: [makeOutlook(day: day)])

        state.tabSelectionChanged(from: .outlooks, to: .map)

        #expect(state.navigationPath.isEmpty)
        #expect(state.selectedDay == day)
    }

    @Test("ordinary entry into Outlooks resets day and retained detail path")
    func ordinaryTabEntryResetsOutlooksState() {
        var state = HomeOutlookNavigationState(selectedDay: .day3, navigationPath: [makeOutlook(day: .day3)])

        state.tabSelectionChanged(from: .map, to: .outlooks)

        #expect(state.selectedDay == .day1)
        #expect(state.navigationPath.isEmpty)
    }

    @Test("explicit Map to Outlooks request survives either acknowledgement order", arguments: [
        SPCForecastDay.day2, .day3
    ])
    func explicitMapToOutlooksPreservesRequestedDay(day: SPCForecastDay) {
        let discussion = makeOutlook(day: day)
        let request = HomeTabNavigationRequest(destination: .outlooks(day: day, opensLatestDiscussion: true))

        var childAcknowledgesFirst = HomeOutlookNavigationState(
            selectedDay: .day1,
            navigationPath: [makeOutlook(day: .day1)]
        )
        childAcknowledgesFirst.prepareExplicitOutlooksEntry(request)
        var sharedRequest: HomeTabNavigationRequest? = request
        let childFirstResolution = ConvectiveOutlookView.navigationResolution(
            for: day,
            opensLatestDiscussion: true,
            dtos: [discussion],
            refreshStatus: .success(hasContent: true),
            hasAcceptedEmptySnapshot: false,
            isOffline: false
        )
        guard case let .resolved(resolvedDay, childFirstPath) = childFirstResolution else {
            Issue.record("Expected the accepted \(day) discussion to resolve")
            return
        }
        if let resolvedDay { childAcknowledgesFirst.selectedDay = resolvedDay }
        childAcknowledgesFirst.navigationPath = childFirstPath
        if sharedRequest?.id == request.id { sharedRequest = nil }
        childAcknowledgesFirst.tabSelectionChanged(from: .map, to: .outlooks)

        #expect(sharedRequest == nil)
        #expect(childAcknowledgesFirst.selectedDay == day)
        #expect(childAcknowledgesFirst.navigationPath == [discussion])
        #expect(childAcknowledgesFirst.pendingExplicitEntryRequestID == nil)

        var homeHandlesFirst = HomeOutlookNavigationState(
            selectedDay: .day1,
            navigationPath: [makeOutlook(day: .day1)]
        )
        homeHandlesFirst.prepareExplicitOutlooksEntry(request)
        homeHandlesFirst.tabSelectionChanged(from: .map, to: .outlooks)
        #expect(homeHandlesFirst.selectedDay == day)
        #expect(homeHandlesFirst.navigationPath.isEmpty)
        #expect(homeHandlesFirst.pendingExplicitEntryRequestID == nil)

        let resolution = ConvectiveOutlookView.navigationResolution(
            for: day,
            opensLatestDiscussion: true,
            dtos: [discussion],
            refreshStatus: .success(hasContent: true),
            hasAcceptedEmptySnapshot: false,
            isOffline: false
        )
        guard case let .resolved(day, path) = resolution else {
            Issue.record("Expected the accepted discussion to resolve")
            return
        }
        if let day { homeHandlesFirst.selectedDay = day }
        homeHandlesFirst.navigationPath = path

        #expect(homeHandlesFirst.selectedDay == discussion.day.flatMap(SPCForecastDay.init(rawValue:)))
        #expect(homeHandlesFirst.navigationPath == [discussion])
    }

    @Test("cached outlooks remain during failure, but accepted empty replaces them")
    func cachedOutlooks_followAcceptance() {
        let cachedOutlooks = [
            makeOutlook(title: "Cached Outlook A"),
            makeOutlook(title: "Cached Outlook B")
        ]

        #expect(
            HomeView.preferredOutlooks(
                cachedOutlooks: cachedOutlooks,
                liveOutlooks: [],
                refreshStatus: .failed
            ) == cachedOutlooks
        )
        #expect(
            HomeView.preferredOutlooks(
                cachedOutlooks: cachedOutlooks,
                liveOutlooks: [],
                refreshStatus: .success(hasContent: false)
            ).isEmpty
        )
        #expect(
            HomeView.preferredOutlooks(
                cachedOutlooks: cachedOutlooks,
                liveOutlooks: [],
                refreshStatus: .failed,
                hasAcceptedEmptySnapshot: true
            ).isEmpty
        )
    }

    private func makeOutlook(title: String) -> ConvectiveOutlookDTO {
        makeOutlook(title: title, day: .day1)
    }

    private func makeOutlook(day: SPCForecastDay) -> ConvectiveOutlookDTO {
        makeOutlook(title: "Day \(day.rawValue) Outlook", day: day)
    }

    private func makeOutlook(title: String, day: SPCForecastDay) -> ConvectiveOutlookDTO {
        guard let url = URL(string: "https://www.weather.gov") else {
            preconditionFailure("Invalid outlook URL")
        }
        let issued = Date.now

        return ConvectiveOutlookDTO(
            title: title,
            link: url,
            published: issued,
            summary: "Summary for \(title)",
            fullText: "Full text for \(title)",
            day: day.rawValue,
            riskLevel: "SLGT",
            issued: issued,
            validUntil: issued.addingTimeInterval(24 * 60 * 60)
        )
    }
}

@Suite("HomeView Alert Ownership")
@MainActor
struct HomeViewAlertOwnershipTests {
    @Test("presentation snapshot applies one location-scoped selection matrix")
    func presentationSnapshot_appliesLocationScopedSelectionMatrix() throws {
        let currentContext = makeContext(h3Cell: 111, countyCode: "COC005", fireZone: "COZ214")
        let previousContext = makeContext(h3Cell: 222, countyCode: "COC001", fireZone: "COZ200")
        let cachedAlert = Watch.sampleWatchRows[0]
        let pipelineAlert = Watch.sampleWatchRows[1]
        let cachedMeso = MD.sampleDiscussionDTOs[0]
        let pipelineMeso = MD.sampleDiscussionDTOs[1]
        let cachedAirQuality = try DecoderFactory.iso8601.decode(
            AirQualityCurrentResponse.self,
            from: Data(#"{"aqi":61,"category":{"identifier":2,"name":"Moderate"},"primaryPollutant":"PM2.5","observedAt":"2026-07-12T20:00:00Z","sourceIdentifier":"airnow"}"#.utf8)
        )
        let projection = makeProjectionRecord(
            context: currentContext,
            updatedAt: Date(timeIntervalSince1970: 100),
            airQuality: cachedAirQuality,
            activeAlerts: [cachedAlert],
            activeMesos: [cachedMeso]
        )
        let airQuality = try DecoderFactory.iso8601.decode(
            AirQualityCurrentResponse.self,
            from: Data(#"{"aqi":121,"category":{"identifier":3,"name":"Unhealthy for Sensitive Groups"},"primaryPollutant":"PM2.5","observedAt":"2026-07-12T21:00:00Z","sourceIdentifier":"airnow"}"#.utf8)
        )

        let stale = makePresentationSnapshot(
            projections: [projection],
            newestStartupProjection: projection,
            currentContext: currentContext,
            pipelineAirQuality: airQuality,
            pipelineMesos: [pipelineMeso],
            pipelineAlerts: [pipelineAlert],
            resolvedLocationScopedRefreshKey: previousContext.refreshKey,
            alertSnapshotRefreshKey: previousContext.refreshKey
        )
        #expect(stale.projection == projection)
        #expect(stale.alerts == [cachedAlert])
        #expect(stale.mesos == [cachedMeso])
        #expect(stale.airQuality == cachedAirQuality)

        let committed = makePresentationSnapshot(
            projections: [projection],
            newestStartupProjection: projection,
            currentContext: currentContext,
            pipelineAirQuality: airQuality,
            pipelineMesos: [],
            pipelineAlerts: [],
            resolvedLocationScopedRefreshKey: currentContext.refreshKey,
            alertSnapshotRefreshKey: currentContext.refreshKey
        )
        #expect(committed.isCurrentContextResolvedInPipeline)
        #expect(committed.isCurrentContextCommittedAlertSnapshot)
        #expect(committed.alerts == [cachedAlert])
        #expect(committed.mesos == [cachedMeso])
        #expect(committed.airQuality == cachedAirQuality)

        let preserved = makePresentationSnapshot(
            projections: [projection],
            newestStartupProjection: projection,
            currentContext: currentContext,
            resolvedLocationScopedRefreshKey: currentContext.refreshKey,
            alertSnapshotRefreshKey: currentContext.refreshKey
        )
        #expect(preserved.airQuality == cachedAirQuality)

        let newLocationAirQuality = try DecoderFactory.iso8601.decode(
            AirQualityCurrentResponse.self,
            from: Data(#"{"aqi":42,"category":{"identifier":1,"name":"Good"},"primaryPollutant":"O3","observedAt":"2026-07-12T20:30:00Z","sourceIdentifier":"airnow"}"#.utf8)
        )
        let newLocationProjection = makeProjectionRecord(
            context: previousContext,
            updatedAt: Date(timeIntervalSince1970: 200),
            airQuality: newLocationAirQuality
        )
        let locationChanged = makePresentationSnapshot(
            projections: [projection, newLocationProjection],
            newestStartupProjection: newLocationProjection,
            currentContext: previousContext,
            pipelineAirQuality: airQuality,
            resolvedLocationScopedRefreshKey: previousContext.refreshKey,
            alertSnapshotRefreshKey: previousContext.refreshKey
        )
        #expect(locationChanged.projection == newLocationProjection)
        #expect(locationChanged.airQuality == newLocationAirQuality)

        let locationChangedWithoutCache = makePresentationSnapshot(
            projections: [projection, makeProjectionRecord(context: previousContext, updatedAt: Date(timeIntervalSince1970: 200))],
            newestStartupProjection: newLocationProjection,
            currentContext: previousContext,
            pipelineAirQuality: airQuality,
            resolvedLocationScopedRefreshKey: previousContext.refreshKey,
            alertSnapshotRefreshKey: previousContext.refreshKey
        )
        #expect(locationChangedWithoutCache.airQuality == nil)

        let staticOverride = makePresentationSnapshot(
            projections: [projection],
            newestStartupProjection: projection,
            currentContext: currentContext,
            pipelineMesos: [pipelineMeso],
            pipelineAlerts: [pipelineAlert],
            alertSnapshotRefreshKey: previousContext.refreshKey,
            isUITestStaticMode: true
        )
        #expect(staticOverride.alerts == [pipelineAlert])
        #expect(staticOverride.mesos == [pipelineMeso])
    }

    private func makePresentationSnapshot(
        projections: [HomeProjectionRecord],
        newestStartupProjection: HomeProjectionRecord?,
        currentContext: LocationContext?,
        pipelineAirQuality: AirQualityCurrentResponse? = nil,
        pipelineMesos: [MdDTO] = [],
        pipelineAlerts: [AlertDTO] = [],
        resolvedLocationScopedRefreshKey: LocationContext.RefreshKey? = nil,
        alertSnapshotRefreshKey: LocationContext.RefreshKey? = nil,
        isUITestStaticMode: Bool = false
    ) -> HomeView.HomePresentationSnapshot {
        HomeView.HomePresentationSnapshot(
            visibleRevision: HomeView.selectProjection(from: projections, currentContext: currentContext)
                .map { HomeVisibleRevision(core: $0, alerts: nil, enrichment: nil) },
            newestStartupProjection: newestStartupProjection,
            currentContext: currentContext,
            pipelineSnap: nil,
            pipelineStormRisk: nil,
            pipelineSevereRisk: nil,
            pipelineFireRisk: nil,
            pipelineWeather: nil,
            pipelineAirQuality: pipelineAirQuality,
            pipelineMesos: pipelineMesos,
            pipelineAlerts: pipelineAlerts,
            resolvedLocationScopedRefreshKey: resolvedLocationScopedRefreshKey,
            alertSnapshotRefreshKey: alertSnapshotRefreshKey,
            pipelineStormSetup: nil,
            pipelineStormSetupCurrentResponse: nil,
            stormSetupRefreshKey: nil,
            isUITestStaticMode: isUITestStaticMode,
            now: Date(timeIntervalSince1970: 200)
        )
    }

}
