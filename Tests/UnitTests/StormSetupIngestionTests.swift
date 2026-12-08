import CoreLocation
import Foundation
import OSLog
import SwiftData
import Synchronization
import Testing
import ArcusCore
@testable import SkyAware

@MainActor
@Suite("Storm Setup Ingestion", .serialized)
struct StormSetupIngestionTests {
    @Test("automatic and manual remain analyzing through a virtual 25-second success", arguments: [false, true])
    func pipeline_pendingToSuccess(manual: Bool) async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let dates = MutableDateProvider(fixedNow)
        let deadline = ControlledStormSetupDeadline()
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let harness = try makeHarness(
            context: context, query: StormSetupQueryingFake(response: .success(dto), gate: gate), dateProvider: dates,
            stormSetupDeadlineNow: { dates.deadlineNow },
            stormSetupDeadlineSleep: { try await deadline.sleep(seconds: $0) }
        )
        let pipeline = HomeRefreshPipeline(initialStormRisk: .enhanced)
        let spc = StormSetupTestSpcProvider()
        let environment = HomeRefreshPipeline.Environment(
            logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupActivity"),
            sync: spc, outlooks: spc,
            coordinator: HomeIngestionCoordinator(executor: harness.executor),
            locationSession: harness.locationSession
        )
        let task = Task {
            if manual {
                await pipeline.refreshStormSetupManually(environment: environment)
            } else {
                await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
            }
        }
        await gate.waitForStartedCount(1)
        try #require(await waitUntil(timeout: 5) { await deadline.seconds != nil })
        #expect(await deadline.seconds == 30)
        let startedAt = dates.deadlineNow
        dates.advance(by: 25)
        #expect(startedAt.duration(to: dates.deadlineNow) == .seconds(25))
        #expect(pipeline.isStormSetupRefreshInFlight)
        #expect(StormSetupSummaryState.select(.init(
            policyInput: .init(preferences: .init(stormSetupEnabled: true), stormRisk: .enhanced, severeRisk: nil,
                               hasQualifyingConvectiveAlert: false, hasActiveMeso: false,
                               assessmentOverall: nil, payloadExpiresAt: nil, now: dates.date),
            hasDisplayableGuidance: false, isRefreshInFlight: pipeline.isStormSetupRefreshInFlight,
            isLocationUnavailable: false, attemptResult: pipeline.stormSetupAttemptResult
        )) == .analyzing)
        #expect(pipeline.stormSetupAttemptResult == nil)
        if manual == false {
            #expect(pipeline.summaryWeather == sampleWeather())
            #expect(pipeline.stormRisk == .enhanced)
            #expect(pipeline.lastResolvedLocationScopedRefreshKey == context.refreshKey)
        }
        await gate.open()
        await task.value
        await deadline.release()
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetupAttemptResult == .success)
        #expect(pipeline.stormSetup == normalizedStormSetupDTO(dto))
    }

    @Test("joining visible refresh preserves genuine failure and timeout outcomes", arguments: [false, true])
    func pipeline_joinAfterStartPreservesTerminalOutcome(timeout: Bool) async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let error: any Error = timeout ? URLError(.timedOut) : TestError.failed
        let harness = try makeHarness(context: context, query: StormSetupQueryingFake(response: .failure(error), gate: gate))
        let coordinator = HomeIngestionCoordinator(executor: harness.executor)
        let spc = StormSetupTestSpcProvider()
        let environment = HomeRefreshPipeline.Environment(
            logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupActivity"),
            sync: spc, outlooks: spc, coordinator: coordinator, locationSession: harness.locationSession
        )
        let pipeline = HomeRefreshPipeline()
        let first = Task { await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment) }
        await gate.waitForStartedCount(1)
        #expect(pipeline.isStormSetupRefreshInFlight)
        let second = Task { await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment) }
        await coordinator.waitForTestWaiterCount(atLeast: 2)
        await gate.open()
        await first.value
        await second.value
        #expect(await harness.query.requestCount() == 1)
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetupAttemptResult == (timeout ? .timeout : .failure))
        #expect(pipeline.stormSetup == nil)
    }

    @Test("old manual completion cannot clear a replacement location's activity or result")
    func pipeline_manualLocationReplacementPreservesNewOwner() async throws {
        let firstContext = makeContext()
        let secondContext = makeContext(h3Cell: 654_321, timestamp: 200)
        let firstGate = CancellationGate()
        let secondGate = CancellationGate()
        let firstDTO = makeStormSetupDTO(h3Cell: firstContext.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let secondDTO = makeStormSetupDTO(h3Cell: secondContext.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let query = LocationGatedStormSetupQuery(
            responses: [firstContext.h3Cell: firstDTO.stormSetupCurrentResponse, secondContext.h3Cell: secondDTO.stormSetupCurrentResponse],
            gates: [firstContext.h3Cell: firstGate, secondContext.h3Cell: secondGate]
        )
        let harness = try makeHarness(context: firstContext, stormSetupQueryingOverride: query)
        let spc = StormSetupTestSpcProvider()
        let environment = HomeRefreshPipeline.Environment(
            logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupActivity"),
            sync: spc, outlooks: spc, coordinator: HomeIngestionCoordinator(executor: harness.executor),
            locationSession: harness.locationSession
        )
        let pipeline = HomeRefreshPipeline()
        let first = Task { await pipeline.refreshStormSetupManually(environment: environment) }
        await firstGate.waitForStartedCount(1)
        harness.locationSession.currentContext = secondContext
        harness.locationSession.preparedContext = secondContext
        await pipeline.handleContextRefreshKeyChange(secondContext.refreshKey, scenePhase: .inactive, environment: environment)
        let second = Task { await pipeline.refreshStormSetupManually(environment: environment) }
        await secondGate.waitForStartedCount(1)
        await firstGate.open()
        await first.value
        #expect(pipeline.isStormSetupRefreshInFlight)
        #expect(pipeline.stormSetupAttemptResult == nil)
        #expect(pipeline.stormSetup == nil)
        #expect(pipeline.stormSetupRefreshKey == secondContext.refreshKey)
        await secondGate.open()
        await second.value
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetupAttemptResult == .success)
        #expect(pipeline.stormSetup == normalizedStormSetupDTO(secondDTO))
    }

    @Test("deadline and cancellation return before an uncooperative query and reject its late success",
          arguments: [false, true])
    func foregroundDeadline_rejectsLateSuccess(cancel: Bool) async throws {
        let context = makeContext()
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let query = ControlledStormSetupQuery(response: dto.stormSetupCurrentResponse)
        let deadline = ControlledStormSetupDeadline()
        let store = try makeProjectionStore()
        let ingestion = HomeStormSetupIngestion(
            logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupDeadline"),
            querying: query, projectionStore: store,
            preferencesReader: { .init(stormSetupEnabled: true) }, currentDate: { fixedNow },
            foregroundTimeout: 30, failedAttemptBackoff: 300,
            sleepForDeadline: { try await deadline.sleep(seconds: $0) }
        )
        let task = Task {
            await ingestion.refresh(
                context: context, snapshot: HomeSnapshot(stormRisk: .enhanced),
                plan: .init(request: .init(trigger: .foregroundActivate)), executionMode: .foreground
            )
        }
        try #require(await waitUntil(timeout: 5) { await query.isStarted })
        try #require(await waitUntil(timeout: 5) { await deadline.seconds != nil })
        if cancel { task.cancel() } else { await deadline.release() }
        let decision = await task.value
        #expect(decision.result == (cancel ? .cancelled : .timeout))
        #expect(decision.stormSetup == nil)
        #expect(await query.hasReturned == false)
        await query.release()
        await deadline.release()
        #expect(await waitUntil(timeout: 5) { await query.hasReturned })
        #expect(try await store.projection(for: context)?.stormSetup == nil)
    }

    @Test("cache expiring while a manual request runs is not returned after failure")
    func cacheExpiringDuringRequest_isNotReturned() async throws {
        let context = makeContext()
        let dates = MutableDateProvider(fixedNow)
        let cache = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(20))
        let store = try makeProjectionStore()
        _ = try await store.updateStormSetup(cache.stormSetupCurrentResponse, for: context, loadedAt: fixedNow)
        let query = ControlledStormSetupQuery(response: cache.stormSetupCurrentResponse)
        let deadline = ControlledStormSetupDeadline()
        let ingestion = HomeStormSetupIngestion(
            logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupDeadline"),
            querying: query, projectionStore: store,
            preferencesReader: { .init(stormSetupEnabled: true) }, currentDate: { dates.date },
            foregroundTimeout: 30, failedAttemptBackoff: 300,
            sleepForDeadline: { try await deadline.sleep(seconds: $0) }
        )
        let task = Task {
            await ingestion.refresh(
                context: context, snapshot: .empty,
                plan: .init(request: .init(trigger: .foregroundActivate)), executionMode: .foreground,
                intent: .userInitiated
            )
        }
        try #require(await waitUntil(timeout: 5) { await query.isStarted })
        try #require(await waitUntil(timeout: 5) { await deadline.seconds != nil })
        dates.date = fixedNow.addingTimeInterval(30)
        await deadline.release()
        let decision = await task.value
        #expect(decision.result == .timeout)
        #expect(decision.stormSetup == nil)
        await query.release()
        #expect(try await store.projection(for: context)?.stormSetup == normalizedStormSetupDTO(cache))
    }

    @Test("manual Storm Setup refresh bypasses fresh-cache and automatic eligibility gates")
    func manualRefresh_bypassesFreshCacheAndAutomaticEligibility() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let original = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let updated = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(7200),
            modelRunTime: fixedNow
        )
        let query = StormSetupQueryingFake(response: .success(original))
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormRisk: .allClear,
            severeRisk: .allClear,
            activeAlerts: [],
            activeMesos: []
        )
        _ = try await harness.projectionStore.updateStormSetup(
            original.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow
        )
        await query.setResponse(.success(updated))

        let decision = await harness.executor.refreshStormSetupManually(
            context: context,
            snapshot: HomeSnapshot(
                locationContext: context,
                refreshKey: context.refreshKey,
                stormRisk: .allClear,
                severeRisk: .allClear
            )
        )

        #expect(await query.requestCount() == 1)
        #expect(decision.result == .success)
        #expect(decision.stormSetup == normalizedStormSetupDTO(updated))
    }

    @Test("manual Storm Setup refresh retains fresh cached data after failure")
    func manualRefresh_failureRetainsFreshCachedData() async throws {
        let context = makeContext()
        let original = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(context: context, query: query)
        _ = try await harness.projectionStore.updateStormSetup(
            original.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow
        )

        let decision = await harness.executor.refreshStormSetupManually(
            context: context,
            snapshot: HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
        )

        #expect(decision.result == .failure)
        #expect(decision.stormSetup == normalizedStormSetupDTO(original))
        #expect(await query.requestCount() == 1)
    }

    @Test("manual Storm Setup refresh remains disabled when the feature is off")
    func manualRefresh_disabledMakesNoRequest() async throws {
        let context = makeContext()
        let query = StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))
        )
        let harness = try makeHarness(
            context: context,
            query: query,
            preferences: .init(stormSetupEnabled: false, detailedIngredientsEnabled: false)
        )

        let decision = await harness.executor.refreshStormSetupManually(
            context: context,
            snapshot: HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
        )

        #expect(decision.result == .skipped)
        #expect(await query.requestCount() == 0)
    }

    @Test("manual Storm Setup refresh coalesces rapid requests for the same context")
    func manualRefresh_coalescesSameContextRequests() async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
            gate: gate
        )
        let harness = try makeHarness(context: context, query: query)
        let coordinator = HomeIngestionCoordinator(executor: harness.executor)
        let snapshot = HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)

        async let first = coordinator.refreshStormSetupManually(context: context, snapshot: snapshot)
        let requestStarted = await waitUntil(timeout: 5) {
            await query.requestCount() == 1
        }
        #expect(requestStarted)
        async let second = coordinator.refreshStormSetupManually(context: context, snapshot: snapshot)
        await Task.yield()
        #expect(await query.requestCount() == 1)

        await gate.open()
        let firstDecision = await first
        let secondDecision = await second
        #expect(firstDecision.result == .success)
        #expect(secondDecision.result == .success)
        #expect(await query.requestCount() == 1)
    }

    @Test("manual Storm Setup refresh waits for automatic enrichment before its follow-up")
    func manualRefresh_waitsForAutomaticEnrichment() async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
            gate: gate
        )
        let harness = try makeHarness(context: context, query: query)
        let coordinator = HomeIngestionCoordinator(executor: harness.executor)
        let automatic = Task {
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
        }
        let automaticStarted = await waitUntil(timeout: 5) {
            await query.requestCount() == 1
        }
        #expect(automaticStarted)

        async let manual = coordinator.refreshStormSetupManually(
            context: context,
            snapshot: HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
        )
        await Task.yield()
        #expect(await query.requestCount() == 1)

        await gate.open()
        _ = try await automatic.value
        _ = await manual
        #expect(await query.requestCount() == 2)
    }

    @Test("cancelling a pending manual refresh returns promptly without a follow-up")
    func manualRefresh_cancellationRemovesPendingFollowUp() async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
            gate: gate
        )
        let harness = try makeHarness(context: context, query: query)
        let coordinator = HomeIngestionCoordinator(executor: harness.executor)
        let automatic = Task {
            try await harness.executor.run(plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)))
        }
        #expect(await waitUntil(timeout: 5) { await query.requestCount() == 1 })

        let manual = Task {
            await coordinator.refreshStormSetupManually(
                context: context,
                snapshot: HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
            )
        }
        await Task.yield()
        manual.cancel()
        let decision = await manual.value
        #expect(decision.result == .cancelled)
        #expect(await query.requestCount() == 1)

        await gate.open()
        _ = try await automatic.value
        await Task.yield()
        #expect(await query.requestCount() == 1)
    }

    @Test("disabled and quiet runs make no requests")
    func disabledAndQuietRunsMakeNoRequests() async throws {
        let cases: [(String, StormSetupPreferences, StormRiskLevel?, SevereWeatherThreat?, Bool, Bool)] = [
            ("disabled", .init(stormSetupEnabled: false, detailedIngredientsEnabled: false), .enhanced, .hail(probability: 0.30), true, true),
            ("quiet", .init(stormSetupEnabled: true, detailedIngredientsEnabled: false), .allClear, .allClear, false, false)
        ]

        for testCase in cases {
            let context = makeContext()
            let harness = try makeHarness(
                context: context,
                query: StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))),
                preferences: testCase.1,
                stormRisk: testCase.2 ?? .enhanced,
                severeRisk: testCase.3 ?? .hail(probability: 0.30),
                activeAlerts: testCase.4 ? [Watch.sampleWatchRows[0]] : [],
                activeMesos: testCase.5 ? [MD.sampleDiscussionDTOs[0]] : []
            )

            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )

            let requestCount = await harness.query.requestCount()
            #expect(requestCount == 0, "\(testCase.0)")
            #expect(snapshot.stormSetup == nil, "\(testCase.0)")
        }
    }

    @Test("Storm Setup classifies alerts before request eligibility")
    func stormSetupClassifiesAlertsBeforeRequestEligibility() async throws {
        let cases: [(String, AlertDTO, [MdDTO], Int)] = [
            (
                "active tornado warning",
                makeStormSetupAlert(title: "Tornado Warning", issued: fixedNow, ends: fixedNow.addingTimeInterval(60)),
                [],
                1
            ),
            (
                "active air quality alert",
                makeStormSetupAlert(title: "Air Quality Alert", issued: fixedNow, ends: fixedNow.addingTimeInterval(60)),
                [],
                0
            ),
            (
                "expired tornado warning",
                makeStormSetupAlert(title: "Tornado Warning", issued: fixedNow.addingTimeInterval(-60), ends: fixedNow),
                [],
                0
            ),
            (
                "meso remains independently eligible",
                makeStormSetupAlert(title: "Air Quality Alert", issued: fixedNow, ends: fixedNow.addingTimeInterval(60)),
                [MD.sampleDiscussionDTOs[0]],
                1
            )
        ]

        for testCase in cases {
            let context = makeContext()
            let query = StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))
            )
            let harness = try makeHarness(
                context: context,
                query: query,
                stormRisk: .allClear,
                severeRisk: .allClear,
                activeAlerts: [testCase.1],
                activeMesos: testCase.2
            )

            _ = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )

            #expect(await query.requestCount() == testCase.3, "\(testCase.0)")
        }
    }

    @Test("eligible triggers request exactly once in the expected HTTP mode")
    func eligibleTriggersRequestExactlyOnceInExpectedHTTPMode() async throws {
        let cases: [(String, HomeRefreshTrigger, HTTPExecutionMode)] = [
            ("bootstrap", .bootstrap, .foreground),
            ("foreground prime", .foregroundPrime, .foreground),
            ("foreground activate", .foregroundActivate, .foreground),
            ("manual refresh", .manualRefresh, .foreground),
            ("session tick", .sessionTick, .foreground),
            ("foreground location change", .foregroundLocationChange, .foreground),
            ("background refresh", .backgroundRefresh, .background),
            ("background location change", .backgroundLocationChange, .background),
            ("remote hot alert received", .remoteHotAlertReceived, .background),
            ("remote hot alert opened", .remoteHotAlertOpened, .foreground)
        ]

        for testCase in cases {
            let context = makeContext()
            let dateProvider = MutableDateProvider(fixedNow)
            let query = StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))))
            let harness = try makeHarness(
                context: context,
                query: query,
                dateProvider: dateProvider
            )

            _ = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: testCase.1))
            )

            let requestCount = await query.requestCount()
            let executionModes = await query.executionModes()
            #expect(requestCount == 1, "\(testCase.0)")
            #expect(executionModes == [testCase.2], "\(testCase.0)")
        }
    }

    @Test("session tick skips AQI refresh while hot alerts are the only requested lane")
    func sessionTick_skipsAQIRefreshWhileHotAlertsAreTheOnlyRequestedLane() async throws {
        let context = makeContext()
        let airQuality = AirQualityQueryingFake()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            airQualityQuerying: airQuality,
            activeAlerts: [Watch.sampleWatchRows[0]],
            activeMesos: [MD.sampleDiscussionDTOs[0]]
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick)),
            progress: HomeIngestionRunProgress(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in
                    await publications.append(publication)
                }
            )
        )

        #expect(await airQuality.requestCount() == 0)
        let enrichment = try #require(await publications.values().last)
        guard case .enrichment(let value) = enrichment.stage else {
            Issue.record("Expected optional enrichment publication")
            return
        }
        #expect(value.airQualityOutcome == .preserve)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.airQuality == nil)
        #expect(persisted.lastAirQualityLoadAt == nil)
    }

    @Test("executor publishes persisted core before joined optional enrichment")
    func executorPublishesPersistedCoreBeforeJoinedOptionalEnrichment() async throws {
        let context = makeContext()
        let runID = UUID(uuidString: "32500000-0000-0000-0000-000000000001")!
        let stormGate = CancellationGate()
        let airQualityGate = CancellationGate()
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let airQualityResponse = try makeAirQualityResponse()
        let alert = Watch.sampleWatchRows[0]
        let meso = MD.sampleDiscussionDTOs[0]
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(dto), gate: stormGate),
            airQualityQuerying: AirQualityQueryingFake(
                response: .success(airQualityResponse),
                gate: airQualityGate
            ),
            activeAlerts: [alert],
            activeMesos: [meso]
        )
        let completion = EnrichmentCompletionProbe()
        let task = Task { () -> HomeSnapshot in
            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)),
                progress: HomeIngestionRunProgress(
                    runID: runID,
                    markHotAlertsCompleted: {},
                    report: { _ in },
                    publish: { publication in
                        await publications.append(publication)
                    }
                )
            )
            await completion.markCompleted()
            return snapshot
        }

        let bothStarted = await waitUntil(timeout: 5) {
            let stormStarted = await stormGate.startedCount()
            let airQualityStarted = await airQualityGate.startedCount()
            return stormStarted == 1 && airQualityStarted == 1
        }
        #expect(bothStarted)
        let coreOnly = await publications.values()
        #expect(coreOnly.count == 2)
        let corePublication = try #require(coreOnly.first)
        #expect(corePublication.runID == runID)
        guard case .core(let core) = corePublication.stage else {
            Issue.record("Expected core publication before optional enrichment")
            await stormGate.open()
            await airQualityGate.open()
            _ = try await task.value
            return
        }
        #expect(core.refreshKey == context.refreshKey)
        let persistedCore = try #require(await harness.projectionStore.projection(for: context))
        #expect(core.locationSnapshot == persistedCore.locationSnapshot)
        #expect(core.weatherRefreshResult == .success(sampleWeather()))
        #expect(core.stormRisk == .enhanced)
        #expect(core.severeRisk == .hail(probability: 0.30))
        #expect(core.fireRisk == .elevated)
        #expect(core.alerts == [alert])
        #expect(core.mesos == [meso])
        #expect(persistedCore.lastWeatherLoadAt != nil)
        #expect(persistedCore.lastSlowProductsLoadAt != nil)
        #expect(persistedCore.lastHotAlertsLoadAt != nil)
        #expect(persistedCore.airQuality == nil)

        await stormGate.open()
        let stormSettled = await waitUntil(timeout: 5) {
            await stormGate.settledWaitCount() == 1
        }
        #expect(stormSettled)
        #expect(await completion.isCompleted() == false)
        #expect(await waitUntil(timeout: 5) {
            await publications.values().contains { publication in
                if case .stormSetupFinished(_, let decision) = publication.stage { return decision.result == .success }
                return false
            }
        })
        await airQualityGate.open()

        let snapshot = try await task.value
        let allPublications = await publications.values()
        #expect(allPublications.count == 4)
        let enrichmentPublication = try #require(allPublications.last)
        #expect(enrichmentPublication.runID == runID)
        guard case .enrichment(let enrichment) = enrichmentPublication.stage else {
            Issue.record("Expected enrichment publication after both optional children settled")
            return
        }
        #expect(enrichment.refreshKey == context.refreshKey)
        #expect(enrichment.stormSetup == normalizedStormSetupDTO(dto))
        #expect(enrichment.airQualityOutcome == .replace(airQualityResponse))
        #expect(await completion.isCompleted())
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(dto))
        #expect(snapshot.stormSetupRefreshResult == .success)
        #expect(snapshot.airQuality == airQualityResponse)
        let persistedEnrichment = try #require(await harness.projectionStore.projection(for: context))
        #expect(persistedEnrichment.airQuality == airQualityResponse)
        #expect(persistedEnrichment.lastAirQualityLoadAt != nil)
    }

    @Test("AQI enrichment publishes the newer value accepted by durable storage")
    func airQualityEnrichmentPublishesStoreAcceptedValue() async throws {
        let context = makeContext()
        let olderResponse = try makeAirQualityResponse()
        let acceptedResponse = AirQualityCurrentResponse(
            aqi: 42,
            category: .init(identifier: 1, name: "Good"),
            primaryPollutant: "O3",
            observedAt: olderResponse.observedAt.addingTimeInterval(60),
            sourceIdentifier: "airnow"
        )
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            airQualityQuerying: AirQualityQueryingFake(response: .success(olderResponse))
        )
        _ = try await harness.projectionStore.updateAirQuality(
            acceptedResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-60)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)),
            progress: HomeIngestionRunProgress(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in
                    await publications.append(publication)
                }
            )
        )

        #expect(snapshot.airQuality == acceptedResponse)
        let enrichment = try #require(await publications.values().last)
        guard case .enrichment(let value) = enrichment.stage else {
            Issue.record("Expected optional enrichment publication")
            return
        }
        #expect(value.airQualityOutcome == .replace(acceptedResponse))
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.airQuality == acceptedResponse)
    }

    @Test("AQI persistence failure preserves the projected response")
    func airQualityPersistenceFailurePreservesProjectedResponse() async throws {
        let context = makeContext()
        let response = try makeAirQualityResponse()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            airQualityQuerying: AirQualityQueryingFake(response: .success(response)),
            projectionStore: ThrowingHomeProjectionStore()
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)),
            progress: HomeIngestionRunProgress(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in
                    await publications.append(publication)
                }
            )
        )

        #expect(snapshot.airQuality == nil)
        let enrichment = try #require(await publications.values().last)
        guard case .enrichment(let value) = enrichment.stage else {
            Issue.record("Expected optional enrichment publication")
            return
        }
        #expect(value.airQualityOutcome == .preserve)
    }

    @Test("AQI release alone does not return the snapshot while Storm Setup is blocked")
    func aqiReleaseAloneDoesNotReturnSnapshotWhileStormSetupIsBlocked() async throws {
        let context = makeContext()
        let stormGate = CancellationGate()
        let airQualityGate = CancellationGate()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
                gate: stormGate
            ),
            airQualityQuerying: AirQualityQueryingFake(gate: airQualityGate)
        )
        let completion = EnrichmentCompletionProbe()
        let task = Task { () -> HomeSnapshot in
            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
            await completion.markCompleted()
            return snapshot
        }

        let bothStarted = await waitUntil(timeout: 5) {
            let stormStarted = await stormGate.startedCount()
            let airQualityStarted = await airQualityGate.startedCount()
            return stormStarted == 1 && airQualityStarted == 1
        }
        #expect(bothStarted)
        await airQualityGate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await completion.isCompleted() == false)
        await stormGate.open()
        _ = try await task.value
    }

    @Test("Storm Setup failure and timeout preserve successful AQI")
    func stormSetupFailureAndTimeoutPreserveSuccessfulAQI() async throws {
        let context = makeContext()
        let airQualityResponse = try makeAirQualityResponse()
        let cases: [(String, StormSetupQueryingFake.Response, TimeInterval, HomeStormSetupRefreshResult)] = [
            ("failure", .failure(TestError.failed), 5, .failure),
            ("transport timeout", .failure(URLError(.timedOut)), 5, .timeout),
            (
                "timeout",
                .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
                0.05,
                .timeout
            )
        ]

        for testCase in cases {
            let gate = testCase.0 == "timeout" ? CancellationGate() : nil
            let query = StormSetupQueryingFake(response: testCase.1, gate: gate)
            let harness = try makeHarness(
                context: context,
                query: query,
                airQualityQuerying: AirQualityQueryingFake(response: .success(airQualityResponse)),
                stormSetupForegroundTimeout: testCase.2
            )

            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
            await gate?.open()

            #expect(snapshot.stormSetupRefreshResult == testCase.3, "\(testCase.0)")
            #expect(snapshot.stormSetup == nil, "\(testCase.0)")
            #expect(snapshot.airQuality == airQualityResponse, "\(testCase.0)")
        }
    }

    @Test("AQI failure preserves Storm Setup and its persistence")
    func aqiFailurePreservesStormSetupAndItsPersistence() async throws {
        let context = makeContext()
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(dto)),
            airQualityQuerying: AirQualityQueryingFake(response: .failure(TestError.failed))
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)),
            progress: HomeIngestionRunProgress(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in
                    await publications.append(publication)
                }
            )
        )

        #expect(snapshot.stormSetupRefreshResult == .success)
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(dto))
        #expect(snapshot.airQuality == nil)
        let enrichment = try #require(await publications.values().last)
        guard case .enrichment(let value) = enrichment.stage else {
            Issue.record("Expected optional enrichment publication")
            return
        }
        #expect(value.airQualityOutcome == .preserve)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(dto))
        #expect(persisted.airQuality == nil)
        #expect(persisted.lastAirQualityLoadAt == nil)
    }

    @Test("successful empty AQI response publishes preservation")
    func successfulEmptyAQIResponse_publishesPreservation() async throws {
        let context = makeContext()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            airQualityQuerying: AirQualityQueryingFake(response: .success(nil))
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate)),
            progress: HomeIngestionRunProgress(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in
                    await publications.append(publication)
                }
            )
        )

        #expect(snapshot.airQuality == nil)
        let enrichment = try #require(await publications.values().last)
        guard case .enrichment(let value) = enrichment.stage else {
            Issue.record("Expected optional enrichment publication")
            return
        }
        #expect(value.airQualityOutcome == .preserve)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.airQuality == nil)
        #expect(persisted.lastAirQualityLoadAt == nil)
    }

    @Test("fresh or ineligible Storm Setup does not prevent AQI execution")
    func freshOrIneligibleStormSetupDoesNotPreventAQIExecution() async throws {
        let context = makeContext()
        let airQualityResponse = try makeAirQualityResponse()
        let cached = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let freshHarness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .failure(TestError.failed)),
            airQualityQuerying: AirQualityQueryingFake(response: .success(airQualityResponse))
        )
        _ = try await freshHarness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-60)
        )

        let freshSnapshot = try await freshHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        #expect(await freshHarness.query.requestCount() == 0)
        #expect(await freshHarness.airQualityQuerying?.requestCount() == 1)
        #expect(freshSnapshot.airQuality == airQualityResponse)

        let ineligibleAQI = AirQualityQueryingFake(response: .success(airQualityResponse))
        let ineligibleHarness = try makeHarness(
            context: context,
            airQualityQuerying: ineligibleAQI,
            preferences: .init(stormSetupEnabled: false, detailedIngredientsEnabled: false)
        )
        _ = try await ineligibleHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        #expect(await ineligibleHarness.query.requestCount() == 0)
        #expect(await ineligibleAQI.requestCount() == 1)
    }

    @Test("optional children observe foreground HTTP mode and parent cancellation")
    func optionalChildrenObserveForegroundHTTPModeAndParentCancellation() async throws {
        let context = makeContext()
        let stormGate = CancellationGate()
        let airQualityGate = CancellationGate()
        let query = StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
            gate: stormGate
        )
        let airQuality = AirQualityQueryingFake(gate: airQualityGate)
        let harness = try makeHarness(context: context, query: query, airQualityQuerying: airQuality)
        let task = Task {
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
        }

        let bothStarted = await waitUntil(timeout: 5) {
            let stormStarted = await stormGate.startedCount()
            let airQualityStarted = await airQualityGate.startedCount()
            return stormStarted == 1 && airQualityStarted == 1
        }
        #expect(bothStarted)
        #expect(await query.executionModes() == [.foreground])
        #expect(await airQuality.executionModes() == [.foreground])
        task.cancel()
        let snapshot = try await task.value
        #expect(snapshot.stormSetupRefreshResult == .cancelled)
        #expect(await stormGate.cancelledWaitCount() == 1)
        #expect(await airQualityGate.cancelledWaitCount() == 1)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.airQuality == nil)
        #expect(persisted.lastAirQualityLoadAt == nil)
    }

    @Test("background Storm Setup skips optional enrichment when less than its timeout estimate remains")
    func backgroundStormSetupSkipsWhenBudgetIsInsufficient() async throws {
        let context = makeContext()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(context: context)
        let executionContext = makeBackgroundExecutionContext(remainingWork: .seconds(4))

        let snapshot = try await BackgroundRefreshExecutionContext.$current.withValue(executionContext) {
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
                progress: HomeIngestionRunProgress(
                    markHotAlertsCompleted: {},
                    report: { _ in },
                    publish: { publication in
                        await publications.append(publication)
                    }
                )
            )
        }

        #expect(await harness.query.requestCount() == 0)
        #expect(snapshot.stormSetup == nil)
        #expect(await publications.values().count == 1)
        guard case .core = try #require(await publications.values().first).stage else {
            Issue.record("Expected only the durable core publication")
            return
        }
    }

    @Test("background Storm Setup enriches when its timeout estimate fits the remaining budget")
    func backgroundStormSetupEnrichesWhenBudgetIsSufficient() async throws {
        let context = makeContext()
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(dto))
        )
        let executionContext = makeBackgroundExecutionContext(remainingWork: .seconds(10))

        let snapshot = try await BackgroundRefreshExecutionContext.$current.withValue(executionContext) {
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
                progress: HomeIngestionRunProgress(
                    markHotAlertsCompleted: {},
                    report: { _ in },
                    publish: { publication in
                        await publications.append(publication)
                    }
                )
            )
        }

        #expect(await harness.query.requestCount() == 1)
        #expect(await harness.query.executionModes() == [.background])
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(dto))
        #expect(snapshot.stormSetupRefreshResult == .success)
        #expect(await publications.values().count == 2)
    }

    @Test("background parent cancellation during Storm Setup throws without final enrichment publication")
    func backgroundStormSetupParentCancellationThrowsAndPreservesCachedPersistence() async throws {
        let context = makeContext()
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            summary: "diagnostic cache"
        )
        let gate = CancellationGate()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
                gate: gate
            )
        )
        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )
        let executionContext = makeBackgroundExecutionContext(remainingWork: .seconds(3600))
        let task = Task { @MainActor in
            try await BackgroundRefreshExecutionContext.$current.withValue(executionContext) {
                try await harness.executor.run(
                    plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
                    progress: HomeIngestionRunProgress(
                        markHotAlertsCompleted: {},
                        report: { _ in },
                        publish: { publication in
                            await publications.append(publication)
                        }
                    )
                )
            }
        }

        defer { task.cancel() }
        try #require(await waitUntil(timeout: 30) { await gate.startedCount() == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }

        // Returning the cancelled caller does not join the shared query worker.
        try #require(await waitUntil(timeout: 30) { await gate.cancelledWaitCount() == 1 })
        #expect(await publications.values().count == 1)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("coordinator cancellation reaches a blocked Storm Setup request")
    func coordinatorCancellation_reachesBlockedStormSetupRequest() async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
                gate: gate
            )
        )
        let coordinator = HomeIngestionCoordinator(executor: harness.executor)
        let waiter = Task { @MainActor in
            try await coordinator.enqueueAndWait(.backgroundRefresh)
        }

        await gate.waitForStartedCount(1)
        waiter.cancel()
        await gate.waitForCancelledWaitCount(1)
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }

    @Test("background HTTP deadline during Storm Setup throws without final enrichment publication")
    func backgroundStormSetupDeadlineThrowsWithoutFinalEnrichmentPublication() async throws {
        let context = makeContext()
        let gate = CancellationGate()
        let publications = HomeIngestionPublicationRecorder()
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))),
                gate: gate,
                marksBackgroundDeadlineAfterGate: true
            )
        )
        let executionContext = makeBackgroundExecutionContext(remainingWork: .seconds(10))
        let task = Task { @MainActor in
            try await BackgroundRefreshExecutionContext.$current.withValue(executionContext) {
                try await harness.executor.run(
                    plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
                    progress: HomeIngestionRunProgress(
                        markHotAlertsCompleted: {},
                        report: { _ in },
                        publish: { publication in
                            await publications.append(publication)
                        }
                    )
                )
            }
        }

        #expect(await waitUntil(timeout: 5) { await harness.query.requestCount() == 1 })
        await gate.open()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }

        #expect(await publications.values().count == 1)
    }

    @Test("AQI executes only for foreground weather-lane triggers")
    func airQualityTriggerMatrixPreservesBackgroundAndNonWeatherPlans() async throws {
        let context = makeContext()
        let airQualityResponse = try makeAirQualityResponse()
        let cases: [(String, HomeRefreshTrigger, Int, HTTPExecutionMode?)] = [
            ("background refresh", .backgroundRefresh, 0, nil),
            ("background location change", .backgroundLocationChange, 0, nil),
            ("bootstrap", .bootstrap, 1, .foreground),
            ("foreground activate", .foregroundActivate, 1, .foreground),
            ("manual refresh", .manualRefresh, 1, .foreground),
            ("foreground location change", .foregroundLocationChange, 1, .foreground),
            ("foreground prime", .foregroundPrime, 0, nil),
            ("session tick", .sessionTick, 0, nil),
            ("remote hot alert received", .remoteHotAlertReceived, 0, nil),
            ("remote hot alert opened", .remoteHotAlertOpened, 0, nil)
        ]

        for testCase in cases {
            let query = StormSetupQueryingFake(
                response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))
            )
            let airQuality = AirQualityQueryingFake(response: .success(airQualityResponse))
            let publications = HomeIngestionPublicationRecorder()
            let harness = try makeHarness(
                context: context,
                query: query,
                airQualityQuerying: airQuality
            )

            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: testCase.1)),
                progress: HomeIngestionRunProgress(
                    markHotAlertsCompleted: {},
                    report: { _ in },
                    publish: { publication in
                        await publications.append(publication)
                    }
                )
            )

            #expect(await airQuality.requestCount() == testCase.2, "\(testCase.0)")
            #expect(await airQuality.executionModes() == (testCase.3.map { [$0] } ?? []), "\(testCase.0)")
            let enrichment = try #require(await publications.values().last, "\(testCase.0)")
            guard case .enrichment(let value) = enrichment.stage else {
                Issue.record("Expected optional enrichment publication for \(testCase.0)")
                continue
            }
            #expect(
                value.airQualityOutcome == (testCase.2 == 1 ? .replace(airQualityResponse) : .preserve),
                "\(testCase.0)"
            )
            #expect(snapshot.airQuality == (testCase.2 == 1 ? airQualityResponse : nil), "\(testCase.0)")
            let persisted = try #require(await harness.projectionStore.projection(for: context), "\(testCase.0)")
            #expect(persisted.airQuality == (testCase.2 == 1 ? airQualityResponse : nil), "\(testCase.0)")
            #expect((persisted.lastAirQualityLoadAt != nil) == (testCase.2 == 1), "\(testCase.0)")

            if testCase.1 == .backgroundRefresh || testCase.1 == .backgroundLocationChange {
                #expect(await query.executionModes() == [.background], "\(testCase.0)")
                #expect(await harness.weather.callCount() == 1, "\(testCase.0)")
            }
        }
    }

    @Test("foreground-classified mixed provenance refreshes AQI with foreground execution")
    func foregroundClassifiedMixedProvenanceRefreshesAirQuality() async throws {
        let context = makeContext()
        let airQuality = AirQualityQueryingFake(response: .success(try makeAirQualityResponse()))
        let harness = try makeHarness(context: context, airQualityQuerying: airQuality)
        let plan = HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            .merged(with: .init(request: .init(trigger: .backgroundRefresh)))

        let snapshot = try await harness.executor.run(plan: plan)
        #expect(await airQuality.requestCount() == 1)
        #expect(await harness.query.executionModes() == [.foreground])
        #expect(await harness.weather.callCount() == 1)
        #expect(snapshot.airQuality != nil)
    }

    @Test("AQI preserves missing-context and missing-provider behavior")
    func airQualityPreservesMissingContextAndProviderBehavior() async throws {
        let context = makeContext()

        let missingContextAQI = AirQualityQueryingFake()
        let missingContextHarness = try makeHarness(
            context: context,
            airQualityQuerying: missingContextAQI,
            locationSession: FakeLocationSession(currentContext: nil, preparedContext: nil)
        )
        let missingContextSnapshot = try await missingContextHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        #expect(missingContextSnapshot.airQuality == nil)
        #expect(await missingContextAQI.requestCount() == 0)

        let missingProviderHarness = try makeHarness(
            context: context,
            airQualityQuerying: nil,
            preferences: .init(stormSetupEnabled: true, detailedIngredientsEnabled: false)
        )
        let missingProviderSnapshot = try await missingProviderHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        #expect(missingProviderSnapshot.airQuality == nil)
        #expect(missingProviderSnapshot.stormSetupRefreshResult == .success)
    }

    @Test("fresh cache suppresses request and is returned")
    func freshCacheSuppressesRequestAndIsReturned() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))),
            dateProvider: dateProvider
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-120)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCount = await harness.query.requestCount()
        #expect(requestCount == 0)
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(cached))
        #expect(snapshot.stormSetupRefreshResult == .skipped)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-120))
    }

    @Test("successful response is returned and persisted")
    func successfulResponseIsReturnedAndPersisted() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let dto = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(dto)),
            dateProvider: dateProvider
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCount = await harness.query.requestCount()
        #expect(requestCount == 1)
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(dto))
        #expect(snapshot.stormSetupRefreshResult == .success)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(dto))
        #expect(persisted.lastStormSetupLoadAt == fixedNow)
    }

    @Test("aggregate profile present is published with the primary response")
    func aggregateProfilePresentIsPublishedWithPrimaryResponse() async throws {
        let context = makeContext()
        let base = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let response = StormSetupCurrentResponse(
            setup: base.stormSetupCurrentResponse.setup,
            ingredients: base.stormSetupCurrentResponse.ingredients,
            profileAnalysis: makeAggregateProfileAnalysisResponse(),
            tornadoViability: base.stormSetupCurrentResponse.tornadoViability
        )
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .aggregate(response)),
            preferences: .init(stormSetupEnabled: true, detailedIngredientsEnabled: false)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(await harness.query.requestCount() == 1)
        #expect(snapshot.stormSetupCurrentResponse == response)
        #expect(snapshot.stormSetupCurrentResponse?.profileAnalysis != nil)
    }

    @Test("aggregate profile nil clears older profile data")
    func aggregateProfileNilClearsOlderProfileData() async throws {
        let context = makeContext()
        let cachedDTO = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            modelRunTime: fixedNow.addingTimeInterval(-7_200),
            sourceValidTime: fixedNow.addingTimeInterval(-6_840),
            fetchedAt: fixedNow.addingTimeInterval(-6_480)
        )
        let cached = StormSetupCurrentResponse(
            setup: cachedDTO.stormSetupCurrentResponse.setup,
            ingredients: cachedDTO.stormSetupCurrentResponse.ingredients,
            profileAnalysis: makeAggregateProfileAnalysisResponse(),
            tornadoViability: cachedDTO.stormSetupCurrentResponse.tornadoViability
        )
        let primary = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(primary))
        )
        _ = try await harness.projectionStore.updateStormSetup(cached, for: context, loadedAt: fixedNow.addingTimeInterval(-120))

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(snapshot.stormSetupCurrentResponse?.profileAnalysis == nil)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetupCurrentResponse?.profileAnalysis == nil)
    }

    @Test("older successful response does not overwrite newer cached guidance")
    func olderSuccessfulResponseDoesNotOverwriteNewerCachedGuidance() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-30),
            modelRunTime: fixedNow.addingTimeInterval(-20),
            sourceValidTime: fixedNow.addingTimeInterval(-15),
            fetchedAt: fixedNow.addingTimeInterval(-10),
            summary: "cached guidance"
        )
        let olderReplay = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(3600),
            modelRunTime: fixedNow.addingTimeInterval(-120),
            sourceValidTime: fixedNow.addingTimeInterval(-110),
            fetchedAt: fixedNow.addingTimeInterval(10),
            summary: "replayed guidance"
        )
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(olderReplay)),
            dateProvider: dateProvider
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCount = await harness.query.requestCount()
        #expect(requestCount == 1)
        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .success)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("fresh cache suppresses a failed refresh attempt and preserves timestamp")
    func freshCacheSuppressesFailedRefreshAttemptAndPreservesTimestamp() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(3600),
            summary: "cached guidance"
        )
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .failure(TestError.failed)),
            dateProvider: dateProvider
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCount = await harness.query.requestCount()
        #expect(requestCount == 0)
        #expect(snapshot.stormSetup == normalizedStormSetupDTO(cached))
        #expect(snapshot.stormSetupRefreshResult == .skipped)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("timeout preserves cached persistence and does not throw")
    func timeoutPreservesCachedPersistenceAndDoesNotThrow() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            summary: "diagnostic cache"
        )
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))), gate: gate)
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupForegroundTimeout: 0.05
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        await gate.open()

        let requestCount = await query.requestCount()
        #expect(requestCount == 1)
        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .timeout)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("cancellation preserves cached persistence and does not throw")
    func cancellationPreservesCachedPersistenceAndDoesNotThrow() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            summary: "diagnostic cache"
        )
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))), gate: gate)
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupForegroundTimeout: 1.0
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let task = Task { @MainActor in
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
        }

        let requestStarted = await waitUntil(timeout: 5) {
            let requestCount = await query.requestCount()
            return requestCount == 1
        }
        #expect(requestStarted)
        task.cancel()
        await gate.open()

        let snapshot = try await task.value

        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .cancelled)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(cached))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("expired cache is not returned after failure")
    func expiredCacheIsNotReturnedAfterFailure() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let expired = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            summary: "expired guidance"
        )
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .failure(TestError.failed)),
            dateProvider: dateProvider
        )

        _ = try await harness.projectionStore.updateStormSetup(
            expired.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .failure)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == normalizedStormSetupDTO(expired))
        #expect(persisted.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))
    }

    @Test("mismatched response H3 is not persisted or returned")
    func mismatchedResponseH3IsNotPersistedOrReturned() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let response = makeStormSetupDTO(
            h3Cell: context.h3Cell + 1,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let harness = try makeHarness(
            context: context,
            query: StormSetupQueryingFake(response: .success(response)),
            dateProvider: dateProvider
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .h3Mismatch)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormSetup == nil)
        #expect(persisted.lastStormSetupLoadAt == nil)
    }

    @Test("failed attempt backoff suppresses a second session tick request")
    func failedAttemptBackoffSuppressesSecondSessionTickRequest() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupFailedAttemptBackoff: 300
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )
        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )

        let requestCount = await query.requestCount()
        #expect(requestCount == 1)
    }

    @Test("foreground refresh bypasses failed-attempt backoff")
    func foregroundRefreshBypassesFailedAttemptBackoff() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupFailedAttemptBackoff: 300
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )
        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCountAfterReplay = await query.requestCount()
        #expect(requestCountAfterReplay == 2)
    }

    @Test("backoff for location A does not suppress location B")
    func backoffForLocationADoesNotSuppressLocationB() async throws {
        let locationA = makeContext(h3Cell: 111_111, timestamp: 100)
        let locationB = makeContext(
            latitude: 40.02,
            longitude: -104.87,
            h3Cell: 222_222,
            timestamp: 120
        )
        let dateProvider = MutableDateProvider(fixedNow)
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: locationA,
            query: query,
            dateProvider: dateProvider,
            stormSetupFailedAttemptBackoff: 300
        )

        harness.locationSession.currentContext = locationA
        harness.locationSession.preparedContext = locationA
        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        harness.locationSession.currentContext = locationB
        harness.locationSession.preparedContext = locationB
        await query.setResponse(.success(makeStormSetupDTO(h3Cell: locationB.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))))

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCountAfterSessionTick = await query.requestCount()
        #expect(requestCountAfterSessionTick == 2)
    }

    @Test("successful refresh clears the failed-attempt condition")
    func successfulRefreshClearsTheFailedAttemptCondition() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupFailedAttemptBackoff: 300
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        dateProvider.date = fixedNow.addingTimeInterval(601)
        await query.setResponse(.success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: dateProvider.date.addingTimeInterval(-60))))

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        let requestCount = await query.requestCount()
        #expect(requestCount == 3)
    }

    @Test("stale replay preserves failed-attempt backoff")
    func staleReplayPreservesFailedAttemptBackoff() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            modelRunTime: fixedNow.addingTimeInterval(-300),
            sourceValidTime: fixedNow.addingTimeInterval(-300),
            fetchedAt: fixedNow.addingTimeInterval(-300),
            summary: "cached guidance"
        )
        let staleResponse = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupFailedAttemptBackoff: 300
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )

        await query.setResponse(.success(staleResponse))

        let staleSnapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(staleSnapshot.stormSetupRefreshResult == .success)
        #expect(staleSnapshot.stormSetup == nil)
        let requestCountAfterReplay = await query.requestCount()
        #expect(requestCountAfterReplay == 2)

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )

        let requestCountAfterSessionTick = await query.requestCount()
        #expect(requestCountAfterSessionTick == 2)
    }

    @Test("suspended request leaves persistence unchanged while in flight")
    func suspendedRequestLeavesPersistenceUnchangedWhileInFlight() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: fixedNow.addingTimeInterval(-60),
            summary: "diagnostic cache"
        )
        let gate = CancellationGate()
        let query = StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))), gate: gate)
        let harness = try makeHarness(
            context: context,
            query: query,
            dateProvider: dateProvider,
            stormSetupForegroundTimeout: 1.0
        )

        _ = try await harness.projectionStore.updateStormSetup(
            cached.stormSetupCurrentResponse,
            for: context,
            loadedAt: fixedNow.addingTimeInterval(-600)
        )

        let task = Task { @MainActor in
            try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
            )
        }

        let requestStarted = await waitUntil(timeout: 5) {
            let requestCount = await query.requestCount()
            return requestCount == 1
        }
        #expect(requestStarted)

        let inFlightProjection = try #require(await harness.projectionStore.projection(for: context))
        #expect(inFlightProjection.stormSetup == normalizedStormSetupDTO(cached))
        #expect(inFlightProjection.lastStormSetupLoadAt == fixedNow.addingTimeInterval(-600))

        await gate.open()
        _ = try await task.value
    }

    @Test("storm setup failure does not block weather, risks, alerts, or mesos")
    func stormSetupFailureDoesNotBlockWeatherRisksAlertsOrMesos() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let weather = FakeWeatherClient(result: .success(sampleWeather()))
        let query = StormSetupQueryingFake(response: .failure(TestError.failed))
        let harness = try makeHarness(
            context: context,
            query: query,
            weather: weather,
            dateProvider: dateProvider
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )

        #expect(snapshot.weather != nil)
        #expect(snapshot.stormRisk == .enhanced)
        #expect(snapshot.severeRisk == .hail(probability: 0.30))
        #expect(snapshot.fireRisk == .elevated)
        #expect(snapshot.alerts == [Watch.sampleWatchRows[0]])
        #expect(snapshot.mesos.isEmpty == false)
        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .failure)
        let callCount = await weather.callCount()
        #expect(callCount == 1)
    }

    @Test("storm setup timeout does not block weather, risks, alerts, or mesos")
    func stormSetupTimeoutDoesNotBlockWeatherRisksAlertsOrMesos() async throws {
        let context = makeContext()
        let dateProvider = MutableDateProvider(fixedNow)
        let gate = CancellationGate()
        let weather = FakeWeatherClient(result: .success(sampleWeather()))
        let query = StormSetupQueryingFake(response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600))), gate: gate)
        let harness = try makeHarness(
            context: context,
            query: query,
            weather: weather,
            dateProvider: dateProvider,
            stormSetupForegroundTimeout: 0.05
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate))
        )
        await gate.open()

        #expect(snapshot.weather != nil)
        #expect(snapshot.stormRisk == .enhanced)
        #expect(snapshot.severeRisk == .hail(probability: 0.30))
        #expect(snapshot.fireRisk == .elevated)
        #expect(snapshot.alerts == [Watch.sampleWatchRows[0]])
        #expect(snapshot.mesos.isEmpty == false)
        #expect(snapshot.stormSetup == nil)
        #expect(snapshot.stormSetupRefreshResult == .timeout)
        let callCount = await weather.callCount()
        #expect(callCount == 1)
    }

    @Test("accepted background profile change exposes the delta even when widget refresh fails")
    func acceptedChangedProfile_exposesDeltaEvenWhenWidgetRefreshFails() async throws {
        let context = makeContext()
        let widgetRefresher = ThrowingWidgetSnapshotRefresher()
        let harness = try makeHarness(
            context: context,
            widgetSnapshotRefresher: widgetRefresher,
            stormRisk: .enhanced,
            severeRisk: .tornado(probability: 0.30),
            fireRisk: .critical,
            activeAlerts: [],
            activeMesos: [],
            mapSyncOutcome: acceptedStormSetupMapSyncOutcome(revision: 2)
        )

        _ = try await harness.projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .wind(probability: 0.10),
            fireRisk: .elevated,
            convectiveSource: stormSetupMapSource(revision: 1),
            fireSource: stormSetupMapSource(revision: 1),
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )

        let snapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
        )

        let expectedChange = try #require(RiskProfileChange(
            previous: .init(
                stormRisk: .slight,
                severeRisk: .wind(probability: 0.10),
                fireRisk: .elevated
            ),
            current: .init(
                stormRisk: .enhanced,
                severeRisk: .tornado(probability: 0.30),
                fireRisk: .critical
            ),
            projectionKey: HomeProjection.projectionKey(for: context),
            locationSummary: context.snapshot.placemarkSummary
        ))

        let actualChange = try #require(snapshot.riskProfileChange)
        #expect(actualChange.projectionKey == expectedChange.projectionKey)
        #expect(actualChange.previous == expectedChange.previous)
        #expect(actualChange.current == expectedChange.current)
        #expect(actualChange.changedDimensions == expectedChange.changedDimensions)
        #expect(actualChange.previousFingerprint == expectedChange.previousFingerprint)
        #expect(actualChange.currentFingerprint == expectedChange.currentFingerprint)
        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormRisk == .enhanced)
        #expect(persisted.severeRisk == .tornado(probability: 0.30))
        #expect(persisted.fireRisk == .critical)
    }

    @Test("widget refresh uses the acknowledged projection without rereading the store")
    func widgetRefresh_usesAcknowledgedProjection() async throws {
        let context = makeContext()
        let projectionStore = AtomicHomeProjectionStore()
        let widgetRefresher = RecordingWidgetSnapshotRefresher()
        let harness = try makeHarness(
            context: context,
            projectionStore: projectionStore,
            widgetSnapshotRefresher: widgetRefresher,
            activeAlerts: [Watch.sampleWatchRows[1]],
            activeMesos: [MD.sampleDiscussionDTOs[1]]
        )
        await projectionStore.failProjectionReads()

        _ = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
        )

        let input = try #require(widgetRefresher.lastInput())
        #expect(input.alerts == [Watch.sampleWatchRows[1]])
        #expect(input.mesos.count == 1)
        #expect(input.snapshotTimestamp != nil)
    }

    @Test("first baseline and unchanged profile expose no delta")
    func firstBaselineAndUnchangedProfileExposeNoDelta() async throws {
        let context = makeContext()
        let harness = try makeHarness(
            context: context,
            activeAlerts: [],
            activeMesos: []
        )

        let firstSnapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
        )
        let secondSnapshot = try await harness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
        )

        #expect(firstSnapshot.riskProfileChange == nil)
        #expect(secondSnapshot.riskProfileChange == nil)

        let persisted = try #require(await harness.projectionStore.projection(for: context))
        #expect(persisted.stormRisk == .enhanced)
        #expect(persisted.severeRisk == .hail(probability: 0.30))
        #expect(persisted.fireRisk == .elevated)
    }

    @Test("rejected and failed map sync preserve the prior baseline and expose no delta")
    func rejectedAndFailedMapSyncPreservePriorBaselineAndExposeNoDelta() async throws {
        let cases: [SpcMapSyncOutcome] = [.rejected, .failed]

        for outcome in cases {
            let context = makeContext()
            let projectionStore = try makeProjectionStore()
            _ = try await projectionStore.updateSlowProducts(
                stormRisk: .slight,
                severeRisk: .wind(probability: 0.10),
                fireRisk: .elevated,
                convectiveSource: stormSetupMapSource(revision: 1),
                fireSource: stormSetupMapSource(revision: 1),
                for: context,
                loadedAt: Date(timeIntervalSince1970: 200)
            )

            let harness = try makeHarness(
                context: context,
                projectionStore: projectionStore,
                stormRisk: .enhanced,
                severeRisk: .tornado(probability: 0.30),
                fireRisk: .critical,
                activeAlerts: [],
                activeMesos: [],
                mapSyncOutcome: outcome
            )

            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
            )

            #expect(snapshot.riskProfileChange == nil)

            let persisted = try #require(await harness.projectionStore.projection(for: context))
            #expect(persisted.stormRisk == .slight)
            #expect(persisted.severeRisk == .wind(probability: 0.10))
            #expect(persisted.fireRisk == .elevated)
            #expect(persisted.lastSlowProductsLoadAt == Date(timeIntervalSince1970: 200))

            let acceptedHarness = try makeHarness(
                context: context,
                projectionStore: projectionStore,
                stormRisk: .enhanced,
                severeRisk: .tornado(probability: 0.30),
                fireRisk: .critical,
                activeAlerts: [],
                activeMesos: [],
                mapSyncOutcome: acceptedStormSetupMapSyncOutcome(revision: 2)
            )
            let acceptedSnapshot = try await acceptedHarness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
            )
            #expect(acceptedSnapshot.riskProfileChange?.changedDimensions == [.storm, .severe, .fire])
        }
    }

    @Test("skipped map sync rebases values without replacing the accepted source")
    func skippedMapSyncPreservesAcceptedSourceIdentity() async throws {
        let context = makeContext()
        let projectionStore = try makeProjectionStore()
        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .marginal,
            severeRisk: .allClear,
            fireRisk: .clear,
            convectiveSource: stormSetupMapSource(revision: 1),
            fireSource: stormSetupMapSource(revision: 1),
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )
        let skippedHarness = try makeHarness(
            context: context,
            projectionStore: projectionStore,
            stormRisk: .slight,
            severeRisk: .wind(probability: 0.10),
            fireRisk: .elevated,
            activeAlerts: [],
            activeMesos: [],
            mapSyncOutcome: .skipped
        )

        let skippedSnapshot = try await skippedHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
        )
        #expect(skippedSnapshot.riskProfileChange == nil)

        let acceptedHarness = try makeHarness(
            context: context,
            projectionStore: projectionStore,
            stormRisk: .enhanced,
            severeRisk: .tornado(probability: 0.30),
            fireRisk: .critical,
            activeAlerts: [],
            activeMesos: [],
            mapSyncOutcome: acceptedStormSetupMapSyncOutcome(revision: 2)
        )
        let acceptedSnapshot = try await acceptedHarness.executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
        )

        #expect(acceptedSnapshot.riskProfileChange?.changedDimensions == [.storm, .severe, .fire])
        #expect(acceptedSnapshot.riskProfileChange?.previous.stormRisk == .marginal)
    }

    @Test("missing or failed risk persistence cannot fabricate a delta")
    func missingOrFailedRiskPersistenceCannotFabricateADelta() async throws {
        let context = makeContext()
        let cases: [(String, (any HomeProjectionPersisting)?, (any WidgetSnapshotRefreshing)?)] = [
            ("missing store", nil, nil),
            ("failing store", ThrowingHomeProjectionStore(), nil)
        ]

        for testCase in cases {
            let harness = try makeHarness(
                context: context,
                projectionStore: testCase.1,
                widgetSnapshotRefresher: testCase.2,
                stormRisk: .enhanced,
                severeRisk: .tornado(probability: 0.30),
                fireRisk: .critical,
                activeAlerts: [],
                activeMesos: []
            )

            let snapshot = try await harness.executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh))
            )

            #expect(snapshot.riskProfileChange == nil, "\(testCase.0)")
        }
    }

    @Test("atomic projection fake publishes no staged core state when a logical slice fails")
    func atomicProjectionFake_doesNotPublishPartialStateOnFailure() async throws {
        let context = makeContext()
        let initialCommit = HomeProjectionCoreCommit(
            weather: sampleWeather(),
            slowProducts: (.slight, .wind(probability: 0.15), .critical),
            hotAlerts: (alerts: [Watch.sampleWatchRows[0]], mesos: [MD.sampleDiscussionDTOs[0]])
        )
        let nextCommit = HomeProjectionCoreCommit(
            weather: sampleWeather(),
            slowProducts: (.enhanced, .tornado(probability: 0.30), .elevated),
            hotAlerts: (alerts: [], mesos: [])
        )

        for failurePoint in AtomicHomeProjectionStore.FailurePoint.allCases {
            let store = AtomicHomeProjectionStore()
            _ = try await store.commitCore(initialCommit, for: context, loadedAt: Date(timeIntervalSince1970: 100))
            let priorState = await store.state(for: context)
            await store.setFailurePoint(failurePoint)

            await #expect(throws: TestError.self, "\(failurePoint)") {
                try await store.commitCore(nextCommit, for: context, loadedAt: Date(timeIntervalSince1970: 200))
            }

            #expect(await store.state(for: context) == priorState, "\(failurePoint)")
        }
    }

    @Test("atomic projection fake stages optional slices and derives risk changes from committed state")
    func atomicProjectionFake_preservesSkippedSlicesClearsIncludedEmptyAndUsesPriorRisk() async throws {
        let context = makeContext()
        let store = AtomicHomeProjectionStore()
        let weather = sampleWeather()
        let initialAlert = Watch.sampleWatchRows[0]
        let initialMeso = MD.sampleDiscussionDTOs[0]
        let initialLoadedAt = Date(timeIntervalSince1970: 100)

        _ = try await store.commitCore(
            .init(
                weather: weather,
                slowProducts: (.slight, .wind(probability: 0.15), .critical),
                hotAlerts: (alerts: [initialAlert], mesos: [initialMeso])
            ),
            for: context,
            loadedAt: initialLoadedAt
        )
        let initialState = try #require(await store.state(for: context))
        #expect(initialState.weather == weather)
        #expect(initialState.stormRisk == .slight)
        #expect(initialState.activeAlerts == [initialAlert])
        #expect(initialState.activeMesos == [initialMeso])
        #expect(initialState.lastWeatherLoadAt == initialLoadedAt)
        #expect(initialState.lastSlowProductsLoadAt == initialLoadedAt)
        #expect(initialState.lastHotAlertsLoadAt == initialLoadedAt)

        let loadedAt = Date(timeIntervalSince1970: 200)
        let change = try await store.commitCore(
            .init(
                slowProducts: (.enhanced, .tornado(probability: 0.30), .elevated),
                hotAlerts: (alerts: [], mesos: [])
            ),
            for: context,
            loadedAt: loadedAt
        )
        let riskProfileChange = try #require(change.riskProfileChange)
        let committed = try #require(await store.projection(for: context))

        #expect(riskProfileChange.previous == RiskProfile(
            stormRisk: .slight,
            severeRisk: .wind(probability: 0.15),
            fireRisk: .critical
        ))
        #expect(riskProfileChange.current == RiskProfile(
            stormRisk: .enhanced,
            severeRisk: .tornado(probability: 0.30),
            fireRisk: .elevated
        ))
        #expect(committed.weather == weather)
        #expect(committed.lastWeatherLoadAt == initialLoadedAt)
        #expect(committed.activeAlerts.isEmpty)
        #expect(committed.activeMesos.isEmpty)
        #expect(committed.lastHotAlertsLoadAt == loadedAt)
        #expect(committed.lastSlowProductsLoadAt == loadedAt)
    }

    private func makeHarness(
        context: LocationContext,
        query: StormSetupQueryingFake? = nil,
        stormSetupQueryingOverride: (any StormSetupQuerying)? = nil,
        weather: FakeWeatherClient = FakeWeatherClient(result: .success(sampleWeather())),
        airQualityQuerying: AirQualityQueryingFake? = nil,
        alerts: StormSetupTestArcusProvider = StormSetupTestArcusProvider(),
        locationSession: FakeLocationSession? = nil,
        preferences: StormSetupPreferences = .init(stormSetupEnabled: true, detailedIngredientsEnabled: false),
        dateProvider: MutableDateProvider = MutableDateProvider(fixedNow),
        projectionStore: (any HomeProjectionPersisting)? = nil,
        widgetSnapshotRefresher: (any WidgetSnapshotRefreshing)? = nil,
        stormRisk: StormRiskLevel = .enhanced,
        severeRisk: SevereWeatherThreat = .hail(probability: 0.30),
        fireRisk: FireRiskLevel = .elevated,
        activeAlerts: [AlertDTO] = [Watch.sampleWatchRows[0]],
        activeMesos: [MdDTO] = [MD.sampleDiscussionDTOs[0]],
        mapSyncOutcome: SpcMapSyncOutcome = .accepted,
        stormSetupForegroundTimeout: TimeInterval = StormSetupHTTPClient.foregroundTimeout,
        stormSetupFailedAttemptBackoff: TimeInterval = 5 * 60,
        stormSetupDeadlineNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
        stormSetupDeadlineSleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) throws -> StormSetupHarness {
        let container = try TestStore.container(for: [HomeProjection.self])
        let resolvedProjectionStore = projectionStore ?? HomeProjectionStore(modelContainer: container)
        let session = locationSession ?? FakeLocationSession(currentContext: context, preparedContext: context)
        let stormSetupSpc = StormSetupTestSpcProvider(
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            fireRisk: fireRisk,
            activeMesos: activeMesos,
            mapSyncOutcome: mapSyncOutcome
        )
        let arcusProvider = StormSetupTestArcusProvider(activeAlerts: activeAlerts)
        let stormSetupQuery = query ?? StormSetupQueryingFake(
            response: .success(makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: fixedNow.addingTimeInterval(3600)))
        )
        let preferencesReader: @Sendable () async -> StormSetupPreferences = { preferences }
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "StormSetupIngestionTests"),
                spcSync: stormSetupSpc,
                arcusAlertSync: arcusProvider,
                weatherClient: weather,
                locationSession: session,
                snapshotStore: HomeSnapshotStore(
                    spcRisk: stormSetupSpc,
                    spcOutlook: stormSetupSpc,
                    arcusAlerts: arcusProvider,
                    arcusMesos: StubHomeMesoQuery(mesos: activeMesos)
                ),
                projectionStore: resolvedProjectionStore,
                widgetSnapshotRefresher: widgetSnapshotRefresher,
                stormSetupQuerying: stormSetupQueryingOverride ?? stormSetupQuery,
                airQualityQuerying: airQualityQuerying,
                stormSetupPreferencesReader: preferencesReader,
                stormSetupCurrentDate: { dateProvider.date },
                stormSetupForegroundTimeout: stormSetupForegroundTimeout,
                stormSetupFailedAttemptBackoff: stormSetupFailedAttemptBackoff,
                stormSetupDeadlineNow: stormSetupDeadlineNow,
                stormSetupDeadlineSleep: stormSetupDeadlineSleep
            )
        )

        return StormSetupHarness(
            executor: executor,
            projectionStore: resolvedProjectionStore,
            query: stormSetupQuery,
            weather: weather,
            airQualityQuerying: airQualityQuerying,
            locationSession: session,
            dateProvider: dateProvider
        )
    }

    private func makeContext(
        latitude: Double = 39.75,
        longitude: Double = -104.44,
        h3Cell: Int64 = 123_456,
        timestamp: TimeInterval = 100
    ) -> LocationContext {
        let snapshot = LocationSnapshot(
            coordinates: .init(latitude: latitude, longitude: longitude),
            timestamp: Date(timeIntervalSince1970: timestamp),
            accuracy: 25,
            placemarkSummary: "Bennett, CO",
            h3Cell: h3Cell
        )
        let grid = GridPointSnapshot(
            nwsId: "BOU/10,20",
            latitude: snapshot.coordinates.latitude,
            longitude: snapshot.coordinates.longitude,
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
            countyCode: "COC005",
            fireZone: "COZ214",
            countyLabel: "Arapahoe",
            fireZoneLabel: "Front Range"
        )
        return LocationContext(snapshot: snapshot, h3Cell: snapshot.h3Cell ?? 123_456, grid: grid)
    }

    private func makeBackgroundExecutionContext(remainingWork: Duration) -> BackgroundRefreshExecutionContext {
        let clock = ContinuousClock()
        let start = clock.now
        return .init(
            budget: .init(
                start: start,
                completionDeadline: start + remainingWork + .seconds(5),
                finalizationReserve: .seconds(5)
            )
        )
    }

    private func makeStormSetupDTO(
        h3Cell: Int64,
        expiresAt: Date,
        modelRunTime: Date? = nil,
        sourceValidTime: Date? = nil,
        fetchedAt: Date? = nil,
        summary: String? = "The setup is strongly supportive."
    ) -> StormSetupDTO {
        let resolvedModelRunTime = modelRunTime ?? fixedNow.addingTimeInterval(-3600)
        let resolvedSourceValidTime = sourceValidTime ?? fixedNow
        let resolvedFetchedAt = fetchedAt ?? fixedNow

        return StormSetupDTO(
            h3Cell: h3Cell,
            freshness: .init(
                isStale: false,
                isDegraded: false,
                modelRunTime: resolvedModelRunTime,
                sourceValidTime: resolvedSourceValidTime,
                forecastHour: 3,
                fetchedAt: resolvedFetchedAt,
                expiresAt: expiresAt
            ),
            source: .init(
                model: "HRRR",
                product: "Storm Setup",
                domain: "severe",
                fieldSetVersion: "1",
                sourceKind: "production",
                runTime: resolvedModelRunTime,
                validTime: resolvedSourceValidTime,
                forecastHour: 3,
                bbox: .init(toplat: 41.5, leftlon: -104.3, rightlon: -96.2, bottomlat: 36.8),
                primaryDownloadURL: "https://example.invalid/storm-setup"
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
                overall: "strong",
                summary: summary,
                instability: "supportive",
                moisture: "supportive",
                lowLevelRotation: "conditional",
                deepShear: "strong",
                cloudBase: "weak",
                capInhibition: "weak",
                limitingFactors: ["capping"],
                confidence: "high",
                primaryDrivers: ["instability", "shear"],
                stormMode: "supportive",
                stormModeHint: "supportive",
                trend: "conditional",
                compositeSignal: "strong"
            ),
            anvilEvidence: .init(
                status: "available",
                scp: .init(support: "supportive"),
                stp: .init(support: "conditional"),
                ship: .init(support: "weak"),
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

}

private struct StormSetupHarness {
    let executor: HomeIngestionExecutor
    let projectionStore: any HomeProjectionPersisting
    let query: StormSetupQueryingFake
    let weather: FakeWeatherClient
    let airQualityQuerying: AirQualityQueryingFake?
    let locationSession: FakeLocationSession
    let dateProvider: MutableDateProvider
}

// These providers deliberately ignore cancellation. Tests release every continuation after
// verifying the caller finished, so a task-group drain would deadlock the regression.
private actor LocationGatedStormSetupQuery: StormSetupQuerying {
    let responses: [Int64: StormSetupCurrentResponse]
    let gates: [Int64: CancellationGate]

    init(responses: [Int64: StormSetupCurrentResponse], gates: [Int64: CancellationGate]) {
        self.responses = responses
        self.gates = gates
    }

    func fetchCurrentStormSetup(h3Cell: Int64) async throws -> StormSetupCurrentResponse {
        await gates[h3Cell]?.markStarted()
        try await gates[h3Cell]?.wait()
        return try #require(responses[h3Cell])
    }
}

private actor ControlledStormSetupQuery: StormSetupQuerying {
    let response: StormSetupCurrentResponse
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isStarted = false
    private(set) var hasReturned = false

    init(response: StormSetupCurrentResponse) { self.response = response }

    func fetchCurrentStormSetup(h3Cell: Int64) async throws -> StormSetupCurrentResponse {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            isStarted = true
        }
        hasReturned = true
        return response
    }

    func release() { continuation?.resume(); continuation = nil }
}

private actor ControlledStormSetupDeadline {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var seconds: TimeInterval?

    func sleep(seconds: TimeInterval) async throws {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.seconds = seconds
        }
    }

    func release() { continuation?.resume(); continuation = nil }
}

private actor CancellationGate {
    private var isOpen = false
    private var started = 0
    private var settledWaits = 0
    private var cancelledWaits = 0
    private var startedContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var cancelledWaitContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]

    func markStarted() {
        started += 1
        resumeContinuations(&startedContinuations, whenCountReaches: started)
    }

    func wait() async throws {
        defer { settledWaits += 1 }
        while isOpen == false {
            do {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                cancelledWaits += 1
                resumeContinuations(&cancelledWaitContinuations, whenCountReaches: cancelledWaits)
                throw error
            }
        }
    }

    func open() {
        isOpen = true
    }

    func startedCount() -> Int {
        started
    }

    func waitForStartedCount(_ expectedCount: Int) async {
        guard started < expectedCount else { return }
        await withCheckedContinuation { continuation in
            startedContinuations[expectedCount, default: []].append(continuation)
        }
    }

    func cancelledWaitCount() -> Int {
        cancelledWaits
    }

    func waitForCancelledWaitCount(_ expectedCount: Int) async {
        guard cancelledWaits < expectedCount else { return }
        await withCheckedContinuation { continuation in
            cancelledWaitContinuations[expectedCount, default: []].append(continuation)
        }
    }

    func settledWaitCount() -> Int {
        settledWaits
    }

    private func resumeContinuations(
        _ continuations: inout [Int: [CheckedContinuation<Void, Never>]],
        whenCountReaches count: Int
    ) {
        let satisfiedCounts = continuations.keys.filter { $0 <= count }
        for expectedCount in satisfiedCounts {
            let pending = continuations.removeValue(forKey: expectedCount) ?? []
            pending.forEach { $0.resume() }
        }
    }
}

private actor EnrichmentCompletionProbe {
    private var completed = false

    func markCompleted() {
        completed = true
    }

    func isCompleted() -> Bool {
        completed
    }
}

private actor HomeIngestionPublicationRecorder {
    private var publications: [HomeIngestionPublication] = []

    func append(_ publication: HomeIngestionPublication) {
        publications.append(publication)
    }

    func values() -> [HomeIngestionPublication] {
        publications
    }
}

private extension StormSetupDTO {
    var stormSetupCurrentResponse: StormSetupCurrentResponse {
        .init(
            setup: .init(
                h3Cell: h3Cell,
                centroid: .init(latitude: centroid?.latitude ?? 0, longitude: centroid?.longitude ?? 0),
                source: .init(
                    model: .hrrr,
                    product: .wrfsfc,
                    domain: .conus,
                    runTime: freshness.modelRunTime,
                    forecastHour: freshness.forecastHour,
                    validTime: freshness.sourceValidTime,
                    fieldSetVersion: .tornadoV1,
                    bbox: source.bbox.map {
                        .init(
                            leftlon: $0.leftlon,
                            rightlon: $0.rightlon,
                            toplat: $0.toplat,
                            bottomlat: $0.bottomlat
                        )
                    },
                    primaryDownloadURL: URL(string: source.primaryDownloadURL ?? "https://example.invalid/storm-setup"),
                    idxURL: nil
                ),
                surfaceHeightMslM: surfaceHeightMslM,
                freshness: .init(
                    sourceValidTime: freshness.sourceValidTime,
                    modelRunTime: freshness.modelRunTime,
                    forecastHour: freshness.forecastHour,
                    fetchedAt: freshness.fetchedAt,
                    expiresAt: freshness.expiresAt,
                    isStale: freshness.isStale,
                    isDegraded: freshness.isDegraded
                )
            ),
            ingredients: .init(
                canonical: .init(
                    sbcapeJkg: raw.sbcapeJkg,
                    mlcapeJkg: raw.mlcapeJkg,
                    mucapeJkg: raw.mucapeJkg,
                    mlcinJkg: raw.mlcinJkg,
                    dcapeJkg: nil,
                    mllclM: raw.mllclM,
                    tempDewPtDeltaF: raw.tempDewPtDeltaF,
                    threeCapeJkg: raw.threeCapeJkg,
                    lclLfcSeparationM: nil,
                    lapseRate03kmCkm: nil,
                    lapseRate700500mbCkm: nil,
                    shear06kmKt: raw.shear06kmKt,
                    shear03kmKt: nil,
                    shear01kmKt: nil,
                    effectiveShearKt: nil,
                    srh01kmM2s2: raw.srh01kmM2s2,
                    srh03kmM2s2: raw.srh03kmM2s2,
                    effectiveSrhM2s2: nil,
                    supercellComposite: nil,
                    significantTornadoFixed: nil,
                    significantTornadoEffective: nil,
                    significantHail: nil,
                    bunkersRightMotion: nil,
                    bunkersLeftMotion: nil,
                    stormRelativeWind46km: nil,
                    meanWind850300mb: nil,
                    diagnostics: nil,
                    effectiveBulkShearMs: nil,
                    effectiveLayer: nil,
                    stormMotion: nil
                ),
                diagnostics: .empty
            ),
            profileAnalysis: nil,
            tornadoViability: .init(
                overall: .supportive,
                realization: .realized,
                primaryFailureMode: .none,
                confidence: .moderate,
                summary: assessment.summary ?? "",
                details: .init(
                    stormViability: .supportive,
                    supercellViability: .strong,
                    tornadoEfficiency: .supportive,
                    inhibition: .weak,
                    instability: .supportive,
                    moisture: .supportive,
                    cloudBase: .weak,
                    deepShear: .strong,
                    lowLevelRotation: .conditional,
                    lowLevelStretching: .supportive,
                    cloudBaseEfficiency: .supportive,
                    supercellComposite: .strong,
                    tornadoComposite: .supportive,
                    stormMode: .supportive
                ),
                limitingFactors: [.strongCap]
            )
        )
    }
}

private func normalizedStormSetupDTO(_ dto: StormSetupDTO) -> StormSetupDTO {
    StormSetupDTO(response: dto.stormSetupCurrentResponse)
}

private func makeProjectionRecord(
    context: LocationContext,
    updatedAt: Date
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
        timeZoneId: context.grid.timeZoneId,
        locationTimestamp: context.snapshot.timestamp,
        createdAt: updatedAt,
        updatedAt: updatedAt,
        lastViewedAt: nil,
        weather: nil,
        stormRisk: nil,
        severeRisk: nil,
        fireRisk: nil,
        activeAlerts: [],
        activeMesos: [],
        lastHotAlertsLoadAt: nil,
        lastSlowProductsLoadAt: nil,
        lastWeatherLoadAt: nil,
        stormSetupCurrentResponse: nil,
        stormSetup: nil,
        lastStormSetupLoadAt: nil
    )
}

@MainActor
private func makeProjectionStore() throws -> HomeProjectionStore {
    let container = try TestStore.container(for: [HomeProjection.self])
    return HomeProjectionStore(modelContainer: container)
}

private struct ThrowingWidgetSnapshotRefresher: WidgetSnapshotRefreshing {
    func refresh(scope _: WidgetSnapshotChangeScope, input _: WidgetSnapshotRefreshInput) throws {
        throw TestError.failed
    }
}

private final class RecordingWidgetSnapshotRefresher: @unchecked Sendable, WidgetSnapshotRefreshing {
    private let lock = NSLock()
    private var input: WidgetSnapshotRefreshInput?

    func refresh(scope _: WidgetSnapshotChangeScope, input: WidgetSnapshotRefreshInput) throws {
        lock.lock()
        defer { lock.unlock() }
        self.input = input
    }

    func lastInput() -> WidgetSnapshotRefreshInput? {
        lock.lock()
        defer { lock.unlock() }
        return input
    }
}

private actor ThrowingHomeProjectionStore: HomeProjectionPersisting {
    func projection(for context: LocationContext) async throws -> HomeProjectionRecord? {
        nil
    }

    func updateStormSetup(
        _ stormSetup: StormSetupCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        makeProjectionRecord(context: context, updatedAt: loadedAt)
    }

    func updateWeather(
        _ weather: SummaryWeather?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        makeProjectionRecord(context: context, updatedAt: loadedAt)
    }

    func updateAirQuality(
        _ airQuality: AirQualityCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        throw TestError.failed
    }

    func updateSlowProducts(
        stormRisk _: StormRiskLevel?,
        severeRisk _: SevereWeatherThreat?,
        fireRisk _: FireRiskLevel?,
        convectiveSource _: SpcMapSourceIdentity?,
        fireSource _: SpcMapSourceIdentity?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> RiskProfileChange? {
        throw TestError.failed
    }

    func updateHotAlerts(
        alerts: [AlertDTO],
        mesos: [MdDTO],
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        makeProjectionRecord(context: context, updatedAt: loadedAt)
    }

    func commitCore(
        _ commit: HomeProjectionCoreCommit,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionCommitAcknowledgement {
        throw TestError.failed
    }
}

private actor AtomicHomeProjectionStore: HomeProjectionPersisting {
    enum FailurePoint: String, CaseIterable, Sendable {
        case afterWeather
        case afterSlowProducts
        case afterHotAlerts
    }

    struct State: Sendable, Equatable {
        var weather: SummaryWeather?
        var stormRisk: StormRiskLevel?
        var severeRisk: SevereWeatherThreat?
        var fireRisk: FireRiskLevel?
        var activeAlerts: [AlertDTO] = []
        var activeMesos: [MdDTO] = []
        var lastWeatherLoadAt: Date?
        var lastSlowProductsLoadAt: Date?
        var lastHotAlertsLoadAt: Date?
        var updatedAt: Date?
    }

    private var states: [String: State] = [:]
    private var failurePoint: FailurePoint?
    private var projectionReadsFail = false

    func failProjectionReads() {
        projectionReadsFail = true
    }

    func projection(for context: LocationContext) async throws -> HomeProjectionRecord? {
        if projectionReadsFail {
            throw TestError.failed
        }
        guard let state = states[HomeProjection.projectionKey(for: context)] else {
            return nil
        }
        return record(for: state, context: context)
    }

    func updateStormSetup(
        _ stormSetup: StormSetupCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        throw TestError.failed
    }

    func updateWeather(
        _ weather: SummaryWeather?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        throw TestError.failed
    }

    func updateAirQuality(
        _ airQuality: AirQualityCurrentResponse,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        throw TestError.failed
    }

    func updateSlowProducts(
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel?,
        convectiveSource _: SpcMapSourceIdentity?,
        fireSource _: SpcMapSourceIdentity?,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> RiskProfileChange? {
        throw TestError.failed
    }

    func updateHotAlerts(
        alerts: [AlertDTO],
        mesos: [MdDTO],
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionRecord {
        throw TestError.failed
    }

    func commitCore(
        _ commit: HomeProjectionCoreCommit,
        for context: LocationContext,
        loadedAt: Date
    ) async throws -> HomeProjectionCommitAcknowledgement {
        let projectionKey = HomeProjection.projectionKey(for: context)
        let previous = states[projectionKey] ?? State()
        var candidate = previous

        if let weather = commit.weather {
            candidate.weather = weather
            candidate.lastWeatherLoadAt = loadedAt
            try failIfNeeded(.afterWeather)
        }
        if let slowProducts = commit.slowProducts {
            candidate.stormRisk = slowProducts.stormRisk
            candidate.severeRisk = slowProducts.severeRisk
            candidate.fireRisk = slowProducts.fireRisk
            candidate.lastSlowProductsLoadAt = loadedAt
            try failIfNeeded(.afterSlowProducts)
        }
        if let hotAlerts = commit.hotAlerts {
            candidate.activeAlerts = hotAlerts.alerts
            candidate.activeMesos = hotAlerts.mesos
            candidate.lastHotAlertsLoadAt = loadedAt
            try failIfNeeded(.afterHotAlerts)
        }

        candidate.updatedAt = loadedAt
        states[projectionKey] = candidate
        return .init(
            record: record(for: candidate, context: context),
            riskProfileChange: .init(
                previous: RiskProfile(
                    stormRisk: previous.stormRisk,
                    severeRisk: previous.severeRisk,
                    fireRisk: previous.fireRisk
                ),
                current: commit.slowProducts.flatMap {
                    RiskProfile(
                        stormRisk: $0.stormRisk,
                        severeRisk: $0.severeRisk,
                        fireRisk: $0.fireRisk
                    )
                },
                projectionKey: projectionKey,
                locationSummary: context.snapshot.placemarkSummary
            )
        )
    }

    func state(for context: LocationContext) -> State? {
        states[HomeProjection.projectionKey(for: context)]
    }

    func setFailurePoint(_ failurePoint: FailurePoint?) {
        self.failurePoint = failurePoint
    }

    private func failIfNeeded(_ point: FailurePoint) throws {
        guard failurePoint == point else {
            return
        }
        throw TestError.failed
    }

    private func record(for state: State, context: LocationContext) -> HomeProjectionRecord {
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
            timeZoneId: context.grid.timeZoneId,
            locationTimestamp: context.snapshot.timestamp,
            createdAt: state.updatedAt ?? .distantPast,
            updatedAt: state.updatedAt ?? .distantPast,
            lastViewedAt: nil,
            weather: state.weather,
            stormRisk: state.stormRisk,
            severeRisk: state.severeRisk,
            fireRisk: state.fireRisk,
            activeAlerts: state.activeAlerts,
            activeMesos: state.activeMesos,
            lastHotAlertsLoadAt: state.lastHotAlertsLoadAt,
            lastSlowProductsLoadAt: state.lastSlowProductsLoadAt,
            lastWeatherLoadAt: state.lastWeatherLoadAt
        )
    }
}

private actor StormSetupQueryingFake: StormSetupQuerying {
    enum Response {
        case success(StormSetupDTO)
        case aggregate(StormSetupCurrentResponse)
        case failure(Error)
    }

    private var response: Response
    private let gate: CancellationGate?
    private let marksBackgroundDeadlineAfterGate: Bool
    private var requests: [QueryRecord] = []

    struct QueryRecord: Sendable, Equatable {
        let h3Cell: Int64
        let executionMode: HTTPExecutionMode
    }

    init(
        response: Response,
        gate: CancellationGate? = nil,
        marksBackgroundDeadlineAfterGate: Bool = false
    ) {
        self.response = response
        self.gate = gate
        self.marksBackgroundDeadlineAfterGate = marksBackgroundDeadlineAfterGate
    }

    func fetchCurrentStormSetup(h3Cell: Int64) async throws -> StormSetupCurrentResponse {
        requests.append(.init(h3Cell: h3Cell, executionMode: HTTPExecutionMode.current))
        await gate?.markStarted()
        if let gate {
            try await gate.wait()
        }
        if marksBackgroundDeadlineAfterGate {
            await BackgroundRefreshExecutionContext.current?.deadlineState.markExceeded()
            throw CancellationError()
        }

        switch response {
        case .success(let stormSetup):
            return stormSetup.stormSetupCurrentResponse
        case .aggregate(let response):
            return response
        case .failure(let error):
            throw error
        }
    }

    func requestCount() -> Int {
        requests.count
    }

    func executionModes() -> [HTTPExecutionMode] {
        requests.map { $0.executionMode }
    }

    func setResponse(_ response: Response) {
        self.response = response
    }
}

private actor AirQualityQueryingFake: AirQualityQuerying {
    enum Response {
        case success(AirQualityCurrentResponse?)
        case failure(Error)
    }

    private var response: Response
    private let gate: CancellationGate?
    private var requests: [(h3Cell: Int64, executionMode: HTTPExecutionMode)] = []

    init(response: Response = .success(nil), gate: CancellationGate? = nil) {
        self.response = response
        self.gate = gate
    }

    func fetchCurrentAirQuality(h3Cell: Int64) async throws -> AirQualityCurrentResponse? {
        requests.append((h3Cell, HTTPExecutionMode.current))
        await gate?.markStarted()
        if let gate {
            try await gate.wait()
        }

        switch response {
        case .success(let response):
            return response
        case .failure(let error):
            throw error
        }
    }

    func requestCount() -> Int {
        requests.count
    }

    func executionModes() -> [HTTPExecutionMode] {
        requests.map(\.executionMode)
    }

    func setResponse(_ response: Response) {
        self.response = response
    }
}

private func makeAggregateProfileAnalysisResponse() -> AnvilAnalyzeProfileResponse {
    .init(
        effectiveLayer: .init(status: "available", basePressureMb: 900, topPressureMb: 750, baseMetersAgl: 800, topMetersAgl: 1_800),
        stormMotion: .init(status: "available", bunkersRight: nil),
        mucape: 2_200,
        mlcape: 1_850,
        mlcin: -42,
        mllclMetersAgl: 980,
        effectiveSrh: 135,
        effectiveBulkShearMs: 24.5,
        scp: 0.7,
        stpCin: 0.9,
        stpFixed: 1.2,
        ship: 2.1,
        srh01km: nil,
        srh03km: nil,
        sbcape: nil,
        sbcin: nil,
        bulkShear06kmMs: nil,
        lapserate03km: nil,
        threeCapeJkg: nil,
        quality: .init(profileLevelCount: 36, warnings: [])
    )
}

private func stormSetupMapSource(revision: TimeInterval) -> SpcMapSourceIdentity {
    .forecast(
        issued: Date(timeIntervalSince1970: revision * 100),
        valid: Date(timeIntervalSince1970: revision * 100 + 10),
        expires: Date(timeIntervalSince1970: revision * 100 + 90)
    )
}

private func acceptedStormSetupMapSyncOutcome(revision: TimeInterval) -> SpcMapSyncOutcome {
    let source = stormSetupMapSource(revision: revision)
    return .init(
        convective: .accepted,
        fire: .accepted,
        convectiveSource: source,
        fireSource: source
    )
}

private actor StormSetupTestSpcProvider: SpcSyncing, SpcRiskQuerying, SpcOutlookQuerying {
    private var syncMesoscaleCalls = 0
    private var syncMapProductsCalls = 0
    private var syncConvectiveOutlooksCalls = 0
    private var stormRiskCalls = 0
    private var severeRiskCalls = 0
    private var fireRiskCalls = 0
    private var activeMesosCalls = 0
    private var outlookCalls = 0

    private let stormRisk: StormRiskLevel
    private let severeRisk: SevereWeatherThreat
    private let fireRisk: FireRiskLevel
    private let activeMesos: [MdDTO]
    private let outlooks: [ConvectiveOutlookDTO]
    private let mapSyncOutcome: SpcMapSyncOutcome

    init(
        stormRisk: StormRiskLevel = .enhanced,
        severeRisk: SevereWeatherThreat = .hail(probability: 0.30),
        fireRisk: FireRiskLevel = .elevated,
        activeMesos: [MdDTO] = [MD.sampleDiscussionDTOs[0]],
        outlooks: [ConvectiveOutlookDTO] = [],
        mapSyncOutcome: SpcMapSyncOutcome = .accepted
    ) {
        self.stormRisk = stormRisk
        self.severeRisk = severeRisk
        self.fireRisk = fireRisk
        self.activeMesos = activeMesos
        self.outlooks = outlooks
        self.mapSyncOutcome = mapSyncOutcome
    }

    func sync() async {}

    func syncMapProducts() async {
        syncMapProductsCalls += 1
    }

    func syncMapProductsOutcome() async -> SpcMapSyncOutcome {
        syncMapProductsCalls += 1
        return mapSyncOutcome
    }

    func revalidateMapProductsForFireProjection() async -> SpcMapSyncOutcome {
        let outcome = await syncMapProductsOutcome()
        guard outcome == .accepted else { return outcome }
        let now = Date()
        return .init(
            convective: .accepted, fire: .accepted,
            fireSource: .forecast(issued: now, valid: now, expires: now.addingTimeInterval(3600)),
            fireTransportSource: .live
        )
    }

    func syncTextProducts() async {}

    func syncConvectiveOutlooks() async -> SpcOutlookSyncOutcome {
        syncConvectiveOutlooksCalls += 1
        return .accepted
    }

    func syncMesoscaleDiscussions() async -> SpcMesoSyncOutcome {
        syncMesoscaleCalls += 1
        return .accepted
    }

    func getStormRisk(for point: CLLocationCoordinate2D) async throws -> StormRiskLevel {
        stormRiskCalls += 1
        return stormRisk
    }

    func getSevereRisk(for point: CLLocationCoordinate2D) async throws -> SevereWeatherThreat {
        severeRiskCalls += 1
        return severeRisk
    }

    func getActiveMesos(at time: Date, for point: CLLocationCoordinate2D) async throws -> [MdDTO] {
        activeMesosCalls += 1
        return activeMesos
    }

    func getFireRisk(for point: CLLocationCoordinate2D) async throws -> FireRiskLevel {
        fireRiskCalls += 1
        return fireRisk
    }

    func getLatestConvectiveOutlook() async throws -> ConvectiveOutlookDTO? {
        outlookCalls += 1
        return outlooks.max(by: { $0.published < $1.published })
    }

    func getConvectiveOutlooks() async throws -> [ConvectiveOutlookDTO] {
        outlookCalls += 1
        return outlooks
    }
}

private actor StormSetupTestArcusProvider: ArcusAlertSyncing, ArcusAlertQuerying {
    private var syncCalls = 0
    private var queryCalls = 0
    private let activeAlerts: [AlertDTO]

    init(activeAlerts: [AlertDTO] = [Watch.sampleWatchRows[0]]) {
        self.activeAlerts = activeAlerts
    }

    func sync(context: LocationContext) async -> ArcusLocationSyncOutcome {
        syncCalls += 1
        return .accepted
    }

    func syncRemoteAlert(id: String, revisionSent: Date?) async -> ArcusRemoteAlertSyncOutcome { .accepted }

    func getActiveAlerts(context: LocationContext) async throws -> [AlertDTO] {
        queryCalls += 1
        return activeAlerts
    }

    func getActiveWarningGeometries(on date: Date) async throws -> [ActiveWarningGeometry] {
        []
    }

    func getAlert(id: String) async throws -> AlertDTO? {
        nil
    }
}

private actor FakeWeatherClient: HomeWeatherQuerying {
    private let result: HomeWeatherRefreshResult
    private var calls = 0

    init(result: HomeWeatherRefreshResult) {
        self.result = result
    }

    func currentWeather(for location: CLLocation) async -> HomeWeatherRefreshResult {
        calls += 1
        return result
    }

    func callCount() -> Int {
        calls
    }
}

@MainActor
private final class FakeLocationSession: HomeLocationContextPreparing, HomeContextPreparing {
    var currentContext: LocationContext?
    var preparedContext: LocationContext?

    init(currentContext: LocationContext?, preparedContext: LocationContext?) {
        self.currentContext = currentContext
        self.preparedContext = preparedContext
    }

    func prepareCurrentLocationContext(
        requiresFreshLocation: Bool,
        showsAuthorizationPrompt: Bool,
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        authorizationTimeout: Double,
        locationTimeout: Double,
        maximumAcceptedLocationAge: TimeInterval,
        placemarkTimeout: Double
    ) async -> LocationContext? {
        preparedContext
    }

    func currentPreparedContext() async -> LocationContext? {
        currentContext
    }
}

private final class MutableDateProvider: Sendable {
    private let storedDate: Mutex<Date>
    private let storedInstant = Mutex(ContinuousClock().now)

    var deadlineNow: ContinuousClock.Instant { storedInstant.withLock { $0 } }

    func advance(by seconds: TimeInterval) {
        storedDate.withLock { $0 = $0.addingTimeInterval(seconds) }
        storedInstant.withLock { $0 = $0.advanced(by: .seconds(seconds)) }
    }

    var date: Date {
        get { storedDate.withLock { $0 } }
        set { storedDate.withLock { $0 = newValue } }
    }

    init(_ date: Date) {
        storedDate = Mutex(date)
    }
}

private enum TestError: Error {
    case failed
}

private let fixedNow = Date(timeIntervalSinceReferenceDate: 1_000_000)

private func makeStormSetupAlert(title: String, issued: Date, ends: Date) -> AlertDTO {
    AlertDTO(
        id: UUID().uuidString,
        messageId: nil,
        currentRevisionSent: nil,
        title: title,
        headline: title,
        issued: issued,
        expires: ends,
        ends: ends,
        messageType: "Alert",
        sender: nil,
        severity: "Severe",
        urgency: "Immediate",
        certainty: "Observed",
        description: "Alert",
        instruction: nil,
        response: nil,
        areaSummary: "Area",
        geometryData: nil,
        tornadoDetection: nil,
        tornadoDamageThreat: nil,
        maxWindGust: nil,
        maxHailSize: nil,
        windThreat: nil,
        hailThreat: nil,
        thunderstormDamageThreat: nil,
        flashFloodDetection: nil,
        flashFloodDamageThreat: nil
    )
}

@MainActor
private func waitUntil(
    timeout: TimeInterval,
    pollInterval: TimeInterval = 0.01,
    condition: @escaping @MainActor () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: .seconds(pollInterval))
    }
    return await condition()
}

private func makeAirQualityResponse() throws -> AirQualityCurrentResponse {
    let json = """
    {"aqi":121,"category":{"identifier":3,"name":"Unhealthy for Sensitive Groups"},"primaryPollutant":"PM2.5","observedAt":"2026-07-12T21:00:00Z","sourceIdentifier":"airnow"}
    """
    return try DecoderFactory.iso8601.decode(AirQualityCurrentResponse.self, from: Data(json.utf8))
}

private func sampleWeather() -> SummaryWeather {
    SummaryWeather(
        temperature: .init(value: 72, unit: .fahrenheit),
        symbolName: "sun.max.fill",
        conditionText: "Clear",
        asOf: fixedNow,
        dewPoint: .init(value: 54, unit: .fahrenheit),
        humidity: 0.45,
        windSpeed: .init(value: 15, unit: .milesPerHour),
        windGust: .init(value: 24, unit: .milesPerHour),
        windDirection: "NW",
        pressure: .init(value: 29.92, unit: .inchesOfMercury),
        pressureTrend: "steady"
    )
}
