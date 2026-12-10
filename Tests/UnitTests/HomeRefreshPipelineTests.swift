import CoreLocation
import Foundation
import OSLog
import SwiftData
import SwiftUI
import Testing
import ArcusCore
@testable import SkyAware

@Suite("Home Refresh Pipeline", .serialized)
@MainActor
struct HomeRefreshPipelineTests {
    @Test(arguments: [false, true])
    func foregroundHomeCompletesWhileWSSIIsSuspended(atCommit: Bool) async throws {
        let fixture = SyncFixture()
        let replacement = fixture.replacingFirstSlot()
        let body = try replacement.manifest(advertised: 1)
        let release = DispatchSemaphore(value: 0)
        let suspended = AsyncStream<Void>.makeStream()
        let suspendWSSI: @Sendable () throws -> Void = {
            suspended.continuation.yield()
            guard release.wait(timeout: .now() + 15) == .success else {
                Issue.record("Home did not finish while WSSI was suspended")
                throw CancellationError()
            }
        }
        let container = try TestStore.container(for: [
            WSSIAcceptedSlot.self, WSSIStoredManifest.self, HomeProjection.self
        ])
        let context = makeContext(latitude: 0.25, longitude: 0.75)
        let time = try Date.ISO8601FormatStyle().parse("2026-11-24T00:00:00Z")
        let originalManifest = try fixture.manifest(advertised: 1)
        let seed = WSSIAcceptedStore(modelContainer: container)
        let manifest = try await seed.saveManifest(originalManifest, eTag: nil, replacing: nil)
        let originalBody = try #require(try fixture.response(for: fixture.paths[0], manifest: originalManifest).data)
        try await seed.acceptGeometry(originalBody, eTag: nil, product: .overallImpact, day: 1,
                                      manifestGeneration: manifest.generation)
        let http = SyncHTTP { request, _ in
            if !atCommit {
                try suspendWSSI()
                throw URLError(.notConnectedToInternet)
            }
            return try replacement.response(for: request.path, manifest: body)
        }
        let wssi = WSSIForeground(
            client: ForgeWSSIClient(origin: URL(string: "https://wssi.example.test")!, http: http),
            container: container,
            save: { modelContext in
                if modelContext.insertedModelsArray.contains(where: { $0 is WSSIAcceptedSlot }) {
                    #expect(!Thread.isMainThread)
                    try suspendWSSI()
                }
                try modelContext.save()
            },
            currentLocation: { .init(context.snapshot) }
        )
        let watch = Watch.sampleWatchRows[0]
        func makeHome(projections: HomeProjectionStore, feeds: FeedStateStore?) -> any HomeIngestionCoordinating {
            makeCoordinator(
                spc: FakeSpcProvider(), alerts: FakeAlertProvider(activeAlerts: [watch]),
                weather: FakeWeatherClient(weather: sampleWeather()),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                homeProjectionStore: projections, feedStateStore: feeds, wssi: wssi
            )
        }
        let control = makeHome(
            projections: HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self])),
            feeds: nil
        )
        let request = HomeIngestionRequest(trigger: .foregroundActivate, locationContext: context)
        let disabled = try await control.enqueueAndWait(request)
        #expect(disabled.alerts == [watch])
        #expect(await http.requests.isEmpty)

        await wssi.setEnabled(true)
        _ = try await control.enqueueAndWait(.backgroundRefresh, locationContext: context)
        _ = try await control.enqueueAndWait(.sessionTick, locationContext: context)
        #expect(await http.requests.isEmpty)

        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feeds = FeedStateStore(directoryURL: directory)
        let coordinator = makeHome(projections: HomeProjectionStore(modelContainer: container), feeds: feeds)
        let published = AsyncStream<HomeIngestionCorePublication>.makeStream()
        let home = Task {
            try await coordinator.enqueueAndWait(request, progress: nil) { event in
                if case .core(let core) = event.stage { published.continuation.yield(core) }
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            suspended.continuation.finish()
        }
        defer { timeout.cancel() }
        var suspension = suspended.stream.makeAsyncIterator()
        try #require(await suspension.next() != nil, "Home did not admit WSSI")
        defer { release.signal() }
        let enabled = try await home.value
        published.continuation.finish()
        var publications = published.stream.makeAsyncIterator()
        #expect(await publications.next()?.alerts == [watch])
        #expect(enabled.alerts == disabled.alerts)
        #expect(enabled.locationContext == disabled.locationContext)
        #expect(enabled.weather == disabled.weather)
        let key = HomeProjection.projectionKey(for: context)
        let hot = try #require(await feeds.record(for: "home.hot.\(key)"))
        let weather = try #require(await feeds.record(for: "home.weather.\(key)"))
        #expect(hot.generation == 1)
        #expect(weather.generation == 1)
        let hotFreshness = try #require(enabled.freshness.lastHotFeedSyncAt)
        let durableHotFreshness = try #require(hot.lastCanonicalAcceptanceAt)
        // FeedStateStore writes ISO 8601 dates at whole-second precision.
        #expect(floor(hotFreshness.timeIntervalSince1970) == durableHotFreshness.timeIntervalSince1970)
        #expect(weather.lastCanonicalAcceptanceAt != nil)
        #expect(enabled.freshness.lastWeatherSyncAt == weather.lastCanonicalAcceptanceAt)

        let cached = try #require(try await wssi.assessment(at: time))
        #expect(cached.periods[0].assessment.impact == .match(.minor))
        let old = try await wssi.geometry(product: .overallImpact, day: 1, revision: fixture.revisions[0], at: time)
        #expect(old?.revision.revision == fixture.revisions[0])
        #expect(try await wssi.geometry(product: .overallImpact, day: 1,
                                       revision: replacement.revisions[0], at: time) == nil)
        release.signal()
        await wssi.waitForRefresh()
        let current = try #require(try await wssi.assessment(at: time))
        #expect(current.periods[0].assessment.impact == .match(atCommit ? .major : .minor))
        #expect(current.periods[0].assessment.revision?.revision ==
            (atCommit ? replacement.revisions[0] : fixture.revisions[0]))
        if atCommit {
            #expect(try await wssi.geometry(product: .overallImpact, day: 1,
                                           revision: fixture.revisions[0], at: time) == nil)
            let accepted = try await wssi.geometry(product: .overallImpact, day: 1,
                                                  revision: replacement.revisions[0], at: time)
            #expect(accepted?.geometry.features.first?.properties.severity == .major)
        }
    }

    @Test func wssiRequiresFreshAcceptedPointWithoutNWSContext() async throws {
        let fixture = SyncFixture()
        let old = makeContext(latitude: 0.25, longitude: 0.75)
        let new = makeContext(latitude: 10, longitude: 10, h3Cell: 2, timestamp: 401)
        let clock = PresenceScenario()
        clock.now = old.snapshot.timestamp.addingTimeInterval(300)
        var observation = old.snapshot
        let session = LocationSession(
            locationClient: LocationClient(snapshot: { await MainActor.run { observation } },
                                           updates: { AsyncStream { $0.finish() } }),
            locationManager: LocationManager(manager: PresenceAuthorization(), onUpdate: { _ in .accepted }),
            locationContextResolver: PresenceContextResolver(context: old, offline: true),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(),
            presenceNow: { clock.now }
        )
        session.currentContext = old
        session.currentSnapshot = old.snapshot
        #expect(session.acceptedCurrentPoint(at: clock.now - 1) == old.snapshot)
        #expect(session.acceptedCurrentPoint(at: clock.now) == nil)
        let container = try TestStore.container(for: [WSSIAcceptedSlot.self, WSSIStoredManifest.self])
        let store = WSSIAcceptedStore(modelContainer: container)
        let manifest = try fixture.manifest(advertised: 1)
        let saved = try await store.saveManifest(manifest, eTag: nil, replacing: nil)
        let body = try #require(try fixture.response(for: fixture.paths[0], manifest: manifest).data)
        try await store.acceptGeometry(body, eTag: nil, product: .overallImpact, day: 1,
                                       manifestGeneration: saved.generation)
        let wssi = WSSIForeground(
            client: ForgeWSSIClient(origin: URL(string: "https://wssi.example.test")!,
                                    http: SyncHTTP { _, _ in throw URLError(.notConnectedToInternet) }),
            container: container,
            currentLocation: { await session.acceptedPointObservation().flatMap(WSSIAcceptedAssessment.Location.init) }
        )
        let time = try Date.ISO8601FormatStyle().parse("2026-11-24T00:00:00Z")
        await wssi.setEnabled(true)
        let atAgeLimit = try #require(try await wssi.assessment(at: time))
        #expect(atAgeLimit.periods[0].assessment.impact == .match(.minor))
        #expect(atAgeLimit.location.observedAt == old.snapshot.timestamp)

        clock.now = new.snapshot.timestamp
        _ = await session.prepareCurrentLocationContext(requiresFreshLocation: true, showsAuthorizationPrompt: false)
        #expect(session.currentContext == nil)
        #expect(try await wssi.assessment(at: time) == nil)

        observation = new.snapshot
        session.currentSnapshot = new.snapshot
        #expect(session.acceptedCurrentPoint(at: clock.now) == new.snapshot)
        await wssi.offerRefresh()
        await wssi.waitForRefresh()
        let moved = try #require(try await wssi.assessment(at: time))
        #expect(moved.location == .init(point: .init(new.snapshot.coordinates), h3Cell: new.h3Cell,
                                       observedAt: new.snapshot.timestamp))
        #expect(moved.periods[0].assessment.impact == .noMatchUnknownApplicability)

        session.accuracyAuthorization = .reducedAccuracy
        #expect(session.acceptedCurrentPoint(at: clock.now) == nil)
        #expect(try await wssi.assessment(at: time) == nil)
    }

    enum OvernightRestoration: String, CaseIterable {
        case fireFirst, day1First, acquisitionFailed, winterReadFailed
    }

    @Test("Today restores an expired assessment through independent foreground results",
          arguments: OvernightRestoration.allCases)
    func overnightAwarenessHandoff(order: OvernightRestoration) async throws {
        typealias Day1 = HomeVisibleRevision.Day1
        let clock = PresenceScenario()
        let morning = clock.now
        let old = makeContext(timestamp: (morning - 8 * 3_600).timeIntervalSince1970)
        let fresh = makeContext(timestamp: morning.timeIntervalSince1970)
        let succeeds = order != .acquisitionFailed
        let fireSettlesFirst = order != .day1First
        enum ReadError: Error { case unavailable }
        let acquisition = SyncGate()
        var providerObservation = old.snapshot
        let session = LocationSession(
            locationClient: LocationClient(snapshot: { await MainActor.run { providerObservation } },
                                           updates: { AsyncStream { $0.finish() } }),
            locationManager: LocationManager(manager: PresenceAuthorization(), onUpdate: { _ in .accepted },
                                             foregroundUpdates: { _ in }),
            locationContextResolver: PresenceContextResolver(context: fresh, offline: !succeeds, preparation: acquisition),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(), presenceNow: { clock.now }
        )
        session.currentSnapshot = old.snapshot
        session.currentContext = old
        session.startupState = .ready
        let day1Revision = UUID()
        let source = SpcMapSourceIdentity.forecast(
            issued: old.snapshot.timestamp, valid: old.snapshot.timestamp, expires: morning + 3_600
        )
        func day1(_ point: LocationSnapshot) -> Day1.Evaluation {
            .init(
                request: .init(observation: point.withoutPlacemark, revision: day1Revision),
                risk: .init(revision: day1Revision, source: source, acceptedAt: old.snapshot.timestamp,
                            storm: .allClear, severe: .allClear,
                            latitude: point.coordinates.latitude, longitude: point.coordinates.longitude)
            )
        }
        let fireSource = SPCAcceptedFire(
            issued: old.snapshot.timestamp, valid: old.snapshot.timestamp, expires: morning + 3_600,
            acceptedAt: old.snapshot.timestamp, transportSource: "fixture",
            payloadDigest: Data(), geometryRowIDs: [UUID()], previous: nil
        )
        func fire(_ point: LocationSnapshot, _ risk: FireRiskLevel) -> HomeFireProjectionRecord {
            .init(observation: point, revision: fireSource.id, risk: risk, acceptingProcess: nil)
        }
        let oldWinterPoint = try #require(WSSIAcceptedAssessment.Location(old.snapshot))
        func winter(_ point: WSSIAcceptedAssessment.Location) -> WSSIAcceptedAssessment {
            let revision = WSSIAcceptedRevision(
                revision: UUID(), issuedAt: old.snapshot.timestamp, validFrom: old.snapshot.timestamp,
                validTo: morning + 3_600, gisFileDate: nil, gisIngestDate: nil,
                retrievedAt: old.snapshot.timestamp, geometryPath: "/geometry"
            )
            return .init(location: point, periods: [.init(assessment: .init(
                product: .overallImpact, day: 1, point: point.point, revision: revision,
                validity: .valid, sourceStatus: .available, pollHealth: .successful, impact: .match(.minor)
            ), coverage: .unknown)], refreshStatus: .notAttempted)
        }
        var day1Evaluation = day1(old.snapshot)
        var fireRecord = fire(old.snapshot, .clear)
        var fireReassessment = HomeVisibleRevision.Fire.ForegroundReassessment()
        var acceptedWinter: WSSIAcceptedAssessment? = winter(oldWinterPoint)
        var winterRead: TodayWinterImpactsInputs.AssessmentRead?
        var failedWinterPoint: WSSIAcceptedAssessment.Location?
        var foreground = true
        let winterInputs = TodayWinterImpactsInputs(
            accepted: .init(get: { acceptedWinter }, set: { acceptedWinter = $0 }),
            refreshActive: .constant(true), locationAt: {
                session.acceptedCurrentPoint(at: $0).flatMap(WSSIAcceptedAssessment.Location.init)
            }, locationExpiry: { session.acceptedPointExpiresAt }, isEnabled: { true },
            stationarySinceAt: { _ in old.snapshot.timestamp },
            restoringPointAt: {
                TodayWinterImpactsInputs.restoringLocation(in: session, at: $0, foreground: foreground)
                    .flatMap(WSSIAcceptedAssessment.Location.init)
            },
            assessmentRead: .init(get: { winterRead }, set: { winterRead = $0 }),
            failedAssessmentPoint: .init(get: { failedWinterPoint }, set: { failedWinterPoint = $0 })
        )
        let pipeline = HomeRefreshPipeline()
        let store = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let cached = try await store.commitCore(.init(weather: .some(sampleWeather())), for: old, loadedAt: old.snapshot.timestamp)
        var visible = HomeVisibleRevision(core: cached.record, alerts: nil, enrichment: nil)
        func panel() -> PrimaryAwarenessPanel {
            let now = clock.now
            let point = session.acceptedCurrentPoint(at: now)
            let presentation = HomeView.presentationSnapshot(
                now: now, visibleRevision: visible, startupProjection: nil, currentContext: session.currentContext,
                pipeline: pipeline, isUITestStaticMode: false, acceptedLocation: session.acceptedLocationForPresentation,
                fire: .current(fireRecord, point: point, source: fireSource, at: now,
                               completed: fireReassessment.completed,
                               isForegroundResolving: foreground && point.map(fireReassessment.isResolving) == true),
                day1: .select(request: point.map { .init(observation: $0.withoutPlacemark, revision: day1Revision) },
                              evaluation: day1Evaluation, canAssess: true, foreground: foreground),
                expiredPoint: session.expiredAssessmentPoint(at: now, foreground: foreground)
            )
            return .init(
                stormRisk: presentation.stormRisk, severeRisk: presentation.severeRisk, fireRisk: presentation.fireRisk,
                alerts: presentation.alerts, todayContentState: .cachedRefreshing,
                resolutionState: .init(localFireAssessment: presentation.localFireAssessment, day1: presentation.day1),
                showsOfflineToken: false, onOpenMapLayer: { _ in }, onOpenAlerts: {},
                winter: winterInputs.display(at: now, timeZone: nil, openDetail: { _ in })
            )
        }
        func outlookTitle() -> String {
            String(localized: winterInputs.emptyOutlookTitle(winterInputs.projection(at: clock.now), at: clock.now))
        }
        func record(_ step: String, scheme: ColorScheme = .light) {
            let renderer = ImageRenderer(content: panel().frame(width: 360).padding()
                .background(.skyAwareBackground).environment(\.colorScheme, scheme))
            renderer.scale = 2
            if let png = renderer.uiImage?.pngData() {
                Attachment.record(png, named: "overnight-\(order.rawValue)-\(step).png")
            } else {
                Issue.record("Could not render \(step)")
            }
        }

        clock.now = old.snapshot.timestamp
        #expect(winterInputs.beginReading(winterInputs.readTarget(at: clock.now, session: session)) == oldWinterPoint)
        #expect(panel().primaryState == .quietWithWinterForecast, "Routine activity does not displace applicable meaning")
        #expect(panel().winter?.showsResolvingRail == false)
        clock.now = morning
        session.handleScenePhaseChange(.active)
        defer { session.handleScenePhaseChange(.inactive) }
        #expect(session.acceptedCurrentPoint(at: clock.now) == nil)
        let waiting = winterInputs.readTarget(at: clock.now, session: session)
        #expect(waiting == .awaitingPoint)
        #expect(winterInputs.beginReading(waiting) == nil)
        #expect(acceptedWinter?.location == oldWinterPoint, "A nil point must not clear the accepted rail's structure")
        #expect(panel().primaryState == .unavailable, "Expiry alone does not admit work")
        #expect(panel().winter?.showsResolvingRail == false)

        let prepare = Task {
            await session.prepareCurrentLocationContext(requiresFreshLocation: true, showsAuthorizationPrompt: false)
        }
        await acquisition.waitUntilSuspended()
        #expect(session.acceptedCurrentPoint(at: clock.now) == nil)
        #expect(panel().primaryState.title == "Local Assessment")
        #expect(panel().stormCardValue == "Getting risk…" && panel().fireValue == "Getting risk…")
        #expect(outlookTitle() == "Assessing winter impacts…")
        #expect(panel().winter?.showsResolvingRail == true)
        #expect(panel().winter?.projection.morningDay == nil)
        #expect(panel().winter?.projection.railDay(winterOwnsHero: false) == nil)
        record("awaiting-fix")
        session.handleScenePhaseChange(.inactive)
        foreground = false
        #expect(panel().primaryState == .unavailable)
        #expect(panel().winter?.showsResolvingRail == false)
        session.handleScenePhaseChange(.active)
        foreground = true
        #expect(panel().primaryState.title == "Local Assessment", "Returning can join the still-admitted preparation")

        if succeeds { providerObservation = fresh.snapshot }
        await acquisition.release()
        let context = await prepare.value
        #expect((context != nil) == succeeds)
        if !succeeds {
            #expect(session.acceptedCurrentPoint(at: clock.now) == nil)
            let terminal = winterInputs.readTarget(at: clock.now, session: session)
            #expect(terminal == .unavailable)
            #expect(winterInputs.beginReading(terminal) == nil)
            #expect(acceptedWinter == nil)
            #expect(panel().primaryState == .unavailable)
            #expect(panel().winter?.showsResolvingRail == false)
            #expect(outlookTitle() != "Assessing winter impacts…")
            record("unavailable")
            return
        }

        let newPoint = try #require(session.acceptedCurrentPoint(at: morning))
        let winterPoint = try #require(WSSIAcceptedAssessment.Location(newPoint))
        #expect(winterInputs.beginReading(winterInputs.readTarget(at: clock.now, session: session)) == winterPoint)
        let pendingFireOffer = fireReassessment.begin(newPoint)
        let offer = try #require(pendingFireOffer)
        #expect(panel().primaryState.title == "Local Assessment")
        #expect(panel().winter?.projection.railDay(winterOwnsHero: false) == nil)
        #expect(panel().winter?.showsResolvingRail == true, "The new exact capture does not drop the admitted neutral rail")
        #expect(outlookTitle() == "Assessing winter impacts…")
        await winterInputs.readAssessment(for: winterPoint, now: { clock.now }, reduceMotion: true) { nil }
        #expect(panel().winter?.showsResolvingRail == true, "A held read is not terminal")

        let winterGate = SyncGate()
        let read = Task {
            await winterInputs.readAssessment(for: winterPoint, now: { clock.now }, reduceMotion: true) {
                await winterGate.suspend()
                if order == .winterReadFailed { throw ReadError.unavailable }
                return winter(winterPoint)
            }
        }
        await winterGate.waitUntilSuspended()

        if fireSettlesFirst {
            fireRecord = fire(newPoint, .critical)
            fireReassessment.finish(offer, projection: fireRecord)
            #expect(panel().primaryState == .fire(.critical))
            fireRecord = fire(newPoint, .clear)
            #expect(panel().fireValue == "None")
        } else {
            day1Evaluation = day1(newPoint)
            #expect(panel().stormCardValue == StormRiskLevel.allClear.message)
        }
        #expect(panel().primaryState.title == "Local Assessment")
        visible.presentedAlerts = [Self.fireOverlapWarning(at: clock.now)]
        #expect(panel().primaryState.source == .alert)
        record("urgent")
        visible.presentedAlerts = []

        if fireSettlesFirst {
            day1Evaluation = day1(newPoint)
            #expect(panel().primaryState.title == "Local Assessment", "A missing winter rail is not a settled assessment")
            #expect(panel().winter?.showsResolvingRail == true)
            if order == .fireFirst {
                record("awaiting-winter")
                record("awaiting-winter-dark", scheme: .dark)
            }
        }
        await winterGate.release()
        await read.value
        if order == .winterReadFailed {
            #expect(acceptedWinter == nil && failedWinterPoint == winterPoint)
            #expect(panel().winter?.showsResolvingRail == false && panel().winter?.isAssessmentPending == false)
            #expect(outlookTitle() == "Forecast unavailable")
            record("winter-unavailable")
            return
        }
        if order == .day1First {
            #expect(panel().winter?.projection.railDay(winterOwnsHero: false) != nil)
            #expect(panel().primaryState.title == "Local Assessment", "Fire is still pending")
            fireRecord = fire(newPoint, .clear)
            fireReassessment.finish(offer, projection: fireRecord)
        }
        #expect(panel().primaryState == .quietWithWinterForecast)
        #expect(panel().winter?.showsResolvingRail == false)
        record("restored")
    }

    private final class PresenceScenario {
        var now = Date()
    }

    private final class PresenceAuthorization: CLLocationManager {
        var simulatedStatus: CLAuthorizationStatus = .authorizedWhenInUse
        override var authorizationStatus: CLAuthorizationStatus { simulatedStatus }
    }

    private final class ManualPresenceAuthorization: CLLocationManager {
        override var authorizationStatus: CLAuthorizationStatus { .authorizedWhenInUse }
        override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }

        // This fixture drives session authorization directly across suspension points.
        override var delegate: (any CLLocationManagerDelegate)? {
            get { nil }
            set {}
        }
    }

    private actor PresenceRecorder: LocationPresenceEnqueuing {
        var count = 0
        var succeeds = false
        func enqueuePresence(_ observation: LocationSnapshot, source: LocationUploadSource,
                             reason: LocationUploadReason) async -> Bool {
            count += 1
            return succeeds
        }
        func recordedCount() -> Int { count }
        func succeed() { succeeds = true }
    }

    private struct PresenceContextResolver: LocationContextResolving {
        let context: LocationContext
        var offline = false
        var preparation: SyncGate? = nil

        func prepareCurrentContext(requiresFreshLocation: Bool, showsAuthorizationPrompt: Bool,
                                   authorizationTimeout: Double, locationTimeout: Double,
                                   maximumAcceptedLocationAge: TimeInterval, placemarkTimeout: Double, minimumObservationTimestamp: Date?) async throws -> LocationContext {
            await preparation?.suspend()
            if offline { throw URLError(.notConnectedToInternet) }
            return context
        }
        func resolveContext(from snapshot: LocationSnapshot, maximumAcceptedLocationAge: TimeInterval?,
                            placemarkTimeout: Double) async throws -> LocationContext {
            if offline { throw URLError(.notConnectedToInternet) }
            return context
        }
    }

    @Test("same-cell presence refresh and admission retry do not duplicate Home ingestion")
    func presenceRefreshDoesNotDuplicateHomeIngestion() async throws {
        let scenario = PresenceScenario()
        let context = makeContext(timestamp: scenario.now.timeIntervalSince1970)
        let updates = AsyncStream<LocationSnapshot>.makeStream()
        defer { updates.continuation.finish() }
        let subscribed = AsyncStream<Void>.makeStream()
        let presence = PresenceRecorder()
        let session = LocationSession(
            locationClient: LocationClient(snapshot: { context.snapshot }, updates: {
                subscribed.continuation.yield(())
                return updates.stream
            }),
            locationManager: LocationManager(manager: PresenceAuthorization(), onUpdate: { _ in .accepted }),
            locationContextResolver: PresenceContextResolver(context: context),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(),
            presenceNow: { scenario.now }
        )
        let admission = LocationPresenceAdmission(provider: LocationProvider(), foreground: presence,
            background: presence, now: { scenario.now })
        _ = await admission.admit(context.snapshot, source: .foregroundLocationChange)
        session.currentContext = context
        session.startupState = .ready
        session.handleScenePhaseChange(.active)
        var subscription = subscribed.stream.makeAsyncIterator()
        _ = await subscription.next()
        subscribed.continuation.finish()
        let spc = FakeSpcProvider()
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: HomeSnapshot(
            locationContext: context, locationSnapshot: context.snapshot, refreshKey: context.refreshKey
        ))
        let environment = HomeRefreshPipeline.Environment(
            logger: Logger(subsystem: "SkyAwareTests", category: "PresenceIsolation"),
            sync: spc, outlooks: spc, coordinator: coordinator, locationSession: session
        )
        let pipeline = HomeRefreshPipeline()
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment)
        await pipeline.waitForIdle()
        let baseline = await coordinator.requests().count
        #expect(baseline > 0)
        try #require(await waitUntil { await presence.recordedCount() == 1 })
        scenario.now.addTimeInterval(30)
        await presence.succeed()
        try #require(await waitUntil {
            _ = await admission.admit(context.snapshot, source: .foregroundLocationChange)
            return await presence.recordedCount() == 2
        })
        scenario.now.addTimeInterval(300)
        var refreshed = context.snapshot
        refreshed = LocationSnapshot(coordinates: refreshed.coordinates, timestamp: scenario.now,
                                     accuracy: refreshed.accuracy, placemarkSummary: refreshed.placemarkSummary,
                                     h3Cell: refreshed.h3Cell)
        _ = await admission.admit(refreshed, source: .foregroundLocationChange)
        updates.continuation.yield(refreshed)
        try #require(await waitUntil { await presence.recordedCount() == 3 })
        // Drive the same observer boundary HomeView uses, using the session's actual context.
        await pipeline.handleContextRefreshKeyChange(session.currentContext?.refreshKey,
                                                     scenePhase: .active, environment: environment)
        await pipeline.waitForIdle()
        #expect(await coordinator.requests().count == baseline)
    }

    @Test("current eligibility overrides a retained terminal outcome after same-location skipped refreshes",
          arguments: [HomeStormSetupRefreshResult.failure, .timeout])
    func stormSetupPresentation_clearedEligibilitySupersedesRetainedFailure(result: HomeStormSetupRefreshResult) async {
        let context = makeContext()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(runs: [
            (StormRiskLevel.moderate, result), (.moderate, .skipped), (.allClear, .skipped)
        ].map { risk, outcome in
            let runID = UUID()
            let snapshot = HomeSnapshot(
                locationSnapshot: context.snapshot, refreshKey: context.refreshKey,
                stormSetupRefreshResult: outcome, stormRisk: risk, severeRisk: .allClear
            )
            return .init(
                core: .init(runID: runID, stage: .core(.init(snapshot: snapshot))),
                enrichment: .init(runID: runID, stage: .stormSetupFinished(
                    context.refreshKey, .init(result: outcome, currentResponse: nil, stormSetup: nil)
                )),
                finalSnapshot: snapshot
            )
        })
        let pipeline = HomeRefreshPipeline()
        let session = FakeLocationSession(currentContext: context, preparedContext: context)
        let environment = makeEnvironment(coordinator: coordinator, locationSession: session)

        func selectedState() -> StormSetupSummaryState {
            .select(.init(
                policyInput: .init(
                    preferences: .init(stormSetupEnabled: true),
                    stormRisk: pipeline.stormRisk, severeRisk: pipeline.severeRisk,
                    hasQualifyingConvectiveAlert: false, hasActiveMeso: false,
                    assessmentOverall: nil, payloadExpiresAt: nil, now: .now
                ),
                hasDisplayableGuidance: false, isRefreshInFlight: pipeline.isStormSetupRefreshInFlight,
                isLocationUnavailable: false, attemptResult: pipeline.stormSetupAttemptResult
            ))
        }

        for expected in [StormSetupSummaryState.unavailable, .unavailable, .analysisNotNeeded] {
            await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
            #expect(pipeline.stormSetupRefreshKey == context.refreshKey)
            #expect(pipeline.stormSetupAttemptResult == result)
            #expect(pipeline.isStormSetupRefreshInFlight == false)
            #expect(pipeline.stormSetup == nil)
            #expect(pipeline.alerts.isEmpty && pipeline.mesos.isEmpty)
            #expect(selectedState() == expected)
        }
        #expect(pipeline.stormRisk == .allClear)
        #expect(pipeline.severeRisk == .allClear)
    }

    @Test("Storm Setup activity accepts only the visible run and location", arguments: [false, true])
    func stormSetupActivity_rejectsStaleContextOrRun(wrongRun: Bool) async throws {
        let context = makeContext()
        let moved = makeContext(h3Cell: 222_222, timestamp: 200)
        let runID = UUID()
        let gate = AsyncGate()
        let activityPublished = AsyncGate()
        let snapshot = HomeSnapshot(locationSnapshot: context.snapshot, refreshKey: context.refreshKey, stormRisk: .moderate)
        let coordinator = ScriptedStagedHomeIngestionCoordinator(runs: [.init(
            core: .init(runID: runID, stage: .core(.init(snapshot: snapshot))),
            enrichment: .init(runID: wrongRun ? UUID() : runID, stage: .stormSetupFinished(
                context.refreshKey, .init(result: .failure, currentResponse: nil, stormSetup: nil)
            )),
            beforeGatePublications: [.init(runID: runID, stage: .stormSetupStarted(context.refreshKey))],
            beforeGateAcknowledgement: activityPublished,
            afterCoreGate: gate,
            finalSnapshot: snapshot
        )])
        let session = FakeLocationSession(currentContext: context, preparedContext: context)
        let environment = makeEnvironment(coordinator: coordinator, locationSession: session)
        let pipeline = HomeRefreshPipeline()
        let task = Task { await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment) }
        await activityPublished.wait()
        #expect(pipeline.isStormSetupRefreshInFlight)
        #expect(pipeline.stormRisk == .moderate)
        if wrongRun == false {
            session.currentContext = moved
            // Reset activity even while the old visible run is still settling.
            await pipeline.handleContextRefreshKeyChange(moved.refreshKey, scenePhase: .inactive, environment: environment)
            #expect(pipeline.isStormSetupRefreshInFlight == false)
        }
        await gate.open()
        await task.value
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetupAttemptResult != .failure)
    }

    @Test("foreground prime exposes activity before Home accepts a core and settles independently of manual work",
          arguments: [false, true])
    func stormSetupActivity_primeWorksWithoutStagedCorePublication(manualFirst: Bool) async {
        let context = makeContext()
        let snapshot = HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
        let primeStarted = AsyncGate()
        let primeGate = AsyncGate()
        let manualStarted = AsyncGate()
        let manualGate = AsyncGate()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(runs: [
            .init(
                core: .init(runID: UUID(), stage: .core(.init(snapshot: snapshot))),
                beforeGateAcknowledgement: primeStarted,
                afterCoreGate: primeGate,
                finalSnapshot: snapshot,
                stormSetupActivityKey: context.refreshKey
            ),
            .init(core: .init(runID: UUID(), stage: .core(.init(snapshot: snapshot))), finalSnapshot: snapshot)
        ], manualStarted: manualStarted, manualGate: manualGate)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )

        let manualTask: Task<Void, Never>?
        if manualFirst {
            manualTask = Task { await pipeline.refreshStormSetupManually(environment: environment) }
            await manualStarted.wait()
        } else {
            manualTask = nil
        }
        await pipeline.enqueueRefresh(.sceneActive, environment: environment)
        await primeStarted.wait()
        #expect(pipeline.stormSetupActivityRefreshKey == context.refreshKey)
        #expect(pipeline.stormSetupRefreshKey == (manualFirst ? context.refreshKey : nil))
        #expect(pipeline.stormSetupAttemptResult == nil)

        if let manualTask {
            await manualGate.open()
            await manualTask.value
            #expect(await coordinator.manualStormSetupRequestCount == 1)
        } else {
            await manualGate.open()
            await pipeline.refreshStormSetupManually(environment: environment)
            #expect(await coordinator.manualStormSetupRequestCount == 0)
        }
        #expect(pipeline.stormSetupActivityRefreshKey == context.refreshKey)

        await primeGate.open()
        await pipeline.waitForIdle()
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetupAttemptResult == nil)
    }

    @Test("foreground cadence emits an independent refresh generation")
    func foregroundCadence_emitsRefreshGeneration() async throws {
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline(foregroundTimerInterval: .milliseconds(10))
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: HomeSnapshot(locationContext: context))
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: locationSession
        )

        await pipeline.handleScenePhaseChange(.active, environment: environment)
        let didEmitGeneration = await waitUntil(timeout: .seconds(10)) {
            pipeline.foregroundRefreshGeneration > 0
        }
        let didSubmitTimer = await waitUntil(timeout: .seconds(10)) {
            await coordinator.requests().contains { $0.trigger == .sessionTick }
        }
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)

        #expect(didEmitGeneration)
        #expect(didSubmitTimer)
    }

    @Test("a sleeping foreground timer does not retain a discarded pipeline")
    func foregroundCadence_releasesOwnerWhileSleeping() async {
        let sleeping = AsyncGate()
        let releaseSleep = AsyncGate()
        let context = makeContext()
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: HomeSnapshot(locationContext: context))
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )
        var pipeline: HomeRefreshPipeline? = HomeRefreshPipeline(foregroundTimerSleep: { _ in
            await sleeping.open()
            await releaseSleep.wait()
        })
        weak var owner = pipeline
        await pipeline?.handleScenePhaseChange(.active, environment: environment)
        await sleeping.wait()
        await pipeline?.waitForIdle()

        pipeline = nil
        #expect(owner == nil)
        await owner?.handleScenePhaseChange(.inactive, environment: environment)
        await releaseSleep.open()
        #expect(await coordinator.requests().contains { $0.trigger == .sessionTick } == false)
    }

    @Test("mesoscale cadence refresh replaces only nationwide meso state")
    func mesoscaleCadence_refreshesNationwideMesoOnly() async {
        let model = MapFeatureModel()
        let service = StubSpcMapData(
            severeRisks: .success([]),
            stormRisk: .success([makeStormRisk(level: .slight, title: "Slight Risk")]),
            mesos: .failure(StubError()),
            fireRisk: .success([])
        )
        let warnings = StubArcusAlertQuerying(activeWarnings: .success([]))
        let first = makeMesoPayload(number: 601, coordinates: [
            Coordinate2D(latitude: 35.0, longitude: -97.0),
            Coordinate2D(latitude: 35.2, longitude: -96.8),
            Coordinate2D(latitude: 35.3, longitude: -97.1)
        ])
        let changed = makeMesoPayload(number: 602, coordinates: [
            Coordinate2D(latitude: 36.0, longitude: -98.0),
            Coordinate2D(latitude: 36.2, longitude: -97.8),
            Coordinate2D(latitude: 36.3, longitude: -98.1)
        ])

        await model.reload(
            using: service,
            mesoSource: StubArcusMesoQuerying(mesos: .success([first]), expectsNationwideRequest: true),
            warningSource: warnings,
            selectedLayer: .meso
        )
        model.selectLayer(.categorical)
        let categoricalKeys = overlayKeys(in: model.activeScene)
        #expect(categoricalKeys.isEmpty == false)

        await model.reloadMesoscale(
            using: StubArcusMesoQuerying(mesos: .success([changed]), expectsNationwideRequest: true)
        )
        #expect(overlayKeys(in: model.activeScene) == categoricalKeys)

        model.selectLayer(.meso)
        #expect(overlayKeys(in: model.activeScene).contains { $0.hasPrefix("meso|602|") })
        let acceptedKeys = overlayKeys(in: model.activeScene)

        for source in [HTTPResponse.Source.cacheFallback, .localCache] {
            await model.reloadMesoscale(
                using: StubArcusMesoQuerying(mesos: .success([]), responseSource: source)
            )
            #expect(overlayKeys(in: model.activeScene) == acceptedKeys)
        }

        await model.reloadMesoscale(
            using: StubArcusMesoQuerying(mesos: .failure(StubError()), expectsNationwideRequest: true)
        )
        #expect(overlayKeys(in: model.activeScene) == acceptedKeys)

        await model.reloadMesoscale(
            using: StubArcusMesoQuerying(
                mesos: .success([]),
                expectsNationwideRequest: true,
                responseSource: .cacheRevalidated304
            )
        )
        #expect(model.activeScene.legendState.presentationState == .confirmedEmpty)
        #expect(overlayKeys(in: model.activeScene).isEmpty)
    }

    @Test("mesoscale cadence does not replace a queued full map reload")
    func mesoscaleCadence_preservesQueuedFullMapReload() async {
        let coordinator = MapReloadCoordinator()
        let firstOperationGate = AsyncGate()
        var operations: [String] = []

        coordinator.schedule {
            operations.append("active")
            await firstOperationGate.wait()
        }
        let activeStarted = await waitUntil { operations == ["active"] }
        #expect(activeStarted)

        coordinator.schedule { operations.append("full") }
        coordinator.scheduleMesoscale { operations.append("meso") }
        await firstOperationGate.open()
        let finished = await waitUntil { coordinator.hasScheduledReload == false }

        #expect(finished)
        #expect(operations == ["active", "full"])
    }

    @Test("map lifecycle cancels reloads when hidden or inactive")
    func mapLifecycle_cancelsOutOfScopeReloads() async {
        for (isActive, isVisible) in [(true, false), (false, true)] {
            let coordinator = MapReloadCoordinator()
            let operationGate = AsyncGate()
            var didStart = false
            coordinator.schedule {
                didStart = true
                await operationGate.wait()
            }
            let operationStarted = await waitUntil { didStart }
            #expect(operationStarted)

            coordinator.updateLifecycle(isActive: isActive, isVisible: isVisible)

            #expect(coordinator.hasScheduledReload)
            await operationGate.open()
            let didUnwind = await waitUntil(timeout: .seconds(5)) {
                coordinator.hasScheduledReload == false
            }
            #expect(didUnwind)
        }
    }

    @Test("scene active submits foreground activate to the unified queue")
    func sceneActive_submitsForegroundActivate() async throws {
        let context = makeContext()
        let movedContext = makeContext(h3Cell: 999_999, timestamp: 200)
        let primeGate = AsyncGate()
        let followUpGate = AsyncGate()
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: [
                HomeSnapshot(locationContext: movedContext),
                HomeSnapshot(locationContext: movedContext)
            ],
            gates: [primeGate, followUpGate]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        let environment = makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        await pipeline.handleScenePhaseChange(.active, environment: environment)

        let primeStarted = await waitUntil { await coordinator.requestCount() == 1 }
        #expect(primeStarted)
        #expect(pipeline.isInitialCoreResolutionInFlight(for: HomeProjection.projectionKey(for: context)))
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: movedContext)
            )
        )

        locationSession.currentContext = movedContext
        await primeGate.open()
        let followUpStarted = await waitUntil { await coordinator.requestCount() == 2 }
        #expect(followUpStarted)
        #expect(pipeline.isInitialCoreResolutionInFlight(for: HomeProjection.projectionKey(for: movedContext)))
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            ) == false
        )

        await followUpGate.open()
        await pipeline.waitForIdle()
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: movedContext)
            ) == false
        )

        let requests = await coordinator.requests()
        #expect(requests.count == 2)
        #expect(requests[0].trigger == .foregroundPrime)
        #expect(requests[0].locationContext == nil)
        #expect(requests[1].trigger == .foregroundActivate)
        #expect(requests[1].locationContext == movedContext)
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)
    }

    @Test("context change forwards the current resolved context to the unified queue")
    func contextChanged_submitsExplicitLocationContext() async throws {
        let context = makeContext()
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: HomeSnapshot(locationContext: context))
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.enqueueRefresh(
            .contextChanged,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )
        await pipeline.waitForIdle()

        let requests = await coordinator.requests()
        #expect(requests.count == 2)
        #expect(requests[0].trigger == .foregroundPrime)
        #expect(requests[0].locationContext == context)
        #expect(requests[1].trigger == .foregroundLocationChange)
        #expect(requests[1].locationContext == context)
    }

    @Test("same-key recovery schedules once while retaining accepted state")
    func sameKeyRecoverySchedulesOnce() async {
        let context = makeContext()
        let snapshot = HomeSnapshot(locationContext: context, locationSnapshot: context.snapshot,
                                    refreshKey: context.refreshKey, stormRisk: .enhanced)
        let refreshed = HomeSnapshot(locationContext: context, locationSnapshot: context.snapshot,
                                     refreshKey: context.refreshKey, stormRisk: .moderate)
        let coordinator = RecordingHomeIngestionCoordinator(results: [.success(snapshot), .success(refreshed), .success(refreshed)])
        let session = FakeLocationSession(currentContext: context, preparedContext: context)
        let environment = makeEnvironment(coordinator: coordinator, locationSession: session)
        let pipeline = HomeRefreshPipeline()
        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == context.refreshKey)
        let before = await coordinator.requestCount()
        session.currentContext = nil
        await pipeline.handleContextRefreshKeyChange(nil, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        #expect(pipeline.stormRisk == .enhanced)
        session.currentContext = context
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        await pipeline.waitForIdle()
        #expect(await coordinator.requestCount() == before + 2)
        #expect(pipeline.stormRisk == .moderate)
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        await pipeline.waitForIdle()
        #expect(await coordinator.requestCount() == before + 2)
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 0)
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        await pipeline.waitForIdle()
        #expect(await coordinator.requestCount() == before + 2)
    }

    @Test("same-key recovery is deferred once while ingestion is active")
    func sameKeyRecoveryDefersWhileRefreshing() async throws {
        let context = makeContext()
        let snapshot = HomeSnapshot(locationContext: context, locationSnapshot: context.snapshot,
                                    refreshKey: context.refreshKey, stormRisk: .enhanced)
        let gate = AsyncGate()
        let coordinator = SequencedHomeIngestionCoordinator(snapshots: Array(repeating: snapshot, count: 5),
                                                            gates: [nil, nil, gate])
        let session = FakeLocationSession(currentContext: context, preparedContext: context)
        let environment = makeEnvironment(coordinator: coordinator, locationSession: session)
        let pipeline = HomeRefreshPipeline()
        await pipeline.handleScenePhaseChange(.active, environment: environment)
        try #require(await waitUntil { await coordinator.requestCount() == 2 && !pipeline.isRefreshInFlight })
        await pipeline.enqueueRefresh(.timer, environment: environment)
        try #require(await waitUntil { await coordinator.requestCount() == 3 })
        session.currentContext = nil
        await pipeline.handleContextRefreshKeyChange(nil, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        session.currentContext = context
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        await pipeline.handleContextRefreshKeyChange(context.refreshKey, scenePhase: .active, environment: environment,
                                                     interruptionRevision: 1)
        #expect(await coordinator.requestCount() == 3)
        await gate.open()
        try #require(await waitUntil { await coordinator.requestCount() == 5 })
        await pipeline.waitForIdle()
        #expect(await coordinator.requestCount() == 5)
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)
    }

    @Test("settings refresh entry point uses one non-forced session tick request")
    func settingsRefreshEntryPoint_usesNonForcedSessionTickRequest() async throws {
        let context = makeContext()
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(runGate: gate)
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.enqueueRefresh(
            .timer,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        let requestStarted = await waitUntil {
            await coordinator.requestCount() == 1
        }
        #expect(requestStarted)
        #expect(pipeline.isRefreshInFlight)
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            ) == false
        )
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false,
                isInitialResolutionInFlight: pipeline.isInitialCoreResolutionInFlight(
                    for: HomeProjection.projectionKey(for: context)
                )
            ) == .unavailable
        )

        await gate.open()
        await pipeline.waitForIdle()

        let requests = await coordinator.requests()
        #expect(requests.count == 1)
        #expect(requests[0].trigger == .sessionTick)
        #expect(HomeIngestionPlan(request: requests[0]).forcedLanes.isEmpty)
    }

    @Test("initial context publication during startup does not queue a second refresh")
    func startupContextPublication_doesNotQueueFollowUpRefresh() async throws {
        let context = makeContext()
        let gate = AsyncGate()
        let snapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .enhanced,
            severeRisk: .hail(probability: 0.30),
            fireRisk: .elevated,
            outlooks: sampleOutlooks(),
            latestOutlook: sampleOutlooks().first
        )
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: snapshot, runGate: gate)
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: locationSession
        )

        Task {
            await pipeline.handleScenePhaseChange(.active, environment: environment)
        }

        let requestStarted = await waitUntil {
            await coordinator.requestCount() == 1
        }
        #expect(requestStarted)

        await pipeline.handleContextRefreshKeyChange(
            context.refreshKey,
            scenePhase: .active,
            environment: environment
        )

        await Task.yield()
        #expect(await coordinator.requestCount() == 1)

        await gate.open()
        await pipeline.waitForIdle()

        #expect(await coordinator.requestCount() == 2)
    }

    @Test("movement during a scene-active follow-up remains deferred")
    func sceneActiveFollowUp_defersMovementRefresh() async throws {
        let initialContext = makeContext(h3Cell: 111_111)
        let movedContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let primeGate = AsyncGate()
        let followUpGate = AsyncGate()
        let snapshots = [initialContext, initialContext, movedContext, movedContext].map {
            HomeSnapshot(locationContext: $0, locationSnapshot: $0.snapshot, refreshKey: $0.refreshKey)
        }
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: snapshots,
            gates: [primeGate, followUpGate]
        )
        let locationSession = FakeLocationSession(
            currentContext: initialContext,
            preparedContext: initialContext
        )
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: locationSession
        )

        await pipeline.handleScenePhaseChange(.active, environment: environment)
        #expect(await waitUntil { await coordinator.requestCount() == 1 })

        locationSession.currentContext = movedContext
        await pipeline.handleContextRefreshKeyChange(
            movedContext.refreshKey,
            scenePhase: .active,
            environment: environment
        )
        #expect(await coordinator.requestCount() == 1)

        await primeGate.open()
        #expect(await waitUntil { await coordinator.requestCount() == 2 })
        await followUpGate.open()
        await pipeline.waitForIdle()

        // Idle can precede the separately scheduled deferred movement task.
        try #require(await waitUntil { await coordinator.requestCount() == 4 })
        let requests = await coordinator.requests()
        #expect(requests.map(\.trigger) == [
            .foregroundPrime,
            .foregroundActivate,
            .foregroundPrime,
            .foregroundLocationChange
        ])
        #expect(requests[1].locationContext == initialContext)
        #expect(requests[3].locationContext == movedContext)
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)
    }

    @Test("a superseded Home follow-up releases activity and admits deferred movement")
    func supersededFollowUp_unwindsActivityAndRefreshesDeferredMovement() async throws {
        let initial = makeContext(h3Cell: 111_111)
        let moved = makeContext(h3Cell: 222_222, timestamp: 200)
        let blocker = makeContext(h3Cell: 333_333, timestamp: 300)
        let executor = SupersessionPipelineExecutor(contexts: [initial, initial, moved, moved])
        let coordinator = HomeIngestionCoordinator(executor: executor)
        let session = FakeLocationSession(currentContext: initial, preparedContext: initial)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(coordinator: coordinator, locationSession: session)

        await pipeline.handleScenePhaseChange(.active, environment: environment)
        await executor.waitForRun(0)
        // Queue an incompatible tick before prime finishes, so Home's explicit follow-up must wait behind it.
        await coordinator.enqueue(.sessionTick, locationContext: blocker)
        await executor.releaseRun(0)
        await executor.waitForRun(1)
        await coordinator.waitForTestWaiterCount(atLeast: 1)
        #expect(await coordinator.testPendingPlanForWaiterCharacterization()?.locationRequest == .explicit(initial))
        #expect(pipeline.isRefreshInFlight)

        session.currentContext = moved
        session.preparedContext = moved
        await pipeline.handleContextRefreshKeyChange(moved.refreshKey, scenePhase: .active, environment: environment)
        await coordinator.enqueue(.backgroundLocationChange)
        // The canceled follow-up's defer must admit the movement prime before the blocking run is released.
        let movementAdmitted = await waitUntil {
            await coordinator.testPendingPlanForWaiterCharacterization()?.locationRequest == .explicit(moved)
        }
        #expect(movementAdmitted)
        await executor.releaseRun(1)
        await executor.waitForRun(2)
        await executor.releaseRun(2)
        await executor.waitForRun(3)
        await executor.releaseRun(3)
        await pipeline.waitForIdle()

        #expect(pipeline.isRefreshInFlight == false)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == moved.refreshKey)
        #expect(pipeline.snap == moved.snapshot)
        #expect(await coordinator.testWaiterCountForWaiterCharacterization() == 0)
        let plans = await executor.executedPlans()
        #expect(plans.count == 4)
        #expect(plans.last?.locationRequest == .explicit(moved))
        await pipeline.handleScenePhaseChange(.background, environment: environment)
    }

    @Test("force refresh waits for unified queue completion when loading is shown")
    func forceRefresh_waitsUntilCoordinatorCompletes() async {
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(runGate: gate)
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()
        let completion = CompletionFlag()

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
            await completion.markFinished()
        }

        let requestStarted = await waitUntil {
            await coordinator.requestCount() == 1
        }
        #expect(requestStarted)
        #expect(pipeline.isRefreshInFlight)
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            )
        )
        #expect(await completion.isFinished() == false)

        await gate.open()
        await refreshTask.value

        #expect(await completion.isFinished())
        #expect(pipeline.isRefreshInFlight == false)
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            ) == false
        )
    }

    @Test("hot alert progress only resolves the alerts section")
    func hotAlertProgress_resolvesOnlyAlertsSection() async {
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            runGate: gate,
            progressEvents: [.started(.lane(.hotAlerts))]
        )
        let locationSession = FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
        let pipeline = HomeRefreshPipeline()

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        let alertsResolving = await waitUntil(timeout: .seconds(5)) {
            pipeline.resolutionState.isResolving(.alerts)
        }
        #expect(alertsResolving)
        #expect(pipeline.resolutionState.isResolving(.conditions) == false)
        #expect(pipeline.resolutionState.isResolving(.stormRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.outlook) == false)

        await gate.open()
        await refreshTask.value

        #expect(pipeline.isRefreshInFlight == false)
        #expect(pipeline.resolutionState.isResolving(.alerts) == false)
    }

    @Test("real session tick location progress does not broaden resolving sections")
    func realSessionTickLocationProgress_resolvesOnlyAlertsSection() async {
        let context = makeContext()
        let prepareGate = AsyncGate()
        let locationSession = FakeLocationSession(
            currentContext: nil,
            preparedContext: context,
            prepareGate: prepareGate
        )
        let spc = FakeSpcProvider()
        let alertGate = AsyncGate()
        let alerts = FakeAlertProvider(syncGate: alertGate)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(
            spc: spc,
            alerts: alerts,
            locationSession: locationSession
        )

        await pipeline.enqueueRefresh(.timer, environment: environment)

        let locationResolutionStarted = await waitUntil(timeout: .seconds(5)) {
            locationSession.prepareCalls.isEmpty == false
        }
        #expect(locationResolutionStarted)
        #expect(pipeline.resolutionState.isResolving(.alerts))
        #expect(pipeline.resolutionState.isResolving(.conditions) == false)
        #expect(pipeline.resolutionState.isResolving(.stormRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.severeRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.fireRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.atmosphere) == false)

        #expect(pipeline.resolutionState.activeSections.isEmpty)
        locationSession.currentContext = context
        await prepareGate.open()

        let hotAlertSyncStarted = await waitUntil(timeout: .seconds(5)) {
            await alerts.syncCount() == 1
        }
        #expect(hotAlertSyncStarted)
        #expect(pipeline.resolutionState.isResolving(.alerts))
        #expect(pipeline.resolutionState.activeSections == [.alerts])
        #expect(pipeline.resolutionState.isResolving(.conditions) == false)
        #expect(pipeline.resolutionState.isResolving(.stormRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.severeRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.fireRisk) == false)
        #expect(pipeline.resolutionState.isResolving(.atmosphere) == false)

        await alertGate.open()
        await pipeline.waitForIdle()

        #expect(pipeline.isRefreshInFlight == false)
        for section in SummarySection.resolveForwardSections {
            #expect(pipeline.resolutionState.isResolving(section) == false)
        }
    }

    @Test("real full refresh location progress keeps broad resolving sections")
    func realFullRefreshLocationProgress_resolvesBroadSections() async {
        let context = makeContext()
        let prepareGate = AsyncGate()
        let locationSession = FakeLocationSession(
            currentContext: nil,
            preparedContext: context,
            prepareGate: prepareGate
        )
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(locationSession: locationSession)

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: environment
            )
        }

        let locationResolutionStarted = await waitUntil(timeout: .seconds(5)) {
            locationSession.prepareCalls.isEmpty == false
        }
        #expect(locationResolutionStarted)
        #expect(pipeline.resolutionState.isResolving(.conditions))
        #expect(pipeline.resolutionState.isResolving(.stormRisk))
        #expect(pipeline.resolutionState.isResolving(.severeRisk))
        #expect(pipeline.resolutionState.isResolving(.fireRisk))
        #expect(!pipeline.resolutionState.isFireProductResolving)
        #expect(pipeline.resolutionState.isResolving(.atmosphere))
        #expect(pipeline.resolutionState.isResolving(.alerts))

        await prepareGate.open()
        await refreshTask.value

        #expect(pipeline.isRefreshInFlight == false)
        for section in SummarySection.resolveForwardSections {
            #expect(pipeline.resolutionState.isResolving(section) == false)
        }
    }

    @Test("weather and slow product progress resolve their mapped sections")
    func weatherAndSlowProductProgress_resolveMappedSections() async {
        let context = makeContext()
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            runGate: gate,
            progressEvents: [
                .started(.lane(.weather, refreshKey: context.refreshKey)),
                .started(.lane(.slowProducts, refreshKey: context.refreshKey)),
                .started(.fireProducts(refreshKey: context.refreshKey)),
            ]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        // The slow-products lane maps the Fire row before the distinct Fire progress event arrives.
        let allProgressObserved = await waitUntil(timeout: .seconds(5)) {
            pipeline.resolutionState.isFireProductResolving &&
            pipeline.resolutionState.isResolving(.conditions) &&
            pipeline.resolutionState.isResolving(.atmosphere) &&
            pipeline.resolutionState.isResolving(.stormRisk) &&
            pipeline.resolutionState.isResolving(.severeRisk) &&
            pipeline.resolutionState.isResolving(.fireRisk) &&
            pipeline.resolutionState.isResolving(.outlook)
        }
        #expect(allProgressObserved)
        #expect(pipeline.resolutionState.isFireProductResolving)
        #expect(pipeline.resolutionState.isResolving(.alerts) == false)
        #expect(pipeline.resolutionState.activeSections == [.conditions, .stormRisk])
        locationSession.currentContext = makeContext(h3Cell: 222_222)
        #expect(pipeline.resolutionState.activeSections.isEmpty)

        await gate.open()
        await refreshTask.value

        #expect(pipeline.isRefreshInFlight == false)
        for section in SummarySection.resolveForwardSections {
            #expect(pipeline.resolutionState.isResolving(section) == false)
        }
    }

    @Test("an older failure cannot clear newer weather activity for the same location")
    func overlappingProgress_olderFailureLeavesNewerActivity() async {
        let context = makeContext()
        let snapshot = HomeSnapshot(locationContext: context, refreshKey: context.refreshKey)
        let cachedSetup = makeStormSetupDTO(h3Cell: context.h3Cell, expiresAt: .distantFuture)
        let olderRunID = UUID()
        let weather = HomeIngestionProgressScope.lane(.weather, refreshKey: context.refreshKey)
        let olderGate = AsyncGate()
        let newerGate = AsyncGate()
        let olderStarted = AsyncGate()
        let newerStarted = AsyncGate()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(runs: [
            .init(
                core: .init(runID: olderRunID, stage: .core(.init(snapshot: snapshot))),
                enrichment: .init(runID: olderRunID, stage: .stormSetupFinished(
                    context.refreshKey, .init(result: .failure, currentResponse: nil, stormSetup: nil)
                )),
                beforeGatePublications: [.init(runID: olderRunID, stage: .stormSetupStarted(context.refreshKey))],
                beforeGateAcknowledgement: olderStarted, afterCoreGate: olderGate,
                finalSnapshot: snapshot, progressEvents: [.started(weather)], finalError: true
            ),
            .init(
                core: .init(runID: UUID(), stage: .core(.init(snapshot: snapshot))),
                beforeGateAcknowledgement: newerStarted, afterCoreGate: newerGate,
                finalSnapshot: snapshot, progressEvents: [
                    .started(weather),
                    .skipped(.lane(.slowProducts, refreshKey: context.refreshKey)),
                    .started(.outlook(refreshKey: context.refreshKey))
                ]
            )
        ])
        let pipeline = HomeRefreshPipeline(
            initialStormSetup: cachedSetup, initialStormSetupRefreshKey: context.refreshKey
        )
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )

        let older = Task { await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment) }
        await olderStarted.wait()
        #expect(pipeline.isStormSetupRefreshInFlight)
        let newer = Task { await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment) }
        await newerStarted.wait()

        await olderGate.open()
        await older.value
        #expect(pipeline.resolutionState.activeSections == [.conditions])
        #expect(pipeline.isStormSetupRefreshInFlight == false)
        #expect(pipeline.stormSetup == cachedSetup)
        #expect(pipeline.stormSetupAttemptResult == nil)
        #expect(pipeline.resolutionState.isResolving(.outlook))
        #expect(pipeline.resolutionState.isResolving(.stormRisk) == false)

        await newerGate.open()
        await newer.value
        #expect(pipeline.resolutionState == SummaryResolutionState())
    }

    @Test("visible commit propagates storm setup and keeps existing home slices intact")
    func visibleCommit_propagatesStormSetupAndKeepsOtherSlicesIntact() async {
        let context = makeContext()
        let sampleMd = MD.sampleDiscussionDTOs[0]
        let sampleAlerts = [Watch.sampleWatchRows[0]]
        let sampleOutlooksValue = sampleOutlooks()
        let sampleWeatherValue = sampleWeather()
        let stormSetup = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500)
        )
        let snapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            weather: sampleWeatherValue,
            weatherRefreshResult: .success(sampleWeatherValue),
            stormSetup: stormSetup,
            stormSetupRefreshResult: .success,
            stormRisk: .moderate,
            severeRisk: .hail(probability: 0.25),
            fireRisk: .elevated,
            mesos: [sampleMd],
            alerts: sampleAlerts,
            outlooks: sampleOutlooksValue,
            latestOutlook: sampleOutlooksValue.first
        )
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: snapshot)
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.stormSetup == stormSetup)
        #expect(pipeline.stormSetupRefreshKey == context.refreshKey)
        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.severeRisk == .hail(probability: 0.25))
        #expect(pipeline.fireRisk == .elevated)
        #expect(pipeline.mesos == [sampleMd])
        #expect(pipeline.alerts == sampleAlerts)
        #expect(pipeline.outlooks == sampleOutlooksValue)
        #expect(pipeline.outlook?.title == sampleOutlooksValue.first?.title)
        #expect(pipeline.summaryWeather != nil)
    }

    @Test("staged enrichment rejects a mismatched ingestion run")
    func stagedEnrichment_rejectsMismatchedRunIdentity() async throws {
        let context = makeContext()
        let acceptedRunID = UUID(uuidString: "32500000-0000-0000-0000-000000000101")!
        let mismatchedRunID = UUID(uuidString: "32500000-0000-0000-0000-000000000102")!
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "cached guidance"
        )
        let rejected = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 600),
            summary: "wrong run"
        )
        let rejectedAirQuality = try makeAirQualityResponse(aqi: 151)
        let coreSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .moderate
        )
        let finalSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormSetup: rejected,
            airQuality: rejectedAirQuality,
            stormRisk: .moderate
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(runID: acceptedRunID, stage: .core(.init(snapshot: coreSnapshot))),
                    enrichment: .init(
                        runID: mismatchedRunID,
                        stage: .enrichment(.init(snapshot: finalSnapshot))
                    ),
                    finalSnapshot: finalSnapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(
            initialStormRisk: .slight,
            initialStormSetup: cached,
            initialStormSetupRefreshKey: context.refreshKey
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.stormSetup == cached)
        #expect(pipeline.stormSetupRefreshKey == context.refreshKey)
        #expect(pipeline.airQuality == nil)
    }

    @Test("staged enrichment rejects a mismatched location refresh key")
    func stagedEnrichment_rejectsMismatchedRefreshKey() async throws {
        let currentContext = makeContext(h3Cell: 111_111)
        let mismatchedContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let runID = UUID(uuidString: "32500000-0000-0000-0000-000000000103")!
        let cached = makeStormSetupDTO(
            h3Cell: currentContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "cached guidance"
        )
        let rejected = makeStormSetupDTO(
            h3Cell: mismatchedContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 600),
            summary: "wrong location"
        )
        let rejectedAirQuality = try makeAirQualityResponse(aqi: 151)
        let coreSnapshot = HomeSnapshot(
            locationSnapshot: currentContext.snapshot,
            refreshKey: currentContext.refreshKey,
            stormRisk: .moderate
        )
        let mismatchedEnrichment = HomeSnapshot(
            refreshKey: mismatchedContext.refreshKey,
            stormSetup: rejected,
            airQuality: rejectedAirQuality
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(runID: runID, stage: .core(.init(snapshot: coreSnapshot))),
                    enrichment: .init(
                        runID: runID,
                        stage: .enrichment(.init(snapshot: mismatchedEnrichment))
                    ),
                    finalSnapshot: coreSnapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(
            initialStormSetup: cached,
            initialStormSetupRefreshKey: currentContext.refreshKey
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(
                    currentContext: currentContext,
                    preparedContext: currentContext
                )
            )
        )

        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.stormSetup == cached)
        #expect(pipeline.stormSetupRefreshKey == currentContext.refreshKey)
        #expect(pipeline.airQuality == nil)
    }

    @Test("staged optional failure and timeout retain visible core and same-location cache")
    func stagedOptionalFailureAndTimeout_retainCoreAndSameLocationCache() async {
        let context = makeContext()
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "cached guidance"
        )
        let outcomes: [HomeStormSetupRefreshResult] = [.failure, .timeout]

        for (index, outcome) in outcomes.enumerated() {
            let gate = AsyncGate()
            let runID = UUID()
            let coreSnapshot = HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                stormRisk: index == 0 ? .moderate : .enhanced
            )
            let finalSnapshot = HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                stormSetupRefreshResult: outcome,
                stormRisk: coreSnapshot.stormRisk
            )
            let coordinator = ScriptedStagedHomeIngestionCoordinator(
                runs: [
                    .init(
                        core: .init(runID: runID, stage: .core(.init(snapshot: coreSnapshot))),
                        enrichment: .init(
                            runID: runID,
                            stage: .enrichment(.init(snapshot: finalSnapshot))
                        ),
                        afterCoreGate: gate,
                        finalSnapshot: finalSnapshot
                    )
                ]
            )
            let pipeline = HomeRefreshPipeline(
                initialStormRisk: .slight,
                initialStormSetup: cached,
                initialStormSetupRefreshKey: context.refreshKey
            )
            let task = Task { @MainActor in
                await pipeline.forceRefreshCurrentContext(
                    showsLoading: true,
                    environment: makeEnvironment(
                        coordinator: coordinator,
                        locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
                    )
                )
            }

            let coreVisible = await waitUntil(timeout: .seconds(5)) {
                pipeline.stormRisk == coreSnapshot.stormRisk
            }
            #expect(coreVisible, "\(outcome)")
            #expect(pipeline.stormSetup == cached, "\(outcome)")

            await gate.open()
            await task.value

            #expect(pipeline.stormRisk == coreSnapshot.stormRisk, "\(outcome)")
            #expect(pipeline.stormSetup == cached, "\(outcome)")
            #expect(pipeline.stormSetupRefreshKey == context.refreshKey, "\(outcome)")
        }
    }

    @Test("cancellation after staged core keeps core visible without enrichment")
    func cancellationAfterStagedCore_keepsCoreVisibleWithoutEnrichment() async {
        let context = makeContext()
        let cached = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "cached guidance"
        )
        let coreSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .moderate
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(runID: UUID(), stage: .core(.init(snapshot: coreSnapshot))),
                    finalSnapshot: coreSnapshot,
                    waitsForCancellation: true
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(
            initialStormRisk: .slight,
            initialStormSetup: cached,
            initialStormSetupRefreshKey: context.refreshKey
        )
        let task = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
                )
            )
        }

        let coreVisible = await waitUntil(timeout: .seconds(5)) {
            pipeline.stormRisk == .moderate
        }
        #expect(coreVisible)
        task.cancel()
        await task.value

        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.stormSetup == cached)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == context.refreshKey)
    }

    @Test("location-changing core clears optional content before enrichment")
    func locationChangingCore_clearsOptionalContentBeforeEnrichment() async throws {
        let oldContext = makeContext(h3Cell: 111_111)
        let newContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let oldStormSetup = makeStormSetupDTO(
            h3Cell: oldContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500)
        )
        let oldAirQuality = try DecoderFactory.iso8601.decode(
            AirQualityCurrentResponse.self,
            from: Data(
                """
                {
                  "aqi": 121,
                  "category": {"identifier": 3, "name": "Unhealthy for Sensitive Groups"},
                  "primaryPollutant": "PM2.5",
                  "observedAt": "2026-07-12T21:00:00Z",
                  "sourceIdentifier": "airnow"
                }
                """.utf8
            )
        )
        let gate = AsyncGate()
        let oldRunID = UUID()
        let runID = UUID()
        let oldSnapshot = HomeSnapshot(
            locationSnapshot: oldContext.snapshot,
            refreshKey: oldContext.refreshKey,
            stormSetup: oldStormSetup,
            airQuality: oldAirQuality,
            stormRisk: .slight
        )
        let coreSnapshot = HomeSnapshot(
            locationSnapshot: newContext.snapshot,
            refreshKey: newContext.refreshKey,
            stormRisk: .moderate
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(runID: oldRunID, stage: .core(.init(snapshot: oldSnapshot))),
                    enrichment: .init(
                        runID: oldRunID,
                        stage: .enrichment(.init(snapshot: oldSnapshot))
                    ),
                    finalSnapshot: oldSnapshot
                ),
                .init(
                    core: .init(runID: runID, stage: .core(.init(snapshot: coreSnapshot))),
                    enrichment: .init(
                        runID: runID,
                        stage: .enrichment(.init(snapshot: coreSnapshot))
                    ),
                    afterCoreGate: gate,
                    finalSnapshot: coreSnapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(initialStormRisk: .slight)
        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: oldContext, preparedContext: oldContext)
            )
        )
        #expect(pipeline.stormSetup == oldStormSetup)
        #expect(pipeline.airQuality == oldAirQuality)

        let task = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: FakeLocationSession(currentContext: newContext, preparedContext: newContext)
                )
            )
        }

        let coreVisible = await waitUntil(timeout: .seconds(5)) {
            pipeline.stormRisk == .moderate
        }
        #expect(coreVisible)
        #expect(pipeline.stormSetup == nil)
        #expect(pipeline.stormSetupRefreshKey == newContext.refreshKey)
        #expect(pipeline.airQuality == nil)

        await gate.open()
        await task.value
        #expect(pipeline.airQuality == nil)
    }

    @Test("same-location AQI preserve retains the value and replacement updates it")
    func sameLocationAQIPreserveAndReplacement_updatesOnlyOnReplacement() async throws {
        let context = makeContext()
        let first = try makeAirQualityResponse(aqi: 121)
        let replacement = try makeAirQualityResponse(aqi: 151)
        let snapshots = [
            HomeSnapshot(locationSnapshot: context.snapshot, refreshKey: context.refreshKey, airQuality: first),
            HomeSnapshot(locationSnapshot: context.snapshot, refreshKey: context.refreshKey),
            HomeSnapshot(locationSnapshot: context.snapshot, refreshKey: context.refreshKey, airQuality: replacement)
        ]
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: snapshots.map { snapshot in
                let runID = UUID()
                return .init(
                    core: .init(runID: runID, stage: .core(.init(snapshot: snapshot))),
                    enrichment: .init(
                        runID: runID,
                        stage: .enrichment(.init(snapshot: snapshot))
                    ),
                    finalSnapshot: snapshot
                )
            }
        )
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )

        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        #expect(pipeline.airQuality == first)

        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        #expect(pipeline.airQuality == first)

        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        #expect(pipeline.airQuality == replacement)
    }

    @Test("acknowledged core without accepted alerts preserves the existing alert snapshot")
    func acknowledgedCore_withoutAcceptedAlerts_preservesExistingAlertSnapshot() async {
        let context = makeContext()
        let existingAlert = Watch.sampleWatchRows[0]
        let existingMeso = MD.sampleDiscussionDTOs[0]
        let projection = HomeProjection(context: context).record
        let snapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .slight,
            mesos: [],
            alerts: []
        )
        let runID = UUID()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(
                        runID: runID,
                        stage: .core(.init(snapshot: snapshot, acknowledgedProjection: projection))
                    ),
                    finalSnapshot: snapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [existingMeso],
            initialAlerts: [existingAlert]
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.alertSnapshot.alerts == [existingAlert])
        #expect(pipeline.alertSnapshot.mesos == [existingMeso])
        #expect(pipeline.alertSnapshotRefreshKey == context.refreshKey)
    }

    @Test("never-accepted alerts remain unavailable when an acknowledged partial risk record is published")
    func acknowledgedPartialRisk_withoutAcceptedAlerts_keepsAlertsUnavailable() async {
        let context = makeContext()
        let model = HomeProjection(context: context)
        model.stormRisk = .slight
        let projection = model.record
        let snapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .slight
        )
        let runID = UUID()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(
                        runID: runID,
                        stage: .core(.init(snapshot: snapshot, acknowledgedProjection: projection))
                    ),
                    finalSnapshot: snapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.alertSnapshotRefreshKey == nil)
        #expect(
            LocalAlertsDisplayState.from(
                todayContentState: .current,
                hasCachedProjection: true,
                isCurrentContextResolvedInPipeline: false,
                lastHotAlertsLoadAt: projection.lastHotAlertsLoadAt,
                hasActiveAlerts: false,
                isLocationUnavailable: false
            ) == .unavailable(reason: .noUsefulAlertState)
        )
    }

    @Test("retained authoritative empty alerts publish an empty alert snapshot")
    func retainedProjection_withAcceptedEmptyAlerts_publishesEmptyAlertSnapshot() async {
        let context = makeContext()
        let model = HomeProjection(context: context)
        model.lastHotAlertsLoadAt = Date(timeIntervalSince1970: 100)
        let projection = model.record
        let snapshot = HomeSnapshot(locationSnapshot: context.snapshot, refreshKey: context.refreshKey)
        let runID = UUID()
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(
                        runID: runID,
                        stage: .core(.init(snapshot: snapshot, retainedProjection: projection))
                    ),
                    finalSnapshot: snapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.alertSnapshotRefreshKey == context.refreshKey)
        #expect(pipeline.alertSnapshot.alerts.isEmpty)
        #expect(pipeline.alertSnapshot.mesos.isEmpty)
    }

    @Test("superseded same-location enrichment cannot overwrite a newer publication")
    func supersededSameLocationEnrichment_cannotOverwriteNewerPublication() async throws {
        let context = makeContext()
        let olderGate = AsyncGate()
        let olderRunID = UUID()
        let newerRunID = UUID()
        let olderStormSetup = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "older guidance"
        )
        let newerStormSetup = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 600),
            summary: "newer guidance"
        )
        let olderAirQuality = try makeAirQualityResponse(aqi: 121)
        let newerAirQuality = try makeAirQualityResponse(aqi: 151)
        let olderCore = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .enhanced
        )
        let olderFinal = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormSetup: olderStormSetup,
            airQuality: olderAirQuality,
            stormRisk: .enhanced
        )
        let newerCore = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .moderate
        )
        let newerFinal = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormSetup: newerStormSetup,
            airQuality: newerAirQuality,
            stormRisk: .moderate
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(runID: olderRunID, stage: .core(.init(snapshot: olderCore))),
                    enrichment: .init(
                        runID: olderRunID,
                        stage: .enrichment(.init(snapshot: olderFinal))
                    ),
                    afterCoreGate: olderGate,
                    finalSnapshot: olderFinal
                ),
                .init(
                    core: .init(runID: newerRunID, stage: .core(.init(snapshot: newerCore))),
                    enrichment: .init(
                        runID: newerRunID,
                        stage: .enrichment(.init(snapshot: newerFinal))
                    ),
                    finalSnapshot: newerFinal
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(initialStormRisk: .slight)
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )
        let olderTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        }

        let olderCoreVisible = await waitUntil(timeout: .seconds(5)) {
            pipeline.stormRisk == .enhanced
        }
        #expect(olderCoreVisible)

        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.stormSetup == newerStormSetup)
        #expect(pipeline.airQuality == newerAirQuality)

        await olderGate.open()
        await olderTask.value

        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.stormSetup == newerStormSetup)
        #expect(pipeline.stormSetupRefreshKey == context.refreshKey)
        #expect(pipeline.airQuality == newerAirQuality)
    }

    @Test("same-location nil or failed storm setup preserves the existing value")
    func sameLocationNilOrFailurePreservesExistingStormSetup() async {
        let context = makeContext()
        let existingStormSetup = makeStormSetupDTO(
            h3Cell: context.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500),
            summary: "cached guidance"
        )
        let pipeline = HomeRefreshPipeline(
            initialStormSetup: existingStormSetup,
            initialStormSetupRefreshKey: context.refreshKey
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let nilSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormSetup: nil,
            stormSetupRefreshResult: .timeout
        )
        let failureCoordinator = RecordingHomeIngestionCoordinator(snapshot: nilSnapshot)

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: failureCoordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.stormSetup == existingStormSetup)
        #expect(pipeline.stormSetupRefreshKey == context.refreshKey)

        let failureCoordinator2 = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                stormSetup: nil,
                stormSetupRefreshResult: .failure
            )
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: failureCoordinator2,
                locationSession: locationSession
            )
        )

        #expect(pipeline.stormSetup == existingStormSetup)
        #expect(pipeline.stormSetupRefreshKey == context.refreshKey)
    }

    @Test("different-location nil storm setup clears the previous value")
    func differentLocationNilStormSetupClearsPreviousValue() async {
        let oldContext = makeContext(h3Cell: 111_111)
        let newContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let existingStormSetup = makeStormSetupDTO(
            h3Cell: oldContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500)
        )
        let pipeline = HomeRefreshPipeline(
            initialStormSetup: existingStormSetup,
            initialStormSetupRefreshKey: oldContext.refreshKey
        )
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: newContext.snapshot,
                refreshKey: newContext.refreshKey,
                stormSetup: nil,
                stormSetupRefreshResult: .failure
            )
        )
        let locationSession = FakeLocationSession(currentContext: newContext, preparedContext: newContext)

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.stormSetup == nil)
        #expect(pipeline.stormSetupRefreshKey == newContext.refreshKey)
    }

    @Test("prime snapshot keeps old storm setup ownership until a visible commit lands")
    func primeSnapshot_keepsOldStormSetupOwnershipUntilVisibleCommit() async {
        let oldContext = makeContext(h3Cell: 111_111)
        let newContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let oldStormSetup = makeStormSetupDTO(
            h3Cell: oldContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 500)
        )
        let primeStormSetup = makeStormSetupDTO(
            h3Cell: newContext.h3Cell,
            expiresAt: Date(timeIntervalSince1970: 600),
            summary: "prime guidance"
        )
        let primeSnapshot = HomeSnapshot(
            locationSnapshot: newContext.snapshot,
            refreshKey: newContext.refreshKey,
            stormSetup: primeStormSetup,
            stormSetupRefreshResult: .success
        )
        let followUpGate = AsyncGate()
        let followUpSnapshot = HomeSnapshot(
            locationSnapshot: newContext.snapshot,
            refreshKey: newContext.refreshKey,
            stormSetup: nil,
            stormSetupRefreshResult: .failure
        )
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: [primeSnapshot, followUpSnapshot],
            gates: [nil, followUpGate]
        )
        let locationSession = FakeLocationSession(currentContext: oldContext, preparedContext: newContext)
        let pipeline = HomeRefreshPipeline(
            initialStormSetup: oldStormSetup,
            initialStormSetupRefreshKey: oldContext.refreshKey
        )

        let refreshTask = Task { @MainActor in
            await pipeline.handleScenePhaseChange(
                .active,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        let requestCountReached = await waitUntil(timeout: .seconds(5)) {
            await coordinator.requestCount() == 2
        }
        #expect(requestCountReached)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)
        #expect(pipeline.stormSetup == oldStormSetup)
        #expect(pipeline.stormSetupRefreshKey == oldContext.refreshKey)

        await followUpGate.open()
        await refreshTask.value
        await pipeline.waitForIdle()
        await pipeline.handleScenePhaseChange(
            .inactive,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )
    }

    @Test("visible alert commits update ownership and failures retain the prior visible alerts")
    func visibleAlertCommit_updatesOwnershipAndFailureRetainsPriorVisibleAlerts() async {
        let oldContext = makeContext(h3Cell: 111_111)
        let currentContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let oldMeso = MD.sampleDiscussionDTOs[0]
        let newMeso = MD.sampleDiscussionDTOs[1]
        let oldAlert = Watch.sampleWatchRows[0]
        let newAlert = Watch.sampleWatchRows[1]
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: oldContext.refreshKey,
            initialMesos: [oldMeso],
            initialAlerts: [oldAlert]
        )
        let locationSession = FakeLocationSession(
            currentContext: currentContext,
            preparedContext: currentContext
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: RecordingHomeIngestionCoordinator(
                    snapshot: HomeSnapshot(
                        locationSnapshot: currentContext.snapshot,
                        refreshKey: currentContext.refreshKey,
                        stormSetupRefreshResult: .success,
                        mesos: [newMeso],
                        alerts: [newAlert]
                    )
                ),
                locationSession: locationSession
            )
        )

        #expect(pipeline.alertSnapshotRefreshKey == currentContext.refreshKey)
        #expect(pipeline.mesos == [newMeso])
        #expect(pipeline.alerts == [newAlert])

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: RecordingHomeIngestionCoordinator(
                    results: [.failure(TestError.failed)]
                ),
                locationSession: locationSession
            )
        )

        #expect(pipeline.alertSnapshotRefreshKey == currentContext.refreshKey)
        #expect(pipeline.mesos == [newMeso])
        #expect(pipeline.alerts == [newAlert])
    }

    @Test("equivalent visible alert snapshots do not republish")
    func equivalentVisibleAlertSnapshots_doNotRepublish() {
        let context = makeContext()
        let meso = MD.sampleDiscussionDTOs[0]
        let alert = Watch.sampleWatchRows[0]
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [meso],
            initialAlerts: [alert]
        )

        let published = pipeline.commitAlertSnapshotIfChanged(
            HomeAlertSnapshot(
                refreshKey: context.refreshKey,
                mesos: [meso],
                alerts: [alert]
            )
        )

        #expect(published == false)
        #expect(pipeline.alertSnapshotRefreshKey == context.refreshKey)
        #expect(pipeline.mesos == [meso])
        #expect(pipeline.alerts == [alert])
    }

    @Test("equivalent empty alert snapshots do not republish")
    func equivalentEmptyAlertSnapshots_doNotRepublish() {
        let context = makeContext()
        let pipeline = HomeRefreshPipeline(initialAlertSnapshotRefreshKey: context.refreshKey)

        let published = pipeline.commitAlertSnapshotIfChanged(
            HomeAlertSnapshot(refreshKey: context.refreshKey)
        )

        #expect(published == false)
        #expect(pipeline.alertSnapshotRefreshKey == context.refreshKey)
        #expect(pipeline.mesos.isEmpty)
        #expect(pipeline.alerts.isEmpty)
    }

    @Test("meaningful DTO changes still republish visible alert snapshots")
    func meaningfulDtoChanges_stillRepublishVisibleAlertSnapshots() {
        let context = makeContext()
        let originalMeso = MD.sampleDiscussionDTOs[0]
        let updatedMeso = makeUpdatedMeso(from: originalMeso, summary: "Updated guidance")
        let originalAlert = Watch.sampleWatchRows[0]
        var updatedAlert = originalAlert
        updatedAlert.currentRevisionSent = Date(timeIntervalSince1970: 999)
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [originalMeso],
            initialAlerts: [originalAlert]
        )

        let published = pipeline.commitAlertSnapshotIfChanged(
            HomeAlertSnapshot(
                refreshKey: context.refreshKey,
                mesos: [updatedMeso],
                alerts: [updatedAlert]
            )
        )

        #expect(published)
        #expect(pipeline.mesos == [updatedMeso])
        #expect(pipeline.alerts == [updatedAlert])
    }

    @Test("active alerts can transition to an authoritative empty snapshot")
    func activeAlerts_canTransitionToAuthoritativeEmptySnapshot() {
        let context = makeContext()
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [MD.sampleDiscussionDTOs[0]],
            initialAlerts: [Watch.sampleWatchRows[0]]
        )

        let published = pipeline.commitAlertSnapshotIfChanged(
            HomeAlertSnapshot(refreshKey: context.refreshKey)
        )

        #expect(published)
        #expect(pipeline.mesos.isEmpty)
        #expect(pipeline.alerts.isEmpty)
    }

    @Test("different contexts still commit even when alert collections match")
    func differentContexts_stillCommitEvenWhenAlertCollectionsMatch() {
        let oldContext = makeContext(h3Cell: 111_111)
        let newContext = makeContext(h3Cell: 222_222, timestamp: 200)
        let meso = MD.sampleDiscussionDTOs[0]
        let alert = Watch.sampleWatchRows[0]
        let pipeline = HomeRefreshPipeline(
            initialAlertSnapshotRefreshKey: oldContext.refreshKey,
            initialMesos: [meso],
            initialAlerts: [alert]
        )

        let published = pipeline.commitAlertSnapshotIfChanged(
            HomeAlertSnapshot(
                refreshKey: newContext.refreshKey,
                mesos: [meso],
                alerts: [alert]
            )
        )

        #expect(published)
        #expect(pipeline.alertSnapshotRefreshKey == newContext.refreshKey)
        #expect(pipeline.mesos == [meso])
        #expect(pipeline.alerts == [alert])
    }

    @Test("progress started keeps cached Today display state steady until snapshot commit")
    func progressStarted_keepsCachedTodayDisplayStateSteady() async {
        let context = makeContext()
        let weather = sampleWeather()
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            runGate: gate,
            progressEvents: [
                .started(.lane(.weather))
            ]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.15),
            initialFireRisk: .critical,
            initialMesos: [MD.sampleDiscussionDTOs[0]],
            initialAlerts: [Watch.sampleWatchRows[0]]
        )

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        let started = await waitUntil(timeout: .seconds(5)) {
            pipeline.resolutionState.isResolving(.conditions)
        }
        #expect(started)
        #expect(pipeline.isRefreshInFlight)
        #expect(
            TodayContentState.from(
                readinessState: .ready,
                hasCachedContent: true,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false
            ) == .quietRefreshing
        )

        let weatherState = TodayVisibleWeatherState.resolve(
            liveWeather: nil,
            displayedWeather: weather,
            isRefreshing: pipeline.isRefreshInFlight,
            displayedWeatherLocationIdentity: SummaryWeatherLocationIdentity(snapshot: context.snapshot),
            weatherLocationIdentity: SummaryWeatherLocationIdentity(snapshot: context.snapshot)
        )
        #expect(weatherState.weather == weather)

        await gate.open()
        await refreshTask.value
    }

    @Test("progress completion before snapshot commit does not clear cached Today display state")
    func progressCompleted_beforeSnapshotCommitKeepsCachedTodayDisplayState() async {
        let context = makeContext()
        let weather = sampleWeather()
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            runGate: gate,
            progressEvents: [
                .started(.lane(.weather)),
                .completed(.lane(.weather))
            ]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.15),
            initialFireRisk: .critical,
            initialMesos: [MD.sampleDiscussionDTOs[0]],
            initialAlerts: [Watch.sampleWatchRows[0]]
        )

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        let progressCompleted = await waitUntil(timeout: .seconds(5)) {
            pipeline.resolutionState.isResolving(.conditions) == false && pipeline.isRefreshInFlight
        }
        #expect(progressCompleted)
        #expect(pipeline.resolutionState.isResolving(.conditions) == false)
        #expect(pipeline.isRefreshInFlight)
        #expect(
            TodayContentState.from(
                readinessState: .ready,
                hasCachedContent: true,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false
            ) == .quietRefreshing
        )

        let weatherState = TodayVisibleWeatherState.resolve(
            liveWeather: nil,
            displayedWeather: weather,
            isRefreshing: pipeline.isRefreshInFlight,
            displayedWeatherLocationIdentity: SummaryWeatherLocationIdentity(snapshot: context.snapshot),
            weatherLocationIdentity: SummaryWeatherLocationIdentity(snapshot: context.snapshot)
        )
        #expect(weatherState.weather == weather)

        await gate.open()
        await refreshTask.value
    }

    @Test("completed progress clears mapped sections before refresh completion")
    func completedProgress_clearsMappedSectionsBeforeRefreshCompletion() async {
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            runGate: gate,
            progressEvents: [
                .started(.lane(.hotAlerts)),
                .completed(.lane(.hotAlerts)),
            ]
        )
        let locationSession = FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
        let pipeline = HomeRefreshPipeline()

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(
                    coordinator: coordinator,
                    locationSession: locationSession
                )
            )
        }

        let completedProgressObserved = await waitUntil(timeout: .seconds(5)) {
            await coordinator.progressHistory().contains(.completed(.lane(.hotAlerts)))
        }
        #expect(completedProgressObserved)
        #expect(pipeline.isRefreshInFlight)
        #expect(pipeline.resolutionState.isResolving(.alerts) == false)

        await gate.open()
        await refreshTask.value

        #expect(pipeline.isRefreshInFlight == false)
    }

    @Test("failed force refresh clears resolving state")
    func forceRefreshFailure_clearsResolvingState() async {
        let context = makeContext()
        let coordinator = RecordingHomeIngestionCoordinator(
            results: [.failure(TestFailure.failedRead)]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.isRefreshInFlight == false)
        #expect(pipeline.didManualRefreshFail)
        #expect(pipeline.isManualRefreshInFlight == false)
        #expect(pipeline.manualRefreshAccessibilityEvent?.message == "Refresh couldn't complete.")
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            ) == false
        )
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false,
                isInitialResolutionInFlight: pipeline.isInitialCoreResolutionInFlight(
                    for: HomeProjection.projectionKey(for: context)
                )
            ) == .unavailable
        )
        for section in SummarySection.resolveForwardSections {
            #expect(pipeline.resolutionState.isResolving(section) == false)
        }
    }

    @Test("manual refresh reports completion only after location-scoped weather acceptance")
    func manualRefresh_reportsAcceptedCompletion() async {
        let context = makeContext()
        let acceptedAt = Date()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationContext: context,
                refreshKey: context.refreshKey,
                weatherRefreshResult: .success(nil),
                freshness: HomeFreshnessState(
                    lastHotFeedSyncAt: acceptedAt,
                    lastMapProductSyncAt: acceptedAt,
                    lastOutlookSyncAt: acceptedAt,
                    lastWeatherSyncAt: acceptedAt
                )
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )

        #expect(pipeline.isManualRefreshInFlight == false)
        #expect(pipeline.didManualRefreshFail == false)
        #expect(pipeline.manualRefreshAccessibilityEvent?.message == "Conditions refreshed.")
        #expect(pipeline.manualRefreshSuccessEvent != nil)
    }

    @Test("successful Alerts refresh does not emit a Today review eligibility event")
    func manualRefresh_fromAlertsDoesNotEmitReviewEligibleEvent() async {
        let context = makeContext()
        let acceptedAt = Date()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationContext: context,
                refreshKey: context.refreshKey,
                weatherRefreshResult: .success(nil),
                freshness: HomeFreshnessState(
                    lastHotFeedSyncAt: acceptedAt,
                    lastMapProductSyncAt: acceptedAt,
                    lastOutlookSyncAt: acceptedAt,
                    lastWeatherSyncAt: acceptedAt
                )
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession),
            source: .alerts
        )

        #expect(pipeline.didManualRefreshFail == false)
        #expect(pipeline.manualRefreshSuccessEvent == nil)
    }

    @Test("an older Alerts completion does not invalidate a successful Today refresh")
    func manualRefresh_overlappingAlertsCompletionPreservesTodaySuccess() async {
        let context = makeContext()
        let acceptedAt = Date()
        let snapshot = HomeSnapshot(
            locationContext: context,
            refreshKey: context.refreshKey,
            weatherRefreshResult: .success(nil),
            freshness: HomeFreshnessState(
                lastHotFeedSyncAt: acceptedAt,
                lastMapProductSyncAt: acceptedAt,
                lastOutlookSyncAt: acceptedAt,
                lastWeatherSyncAt: acceptedAt
            )
        )
        let alertsGate = AsyncGate()
        let todayGate = AsyncGate()
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: [snapshot, snapshot],
            gates: [alertsGate, todayGate]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(coordinator: coordinator, locationSession: locationSession)

        let alertsRefresh = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: environment,
                source: .alerts
            )
        }
        let alertsStarted = await waitUntil(timeout: .seconds(5)) {
            await coordinator.requestCount() == 1
        }
        #expect(alertsStarted)

        let todayRefresh = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: environment,
                source: .today
            )
        }
        let todayStarted = await waitUntil(timeout: .seconds(5)) {
            await coordinator.requestCount() == 2
        }
        #expect(todayStarted)

        await alertsGate.open()
        await alertsRefresh.value
        #expect(pipeline.manualRefreshSuccessEvent == nil)

        await todayGate.open()
        await todayRefresh.value
        #expect(pipeline.manualRefreshSuccessEvent != nil)
    }

    @Test("manual refresh keeps initial resolution active when fresh location changes")
    func manualRefresh_locationChangeKeepsInitialResolutionActive() async {
        let context = makeContext()
        let movedContext = makeContext(latitude: 39.76, h3Cell: 654_321, timestamp: 200)
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(runGate: gate)
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
            )
        }

        let requestStarted = await waitUntil { await coordinator.requestCount() == 1 }
        #expect(requestStarted)
        locationSession.currentContext = movedContext
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: movedContext)
            )
        )
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false,
                isInitialResolutionInFlight: pipeline.isInitialCoreResolutionInFlight(
                    for: HomeProjection.projectionKey(for: movedContext)
                )
            ) == .noCacheResolving
        )

        await gate.open()
        await refreshTask.value
    }

    @Test("manual refresh reports failure when an accepted requested lane is missing")
    func manualRefresh_doesNotReportSuccessWhenOutlookLaneFails() async {
        let context = makeContext()
        let acceptedAt = Date()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationContext: context,
                refreshKey: context.refreshKey,
                weatherRefreshResult: .success(nil),
                freshness: HomeFreshnessState(
                    lastHotFeedSyncAt: acceptedAt,
                    lastMapProductSyncAt: acceptedAt,
                    lastWeatherSyncAt: acceptedAt
                )
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )

        #expect(pipeline.didManualRefreshFail)
        #expect(pipeline.manualRefreshAccessibilityEvent?.message == "Refresh couldn't complete.")
        #expect(pipeline.manualRefreshSuccessEvent == nil)
    }

    @Test("manual refresh without a resolved context does not announce success")
    func manualRefreshWithoutContext_doesNotAnnounceSuccess() async {
        let coordinator = RecordingHomeIngestionCoordinator(snapshot: .empty)
        let locationSession = FakeLocationSession(currentContext: nil, preparedContext: nil)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )

        #expect(pipeline.didManualRefreshFail)
        #expect(pipeline.manualRefreshAccessibilityEvent?.message == "Refresh couldn't complete.")
    }

    @Test("manual refresh cancellation clears activity without a result announcement")
    func manualRefreshCancellation_doesNotReportFailure() async {
        let context = makeContext()
        let coordinator = RecordingHomeIngestionCoordinator(
            results: [.failure(CancellationError())]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )

        #expect(pipeline.isManualRefreshInFlight == false)
        #expect(pipeline.didManualRefreshFail == false)
        #expect(pipeline.manualRefreshAccessibilityEvent?.message == "Refreshing conditions.")
        #expect(pipeline.manualRefreshSuccessEvent == nil)
        #expect(
            pipeline.isInitialCoreResolutionInFlight(
                for: HomeProjection.projectionKey(for: context)
            ) == false
        )
        #expect(
            TodayContentState.from(
                readinessState: .loadingLocalData,
                hasCachedContent: false,
                hasLiveContent: false,
                isRefreshing: pipeline.isRefreshInFlight,
                isOffline: false,
                isInitialResolutionInFlight: pipeline.isInitialCoreResolutionInFlight(
                    for: HomeProjection.projectionKey(for: context)
                )
            ) == .unavailable
        )
    }

    @Test("automatic refresh remains silent in the manual accessibility channel")
    func automaticRefresh_doesNotAnnounce() async {
        let context = makeContext()
        let acceptedAt = Date()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationContext: context,
                refreshKey: context.refreshKey,
                weatherRefreshResult: .success(nil),
                freshness: HomeFreshnessState(
                    lastHotFeedSyncAt: acceptedAt,
                    lastMapProductSyncAt: acceptedAt,
                    lastOutlookSyncAt: acceptedAt,
                    lastWeatherSyncAt: acceptedAt
                )
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.enqueueRefresh(
            .timer,
            environment: makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        )
        await pipeline.waitForIdle()

        #expect(pipeline.manualRefreshAccessibilityEvent == nil)
    }

    @Test("manual refresh outcome is discarded when its location context changes")
    func manualRefresh_locationChangeDiscardsOldOutcome() async {
        let originalContext = makeContext()
        let movedContext = makeContext(latitude: 39.76, h3Cell: 654_321, timestamp: 200)
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationContext: originalContext,
                refreshKey: originalContext.refreshKey,
                weatherRefreshResult: .success(nil)
            ),
            runGate: gate
        )
        let locationSession = FakeLocationSession(
            currentContext: originalContext,
            preparedContext: originalContext
        )
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(coordinator: coordinator, locationSession: locationSession)
        let refreshTask = Task { @MainActor in
            await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        }

        #expect(await waitUntil { await coordinator.requestCount() == 1 })
        let startEvent = pipeline.manualRefreshAccessibilityEvent
        locationSession.currentContext = movedContext
        await pipeline.handleContextRefreshKeyChange(
            movedContext.refreshKey,
            scenePhase: .active,
            environment: environment
        )
        await gate.open()
        await refreshTask.value

        #expect(pipeline.isManualRefreshInFlight == false)
        #expect(pipeline.didManualRefreshFail == false)
        #expect(pipeline.manualRefreshAccessibilityEvent == startEvent)
    }

    @Test("visible refresh clears stale weather when snapshot omits weather")
    func visibleRefresh_clearsStaleWeatherWhenSnapshotOmitsWeather() async {
        let context = makeContext()
        let staleWeather = sampleWeather()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                weather: nil,
                weatherRefreshResult: .success(nil)
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()
        pipeline.summaryWeather = staleWeather

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.summaryWeather == nil)
    }

    @Test("weather admission survives reopen and stays scoped to the projection location")
    func weatherAdmission_reopensAcceptedStateAndIsolatesLocations() async throws {
        let context = makeContext()
        let movedContext = makeContext(latitude: 39.76, h3Cell: 654_321, timestamp: 200)
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let firstWeather = FakeWeatherClient(weather: sampleWeather())
        let first = makeWeatherExecutor(
            weather: firstWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        let firstSnapshot = try await first.run(plan: weatherPlan(for: context, forced: true))

        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let accepted = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        #expect(accepted.generation == 1)
        #expect(accepted.lastFailure == nil)
        #expect(accepted.lastCanonicalAcceptanceAt != nil)
        #expect(firstSnapshot.freshness.lastWeatherSyncAt == accepted.lastCanonicalAcceptanceAt)

        let reopenedWeather = FakeWeatherClient()
        let reopened = makeWeatherExecutor(
            weather: reopenedWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await reopenedWeather.callCount() == 0)

        let movedWeather = FakeWeatherClient()
        let moved = makeWeatherExecutor(
            weather: movedWeather,
            context: movedContext,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await moved.run(plan: weatherPlan(for: movedContext))
        #expect(await movedWeather.callCount() == 1)
    }

    @Test("fresh scheduled fix alone forces the existing weather lane",
          arguments: ["matching", "cached", "superseded"])
    func freshScheduledFixPreservesWeatherProviderOpportunity(scenario: String) async throws {
        let context = makeContext(timestamp: Date.now.timeIntervalSince1970 - 1)
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let initial = makeWeatherExecutor(weather: FakeWeatherClient(weather: sampleWeather()), context: context,
            projectionStore: projectionStore, feedStateStore: FeedStateStore(directoryURL: directory))
        _ = try await initial.run(plan: weatherPlan(for: context, forced: true))

        let weather = FakeWeatherClient(weather: sampleWeather())
        let scheduled = makeWeatherExecutor(weather: weather, context: context, projectionStore: projectionStore,
                                             feedStateStore: FeedStateStore(directoryURL: directory))
        var weatherPlan = HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
        weatherPlan.lanes = [.weather]
        let plan = weatherPlan
        let execution = BackgroundRefreshExecutionContext(budget: .standard(start: .now))
        if scenario != "cached" {
            execution.recordScheduledFix(.init(coordinates: context.snapshot.coordinates,
                timestamp: scenario == "matching" ? context.snapshot.timestamp : context.snapshot.timestamp - 1,
                accuracy: context.snapshot.accuracy))
        }
        _ = try await BackgroundRefreshExecutionContext.$current.withValue(execution) {
            try await scheduled.run(plan: plan)
        }
        #expect(await weather.callCount() == (scenario == "matching" ? 1 : 0))
    }

    @Test("weather fetch failure preserves the projection and remains due after reopen")
    func weatherAdmission_failedFetchRemainsRetryEligible() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let first = makeWeatherExecutor(
            weather: FakeWeatherClient(weather: sampleWeather()),
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await first.run(plan: weatherPlan(for: context, forced: true))

        let failure = makeWeatherExecutor(
            weather: FakeWeatherClient(result: .failure),
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await failure.run(plan: weatherPlan(for: context, forced: true))
        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let failedRecord = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        let retainedProjection = try #require(await projectionStore.projection(for: context))
        #expect(failedRecord.generation == 1)
        #expect(failedRecord.lastFailure == .transport)
        #expect(retainedProjection.weather == sampleWeather())

        let retryWeather = FakeWeatherClient(weather: sampleWeather())
        let reopened = makeWeatherExecutor(
            weather: retryWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await retryWeather.callCount() == 1)
        #expect(try await FeedStateStore(directoryURL: directory).record(for: feedID)?.generation == 2)
    }

    @Test("weather projection save failure does not advance acceptance and retries after reopen")
    func weatherAdmission_projectionFailureRemainsRetryEligible() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let previousNetworkSuccessAt = Date().addingTimeInterval(-120)
        let store = FeedStateStore(directoryURL: directory)
        _ = try await store.update(.init(
            feedID: feedID,
            attemptedAt: previousNetworkSuccessAt,
            networkSucceededAt: previousNetworkSuccessAt,
            canonicalAcceptedAt: previousNetworkSuccessAt,
            transportSource: .live
        ))
        _ = try await projectionStore.commitCore(
            .init(weather: sampleWeather()),
            for: context,
            loadedAt: previousNetworkSuccessAt
        )
        await projectionStore.failNextSaveForTesting()

        let failed = makeWeatherExecutor(
            weather: FakeWeatherClient(weather: sampleWeather()),
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        let failedSnapshot = try await failed.run(plan: weatherPlan(for: context, forced: true))
        let failedRecord = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        let retainedProjection = try #require(await projectionStore.projection(for: context))
        #expect(failedRecord.generation == 1)
        #expect(failedRecord.lastFailure == .persistence)
        #expect(try #require(failedRecord.lastNetworkSuccessAt) > previousNetworkSuccessAt)
        #expect(failedSnapshot.freshness.lastWeatherSyncAt == nil)
        #expect(retainedProjection.weather == sampleWeather())

        let retryWeather = FakeWeatherClient(weather: sampleWeather())
        let reopened = makeWeatherExecutor(
            weather: retryWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await retryWeather.callCount() == 1)
        #expect(try await FeedStateStore(directoryURL: directory).record(for: feedID)?.generation == 2)
    }

    @Test("interrupted weather attempt remains due after snapshot loading throws and the store reopens")
    func weatherAdmission_interruptedAttemptRetriesAfterReopen() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let initial = makeWeatherExecutor(
            weather: FakeWeatherClient(weather: sampleWeather()),
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await initial.run(plan: weatherPlan(for: context, forced: true))

        let interruptedWeather = FakeWeatherClient(weather: sampleWeather())
        let interrupted = makeWeatherExecutor(
            weather: interruptedWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory),
            snapshotStore: FailingHomeSnapshotReader()
        )
        await #expect(throws: TestFailure.self) {
            _ = try await interrupted.run(plan: weatherPlan(for: context, forced: true))
        }

        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let interruptedRecord = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        #expect(interruptedRecord.generation == 1)
        #expect(interruptedRecord.lastFailure == .cancelled)
        #expect(await interruptedWeather.callCount() == 1)

        let retryWeather = FakeWeatherClient(weather: sampleWeather())
        let reopened = makeWeatherExecutor(
            weather: retryWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await retryWeather.callCount() == 1)
        #expect(try await FeedStateStore(directoryURL: directory).record(for: feedID)?.generation == 2)
    }

    @Test("cancelled weather request remains due after the feed-state store reopens")
    func weatherAdmission_cancelledAttemptRetriesAfterReopen() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let initial = makeWeatherExecutor(
            weather: FakeWeatherClient(weather: sampleWeather()),
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await initial.run(plan: weatherPlan(for: context, forced: true))

        let gate = AsyncGate()
        let interruptedWeather = FakeWeatherClient(result: .success(sampleWeather()), gate: gate)
        let interrupted = makeWeatherExecutor(
            weather: interruptedWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        let task = Task {
            try await interrupted.run(plan: weatherPlan(for: context, forced: true))
        }
        #expect(await waitUntil { await interruptedWeather.callCount() == 1 })
        task.cancel()
        await gate.open()
        _ = try? await task.value

        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let cancelledRecord = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        #expect(cancelledRecord.generation == 1)
        #expect(cancelledRecord.lastFailure == .cancelled)

        let retryWeather = FakeWeatherClient(weather: sampleWeather())
        let reopened = makeWeatherExecutor(
            weather: retryWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await retryWeather.callCount() == 1)
        #expect(try await FeedStateStore(directoryURL: directory).record(for: feedID)?.generation == 2)
    }

    @Test("successful nil weather is accepted only after the projection acknowledges the clear")
    func weatherAdmission_successfulNilIsAuthoritative() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        _ = try await projectionStore.commitCore(
            .init(weather: sampleWeather()),
            for: context,
            loadedAt: Date().addingTimeInterval(-60)
        )

        let weather = FakeWeatherClient(result: .success(nil))
        let executor = makeWeatherExecutor(
            weather: weather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await executor.run(plan: weatherPlan(for: context, forced: true))

        let feedID = "home.weather.\(HomeProjection.projectionKey(for: context))"
        let accepted = try #require(await FeedStateStore(directoryURL: directory).record(for: feedID))
        let projection = try #require(await projectionStore.projection(for: context))
        #expect(accepted.generation == 1)
        #expect(accepted.lastCanonicalAcceptanceAt != nil)
        #expect(projection.weather == nil)

        let skippedWeather = FakeWeatherClient()
        let reopened = makeWeatherExecutor(
            weather: skippedWeather,
            context: context,
            projectionStore: projectionStore,
            feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: weatherPlan(for: context))
        #expect(await skippedWeather.callCount() == 0)
    }

    @Test("timer refresh preserves stale weather when weather lane is skipped")
    func timerRefresh_preservesStaleWeatherWhenWeatherLaneIsSkipped() async {
        let context = makeContext()
        let staleWeather = sampleWeather()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                weather: nil,
                weatherRefreshResult: .skipped
            )
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()
        pipeline.summaryWeather = staleWeather

        await pipeline.enqueueRefresh(
            .timer,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )
        await pipeline.waitForIdle()

        #expect(pipeline.summaryWeather == staleWeather)
    }

    @Test("visible refresh preserves stale weather when weather fetch fails")
    func visibleRefresh_preservesStaleWeatherWhenWeatherFetchFails() async {
        let context = makeContext()
        let staleWeather = sampleWeather()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let weather = FakeWeatherClient(result: .failure)
        let pipeline = HomeRefreshPipeline()
        pipeline.summaryWeather = staleWeather

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                weather: weather,
                locationSession: locationSession
            )
        )

        #expect(pipeline.summaryWeather == staleWeather)
        #expect(await weather.callCount() == 1)
    }

    @Test("visible refresh clears stale weather after a location change when weather fetch fails")
    func visibleRefresh_clearsStaleWeatherAfterLocationChangeWhenWeatherFetchFails() async {
        let oldContext = makeContext()
        let newContext = makeContext(
            latitude: 39.93,
            longitude: -104.61,
            h3Cell: 222_222,
            timestamp: 200
        )
        let staleWeather = sampleWeather()
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: [
                HomeSnapshot(
                    locationSnapshot: oldContext.snapshot,
                    refreshKey: oldContext.refreshKey,
                    weather: staleWeather,
                    weatherRefreshResult: .success(staleWeather)
                ),
                HomeSnapshot(
                    locationSnapshot: newContext.snapshot,
                    refreshKey: newContext.refreshKey,
                    weather: nil,
                    weatherRefreshResult: .failure
                )
            ],
            gates: []
        )
        let locationSession = FakeLocationSession(currentContext: oldContext, preparedContext: oldContext)
        let pipeline = HomeRefreshPipeline()
        pipeline.summaryWeather = staleWeather

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        locationSession.currentContext = newContext
        locationSession.preparedContext = newContext

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(pipeline.summaryWeather == nil)
        #expect(await coordinator.requestCount() == 2)
    }

    @Test("timer refresh keeps sync work on the hot-alert lane")
    func timerRefresh_syncsHotFeedsOnly() async {
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: nil)
        let spc = FakeSpcProvider(outlooks: sampleOutlooks())
        let alerts = FakeAlertProvider()
        let weather = FakeWeatherClient()
        let pipeline = HomeRefreshPipeline()

        await pipeline.enqueueRefresh(
            .timer,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                weather: weather,
                locationSession: locationSession
            )
        )
        await pipeline.waitForIdle()

        #expect(locationSession.prepareCalls.isEmpty)
        #expect(await spc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await alerts.syncCount() == 1)
        #expect(await spc.syncMapProductsCount() == 0)
        #expect(await spc.syncConvectiveOutlooksCount() == 0)
        #expect(await weather.callCount() == 0)
    }

    @Test("scene active refresh persists projection slices through the unified flow")
    func sceneActiveRefresh_persistsProjectionSlices() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let weatherValue = sampleWeather()
        let meso = MD.sampleDiscussionDTOs[1]
        let alert = Watch.sampleWatchRows[1]
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(
            activeMesos: [meso], outlooks: sampleOutlooks(),
            mapSyncOutcome: .init(
                convective: .accepted, fire: .accepted,
                fireSource: .forecast(issued: .now, valid: .now, expires: Date().addingTimeInterval(3600)),
                fireTransportSource: .live
            )
        )
        let alerts = FakeAlertProvider(activeAlerts: [alert])
        let weather = FakeWeatherClient(weather: weatherValue)
        let pipeline = HomeRefreshPipeline()

        await pipeline.handleScenePhaseChange(
            .active,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                weather: weather,
                locationSession: locationSession,
                homeProjectionStore: projectionStore
            )
        )
        await pipeline.waitForIdle()

        let projection = try await projectionStore.projection(for: context)
        let stored = try #require(projection)

        #expect(stored.weather == weatherValue)
        #expect(locationSession.prepareCalls.count == 1)
        #expect(stored.stormRisk == .enhanced)
        #expect(stored.severeRisk == .hail(probability: 0.30))
        #expect(stored.fireRisk == .elevated)
        #expect(stored.activeMesos == [meso])
        #expect(stored.activeAlerts == [alert])
    }

    @Test("projection save failure preserves canonical ingestion data and the prior visible core")
    func projectionSaveFailure_preservesCanonicalDataAndPriorVisibleCore() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousAlert = Watch.sampleWatchRows[0]
        let previousMeso = MD.sampleDiscussionDTOs[0]
        let refreshedAlert = Watch.sampleWatchRows[1]
        let refreshedMeso = MD.sampleDiscussionDTOs[1]
        let previousWeather = sampleWeather()
        let previousLoadedAt = Date(timeIntervalSince1970: 100)
        _ = try await projectionStore.commitCore(
            .init(
                weather: previousWeather,
                slowProducts: (.slight, .wind(probability: 0.10), .elevated),
                hotAlerts: (alerts: [previousAlert], mesos: [previousMeso])
            ),
            for: context,
            loadedAt: previousLoadedAt
        )
        await projectionStore.failNextSaveForTesting()

        let spc = FakeSpcProvider(activeMesos: [refreshedMeso], outlooks: sampleOutlooks())
        let alerts = FakeAlertProvider(activeAlerts: [refreshedAlert])
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.10),
            initialFireRisk: .elevated,
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [previousMeso],
            initialAlerts: [previousAlert]
        )
        pipeline.summaryWeather = previousWeather
        let coordinator = HomeIngestionCoordinator(executor: HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(weather: sampleWeather()),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        ))
        let environment = makeEnvironment(
            spc: spc,
            alerts: alerts,
            coordinator: coordinator,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
        )

        await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: environment)
        let persisted = try #require(await projectionStore.projection(for: context))

        #expect(pipeline.summaryWeather == previousWeather)
        #expect(pipeline.stormRisk == .slight)
        #expect(pipeline.severeRisk == .wind(probability: 0.10))
        #expect(pipeline.fireRisk == .elevated)
        #expect(pipeline.alertSnapshot.alerts == [previousAlert])
        #expect(pipeline.alertSnapshot.mesos == [previousMeso])
        #expect(persisted.activeAlerts == [previousAlert])
        #expect(persisted.activeMesos == [previousMeso])
        #expect(persisted.lastHotAlertsLoadAt == previousLoadedAt)

        let repairedCoordinator = HomeIngestionCoordinator(executor: HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(weather: sampleWeather()),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        ))
        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                coordinator: repairedCoordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.summaryWeather == sampleWeather())
        #expect(pipeline.stormRisk == .enhanced)
        #expect(pipeline.severeRisk == .hail(probability: 0.30))
        #expect(pipeline.fireRisk == .elevated)
        #expect(pipeline.alertSnapshot.alerts == [refreshedAlert])
        #expect(pipeline.alertSnapshot.mesos == [refreshedMeso])
    }

    @Test("projection save failure without durable content suppresses core replacement")
    func projectionSaveFailureWithoutDurableContent_suppressesCoreReplacement() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let visibleWeather = sampleWeather()
        let visibleAlert = Watch.sampleWatchRows[0]
        let visibleMeso = MD.sampleDiscussionDTOs[0]
        let refreshedAlert = Watch.sampleWatchRows[1]
        let refreshedMeso = MD.sampleDiscussionDTOs[1]
        await projectionStore.failNextSaveForTesting()

        let spc = FakeSpcProvider(activeMesos: [refreshedMeso], outlooks: sampleOutlooks())
        let alerts = FakeAlertProvider(activeAlerts: [refreshedAlert])
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.10),
            initialFireRisk: .elevated,
            initialAlertSnapshotRefreshKey: context.refreshKey,
            initialMesos: [visibleMeso],
            initialAlerts: [visibleAlert]
        )
        pipeline.summaryWeather = visibleWeather
        let coordinator = HomeIngestionCoordinator(executor: HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(weather: sampleWeather()),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        ))

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.summaryWeather == visibleWeather)
        #expect(pipeline.stormRisk == .slight)
        #expect(pipeline.severeRisk == .wind(probability: 0.10))
        #expect(pipeline.fireRisk == .elevated)
        #expect(pipeline.alertSnapshot.alerts == [visibleAlert])
        #expect(pipeline.alertSnapshot.mesos == [visibleMeso])
        #expect(try await projectionStore.projection(for: context) == nil)
    }

    @Test("background projection save failure retains canonical data and repairs on retry")
    func backgroundProjectionSaveFailure_retainsCanonicalDataAndRepairsOnRetry() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousAlert = Watch.sampleWatchRows[0]
        let previousMeso = MD.sampleDiscussionDTOs[0]
        let refreshedAlert = Watch.sampleWatchRows[1]
        let refreshedMeso = MD.sampleDiscussionDTOs[1]
        _ = try await projectionStore.commitCore(
            .init(
                weather: sampleWeather(),
                slowProducts: (.slight, .wind(probability: 0.10), .elevated),
                hotAlerts: (alerts: [previousAlert], mesos: [previousMeso])
            ),
            for: context,
            loadedAt: Date(timeIntervalSince1970: 100)
        )
        await projectionStore.failNextSaveForTesting()

        let spc = FakeSpcProvider(activeMesos: [refreshedMeso], outlooks: sampleOutlooks())
        let alerts = FakeAlertProvider(activeAlerts: [refreshedAlert])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(weather: sampleWeather()),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )
        let failedPublications = PipelinePublicationRecorder()

        let failedSnapshot = try await executor.run(
            plan: .init(request: .init(trigger: .backgroundRefresh)),
            progress: .init(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in await failedPublications.append(publication) }
            )
        )
        let retainedProjection = try #require(await projectionStore.projection(for: context))
        let failedPublication = try #require(await failedPublications.firstCore())
        #expect(failedSnapshot.alerts == [refreshedAlert])
        #expect(failedSnapshot.mesos == [refreshedMeso])
        #expect(failedPublication.alerts == [previousAlert])
        #expect(failedPublication.mesos == [previousMeso])
        #expect(retainedProjection.activeAlerts == [previousAlert])
        #expect(retainedProjection.activeMesos == [previousMeso])

        let retryPublications = PipelinePublicationRecorder()
        let repairedSnapshot = try await executor.run(
            plan: .init(request: .init(trigger: .backgroundRefresh)),
            progress: .init(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { publication in await retryPublications.append(publication) }
            )
        )
        let repairedProjection = try #require(await projectionStore.projection(for: context))
        let retryPublication = try #require(await retryPublications.firstCore())
        #expect(repairedSnapshot.alerts == [refreshedAlert])
        #expect(repairedSnapshot.mesos == [refreshedMeso])
        #expect(retryPublication.alerts == [refreshedAlert])
        #expect(retryPublication.mesos == [refreshedMeso])
        #expect(repairedProjection.activeAlerts == [refreshedAlert])
        #expect(repairedProjection.activeMesos == [refreshedMeso])
    }

    @Test("scene active refresh persists empty alert slices for the resolved context")
    func sceneActiveRefresh_persistsEmptyAlertSlices() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(outlooks: sampleOutlooks())
        let alerts = FakeAlertProvider(activeAlerts: [])
        let weather = FakeWeatherClient()
        let pipeline = HomeRefreshPipeline()

        await pipeline.handleScenePhaseChange(
            .active,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                weather: weather,
                locationSession: locationSession,
                homeProjectionStore: projectionStore
            )
        )
        await pipeline.waitForIdle()

        let projection = try #require(await projectionStore.projection(for: context))
//        #expect(projection.activeMesos.isEmpty)
        #expect(projection.activeAlerts.isEmpty)
        #expect(projection.lastHotAlertsLoadAt != nil)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == context.refreshKey)
    }

    @Test("prime refresh keeps the visible summary stable until the follow-up commit lands")
    func sceneActiveRefresh_keepsVisibleSummaryStableDuringPrimeBatch() async throws {
        let context = makeContext()
        let primeSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .enhanced,
            severeRisk: .hail(probability: 0.30),
            fireRisk: .elevated,
            outlooks: sampleOutlooks(),
            latestOutlook: sampleOutlooks().first
        )
        let finalSnapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .moderate,
            severeRisk: .tornado(probability: 0.10),
            fireRisk: .critical,
            outlooks: sampleOutlooks(),
            latestOutlook: sampleOutlooks().last
        )
        let followUpGate = AsyncGate()
        let coordinator = SequencedHomeIngestionCoordinator(
            snapshots: [primeSnapshot, finalSnapshot],
            gates: [nil, followUpGate]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.15),
            initialFireRisk: .critical,
            initialMesos: [MD.sampleDiscussionDTOs[0]],
            initialAlerts: [Watch.sampleWatchRows[0]],
            initialOutlooks: sampleOutlooks(),
            initialOutlook: sampleOutlooks().first
        )
        let environment = makeEnvironment(
            coordinator: coordinator,
            locationSession: locationSession
        )

        await pipeline.handleScenePhaseChange(.active, environment: environment)

        let followUpStarted = await waitUntil(timeout: .seconds(5)) {
            await coordinator.requestCount() == 2
        }
        #expect(followUpStarted)
        #expect(pipeline.stormRisk == .slight)
        #expect(pipeline.severeRisk == .wind(probability: 0.15))
        #expect(pipeline.fireRisk == .critical)
        #expect(pipeline.isRefreshInFlight)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)

        await followUpGate.open()
        await pipeline.waitForIdle()

        #expect(pipeline.stormRisk == .moderate)
        #expect(pipeline.severeRisk == .tornado(probability: 0.10))
        #expect(pipeline.fireRisk == .critical)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == context.refreshKey)
        #expect(pipeline.isRefreshInFlight == false)
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)
    }

    @Test("explicit hot prime updates accepted alerts without risk pinball before the full revision")
    func explicitHotPrime_preservesCoreUntilFullAcceptance() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        _ = try await projectionStore.updateWeather(
            sampleWeather(), for: context, loadedAt: Date(timeIntervalSince1970: 100)
        )
        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .hail(probability: 0.30),
            fireRisk: .elevated,
            for: context,
            loadedAt: Date(timeIntervalSince1970: 110)
        )
        let cached = try #require(await projectionStore.projection(for: context))
        let spc = FakeSpcProvider(
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [Watch.sampleWatchRows[1]])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(result: .failure),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )
        let primePlan = HomeIngestionPlan(request: .init(trigger: .foregroundPrime, locationContext: context))
        #expect(primePlan.isLocationBearing == false)
        let primePublications = PipelinePublicationRecorder()
        _ = try await executor.run(
            plan: primePlan,
            progress: .init(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { await primePublications.append($0) }
            )
        )
        let afterPrime = try #require(await projectionStore.projection(for: context))
        let primeCore = try #require(await primePublications.firstCore())
        let warm = HomeVisibleRevision.derive(previous: nil, observed: cached, projectionKey: cached.projectionKey)
        let afterAlerts = HomeVisibleRevision.derive(
            previous: warm, observed: afterPrime, projectionKey: cached.projectionKey,
            now: Watch.sampleWatchRows[1].issued
        )
        #expect(primeCore.hasAcceptedCoreSnapshot == false)
        #expect(afterPrime.lastSlowProductsLoadAt == cached.lastSlowProductsLoadAt)
        #expect(afterAlerts?.core == cached)
        #expect(afterAlerts?.severeRisk == .hail(probability: 0.30))
        #expect(afterAlerts?.activeAlerts == [Watch.sampleWatchRows[1]])

        await spc.configureMapSync(
            outcome: .accepted,
            stormRisk: .moderate,
            severeRisk: .wind(probability: 0.20),
            fireRisk: .critical
        )
        let fullPublications = PipelinePublicationRecorder()
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .foregroundActivate, locationContext: context)),
            progress: .init(
                markHotAlertsCompleted: {},
                report: { _ in },
                publish: { await fullPublications.append($0) }
            )
        )
        let accepted = try #require(await projectionStore.projection(for: context))
        let fullCore = try #require(await fullPublications.firstCore())
        let promoted = HomeVisibleRevision.derive(
            previous: afterAlerts, observed: accepted, projectionKey: cached.projectionKey
        )
        #expect(fullCore.hasAcceptedCoreSnapshot)
        #expect(promoted?.core == accepted)
        #expect(promoted?.severeRisk == .wind(probability: 0.20))
    }

    @Test("partial SPC acceptance cannot resolve a core after weather failure", arguments: [false, true])
    func partialSlowProductAcceptance_preservesCoreOwnership(hasCachedCore: Bool) async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let cached: HomeProjectionRecord?
        if hasCachedCore {
            _ = try await projectionStore.updateWeather(
                sampleWeather(), for: context, loadedAt: Date(timeIntervalSince1970: 100)
            )
            _ = try await projectionStore.updateSlowProducts(
                stormRisk: .slight,
                severeRisk: .hail(probability: 0.30),
                fireRisk: .elevated,
                for: context,
                loadedAt: Date(timeIntervalSince1970: 110)
            )
            cached = try await projectionStore.projection(for: context)
        } else {
            cached = nil
        }

        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .init(
                convective: .rejected,
                fire: .accepted,
                fireSource: testMapSource(revision: 2)
            ),
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: cached?.stormRisk,
            initialSevereRisk: cached?.severeRisk,
            initialFireRisk: cached?.fireRisk
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                weather: FakeWeatherClient(result: .failure),
                locationSession: locationSession,
                homeProjectionStore: projectionStore
            )
        )

        let persisted = try #require(await projectionStore.projection(for: context))
        let previous = HomeVisibleRevision.derive(
            previous: nil,
            observed: cached,
            projectionKey: persisted.projectionKey
        )
        let visible = HomeVisibleRevision.derive(
            previous: previous,
            observed: persisted,
            projectionKey: persisted.projectionKey
        )
        #expect(persisted.lastSlowProductsLoadAt == cached?.lastSlowProductsLoadAt)
        #expect(visible?.core == cached)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)
        #expect(pipeline.stormRisk == cached?.stormRisk)
        #expect(pipeline.severeRisk == cached?.severeRisk)
        #expect(pipeline.fireRisk == cached?.fireRisk)
    }

    @Test("hot-only publication keeps pipeline core ownership while updating alerts")
    func hotOnlyPublication_keepsCoreOwnership() async {
        let context = makeContext()
        let cachedAlert = Watch.sampleWatchRows[0]
        let acceptedAlert = Watch.sampleWatchRows[1]
        let snapshot = HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .allClear,
            severeRisk: .allClear,
            fireRisk: .clear,
            alerts: [acceptedAlert]
        )
        let coordinator = ScriptedStagedHomeIngestionCoordinator(
            runs: [
                .init(
                    core: .init(
                        runID: UUID(),
                        stage: .core(.init(snapshot: snapshot, hasAcceptedCoreSnapshot: false))
                    ),
                    finalSnapshot: snapshot
                )
            ]
        )
        let pipeline = HomeRefreshPipeline(
            initialSnap: context.snapshot,
            initialStormRisk: .slight,
            initialSevereRisk: .hail(probability: 0.30),
            initialFireRisk: .elevated,
            initialAlerts: [cachedAlert]
        )

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context)
            )
        )

        #expect(pipeline.stormRisk == .slight)
        #expect(pipeline.severeRisk == .hail(probability: 0.30))
        #expect(pipeline.fireRisk == .elevated)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)
        #expect(pipeline.alerts == [acceptedAlert])
    }

    @Test("failed location-scoped reads keep the existing cached projection without marking the context resolved")
    func locationScopedReadFailure_preservesExistingProjection() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let weatherValue = sampleWeather()
        let originalAlert = Watch.sampleWatchRows[0]
        let originalMeso = MD.sampleDiscussionDTOs[0]

        _ = try await projectionStore.updateWeather(
            weatherValue,
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )
        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .wind(probability: 0.15),
            fireRisk: .critical,
            for: context,
            loadedAt: Date(timeIntervalSince1970: 210)
        )
        _ = try await projectionStore.updateHotAlerts(
            alerts: [originalAlert],
            mesos: [originalMeso],
            for: context,
            loadedAt: Date(timeIntervalSince1970: 220)
        )

        let pipeline = HomeRefreshPipeline(
            initialStormRisk: .slight,
            initialSevereRisk: .wind(probability: 0.15),
            initialFireRisk: .critical,
            initialMesos: [originalMeso],
            initialAlerts: [originalAlert]
        )
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(outlooks: sampleOutlooks(), locationReadError: TestFailure.failedRead)
        let alerts = FakeAlertProvider(activeAlerts: [Watch.sampleWatchRows[1]])
        let weather = FakeWeatherClient()

        await pipeline.forceRefreshCurrentContext(
            showsLoading: true,
            environment: makeEnvironment(
                spc: spc,
                alerts: alerts,
                weather: weather,
                locationSession: locationSession,
                homeProjectionStore: projectionStore
            )
        )

        let projection = try await projectionStore.projection(for: context)
        let stored = try #require(projection)

        #expect(stored.weather == weatherValue)
        #expect(stored.stormRisk == .slight)
        #expect(stored.severeRisk == .wind(probability: 0.15))
        #expect(stored.fireRisk == .critical)
        #expect(stored.activeAlerts == [originalAlert])
        #expect(stored.activeMesos == [originalMeso])
        #expect(pipeline.stormRisk == .slight)
        #expect(pipeline.severeRisk == .wind(probability: 0.15))
        #expect(pipeline.fireRisk == .critical)
        #expect(pipeline.mesos == [originalMeso])
        #expect(pipeline.alerts == [originalAlert])
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)
    }

    @Test("rejected slow-product sync preserves projection, widgets, and retry cadence")
    func slowProductRefresh_rejectedSyncPreservesProjectionWidgetsAndRetryCadence() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousTimestamp = Date(timeIntervalSince1970: 200)
        let widgetRecorder = RecordingWidgetSnapshotRefresher()

        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            convectiveSource: testMapSource(revision: 1),
            fireSource: testMapSource(revision: 1),
            for: context,
            loadedAt: previousTimestamp
        )

        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .rejected,
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let weather = FakeWeatherClient()
        let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let projection = try #require(await projectionStore.projection(for: context))
        #expect(projection.stormRisk == .slight)
        #expect(projection.severeRisk == .tornado(probability: 0.15))
        #expect(projection.fireRisk == .critical)
        #expect(projection.lastSlowProductsLoadAt == previousTimestamp)
        #expect(widgetRecorder.refreshCallCount() == 0)
        #expect(await spc.syncMapProductsCount() == 2)
    }

    enum FireRecoveryDay1 {
        case unchanged, deferred, rejected
    }

    @Test("foreground activation assesses missing Fire with fresh SPC feeds",
          arguments: [(HTTPResponse.Source.live, FireRecoveryDay1.unchanged), (.cacheRevalidated304, .unchanged),
                      (.localCache, .unchanged), (.cacheFallback, .unchanged), (.live, .deferred),
                      (.live, .rejected)], [false, true])
    func foregroundActivationAssessesFireAtNewScope(
        scenario: (HTTPResponse.Source, FireRecoveryDay1), hasRetainedProof: Bool
    ) async throws {
        let (transport, day1) = scenario
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        let now = Date()
        let issue = spcTimestamp(now - 7200)
        let retainedData = hasRetainedProof
            ? makeNoAreaData(issue: issue, valid: issue, expire: spcTimestamp(now + 7200))
            : Data(#"{"type":"FeatureCollection","features":[]}"#.utf8)
        let providers = makeConvectiveMovementProviders(
            container: container, now: now, feedStateStore: feed, coherentUpcoming: day1 != .rejected,
            effectiveFireData: retainedData
        )
        let provider = if day1 != .unchanged {
            providers.futureOnly
        } else if transport == .live {
            providers.effective
        } else {
            makeConvectiveMovementProviders(
                container: container, now: .now, feedStateStore: feed, coherentUpcoming: true,
                effectiveTransport: transport
            ).effective
        }
        let store = HomeProjectionStore(modelContainer: container)
        let alerts = FakeAlertProvider(activeAlerts: [])
        let capturedAt = Date().timeIntervalSince1970 - 3
        let origin = makeContext(latitude: 38, longitude: -104.5, timestamp: capturedAt)
        let destination = makeContext(
            latitude: 38.02, longitude: -104.5, h3Cell: 654_321, timestamp: capturedAt + 1
        )
        let locationGate = AsyncGate()
        let location = FakeLocationSession(currentContext: origin, preparedContext: destination, prepareGate: locationGate)
        let logger = Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests")
        let seed = await providers.effective.syncMapProductsOutcome()
        try #require(seed.isFullyAccepted)
        let seedSource = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        _ = try await store.updateSlowProducts(
            stormRisk: .allClear, severeRisk: .allClear, fireRisk: .clear,
            convectiveSource: seed.convectiveSource, fireSource: seed.fireSource, for: origin, loadedAt: .now
        )
        let previousVisible: HomeVisibleRevision?
        if day1 != .unchanged {
            guard case .available(let risk) = await store.day1Risk(for: destination, newlyAcceptedSource: nil) else {
                Issue.record("Expected an effective retained Day 1 assessment")
                return
            }
            let partial = try await store.commitCore(
                .init(slowProducts: (.allClear, .allClear, nil), updatesConvectiveRisk: false,
                      updatesFireRisk: false, day1Risk: risk),
                for: destination
            ).record
            previousVisible = try #require(HomeVisibleRevision.derive(
                previous: nil, observed: partial, projectionKey: partial.projectionKey
            ))
        } else {
            previousVisible = nil
        }
        func makeExecutor(for provider: SpcProvider) -> HomeIngestionExecutor {
            HomeIngestionExecutor(environment: .init(
                logger: logger,
                spcSync: provider,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(result: .failure),
                locationSession: location,
                snapshotStore: HomeSnapshotStore(
                    spcRisk: provider, spcOutlook: provider, arcusAlerts: alerts, arcusMesos: StubHomeMesoQuery()
                ),
                projectionStore: store,
                feedStateStore: feed,
                widgetSnapshotRefresher: nil,
                fireRiskRepo: FireRiskRepo(modelContainer: container)
            ))
        }
        let executor = makeExecutor(for: provider)
        try #require(await store.projection(for: origin)?.fireRisk == .clear)
        let accepted = try #require(await feed.record(for: "spc.map.fire"))
        let acceptedConvective = try #require(await feed.record(for: "spc.map.convective"))
        try #require(await store.projection(for: destination)?.fireRisk == nil)
        #expect(try await store.currentFireProjection(for: destination.snapshot) == nil)

        let pipeline = HomeRefreshPipeline()
        let environment = HomeRefreshPipeline.Environment(
            logger: logger, sync: provider, outlooks: provider,
            coordinator: HomeIngestionCoordinator(executor: executor), locationSession: location
        )
        await pipeline.handleScenePhaseChange(.active, environment: environment)
        let started = await waitUntil { !location.prepareCalls.isEmpty }
        location.currentContext = destination
        location.fireObservationAuthority = LocationObservationAuthority(destination.snapshot)
        await pipeline.handleContextRefreshKeyChange(destination.refreshKey, scenePhase: .active, environment: environment)
        await locationGate.open()
        try #require(started)
        await pipeline.waitForIdle()
        await pipeline.handleScenePhaseChange(.inactive, environment: environment)

        let projection = try #require(await store.projection(for: destination))
        let visible = HomeVisibleRevision.derive(
            previous: previousVisible, observed: projection, projectionKey: HomeProjection.projectionKey(for: destination)
        )
        let read = ModelContext(container)
        let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: read)
        let committedFire = try read.fetch(FetchDescriptor<HomeFireProjection>()).first?.record
        if hasRetainedProof || transport.isNetworkBacked {
            #expect(committedFire?.risk == .clear)
            #expect(committedFire?.observation.hasSameObservation(as: destination.snapshot) == true)
            #expect(committedFire?.revision == source?.id)
            #expect((source?.id == seedSource?.id) == hasRetainedProof)
            if hasRetainedProof { #expect(source?.acceptedAt == seedSource?.acceptedAt) }
        } else {
            #expect(committedFire == nil)
            if !transport.isNetworkBacked { #expect(source?.id == seedSource?.id) }
        }
        let fire = HomeVisibleRevision.Fire.current(
            committedFire, point: destination.snapshot, source: source, at: .now
        )
        let today = HomeView.presentationSnapshot(
            now: .now, visibleRevision: visible, startupProjection: projection, currentContext: destination,
            pipeline: pipeline, isUITestStaticMode: false, acceptedLocation: destination.snapshot, fire: fire
        )
        #expect(projection.stormRisk == .allClear)
        #expect(projection.severeRisk == .allClear)
        #expect(pipeline.lastResolvedLocationScopedRefreshKey == destination.refreshKey)
        let hero = SummaryAwarenessPrimaryState.resolve(
            stormRisk: today.stormRisk, severeRisk: today.severeRisk, fireRisk: today.fireRisk,
            alerts: today.alerts, todayContentState: .current, isStormRiskResolving: false,
            isSevereRiskResolving: false, isFireRiskResolving: false, isOffline: false
        )

        let after = try #require(await feed.record(for: "spc.map.fire"))
        if hasRetainedProof {
            #expect(after == accepted)
            #expect(today.fireRisk == .clear)
            #expect(hero == .quiet)
        } else if transport.isNetworkBacked {
            #expect(projection.fireRisk == .clear)
            #expect(today.fireRisk == .clear)
            #expect(hero == .quiet)
            #expect(after.generation == accepted.generation + 1)
            if day1 != .unchanged {
                let convective = try #require(await feed.record(for: "spc.map.convective"))
                #expect((convective.lastDeferredUntil != nil) == (day1 == .deferred))
                #expect(convective.lastFailure == (day1 == .rejected ? .rejected : nil))
                #expect(convective.lastCanonicalAcceptanceAt == acceptedConvective.lastCanonicalAcceptanceAt)
                #expect(projection.lastSlowProductsLoadAt == previousVisible?.core.lastSlowProductsLoadAt)
            } else {
                _ = try await executor.run(
                    plan: .init(request: .init(trigger: .foregroundActivate, locationContext: destination))
                )
                #expect(try await feed.record(for: "spc.map.fire") == after)
            }
        } else {
            #expect(projection.fireRisk == nil)
            #expect(today.fireRisk == nil)
            #expect(hero == .unavailable)
            #expect(after.generation == accepted.generation)
            #expect(after.lastCanonicalAcceptanceAt == accepted.lastCanonicalAcceptanceAt)
            #expect(after.lastFailure != nil)
            _ = try await executor.run(plan: .init(request: .init(trigger: .foregroundActivate, locationContext: destination)))
            #expect(try await store.projection(for: destination)?.fireRisk == nil)
            #expect(try await store.currentFireProjection(for: destination.snapshot) == nil)

            let repairProvider = makeConvectiveMovementProviders(
                container: container, now: now, feedStateStore: feed, coherentUpcoming: true
            ).effective
            let repair = HomeRefreshPipeline.Environment(
                logger: logger, sync: repairProvider, outlooks: repairProvider,
                coordinator: HomeIngestionCoordinator(executor: makeExecutor(for: repairProvider)),
                locationSession: location
            )
            await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: repair)
            let recovered = try #require(try await store.currentFireProjection(for: destination.snapshot))
            #expect(recovered.risk == .clear)
            #expect(recovered.observation.hasSameObservation(as: destination.snapshot))
            #expect(try await feed.record(for: "spc.map.fire")?.generation == after.generation + 1)
        }
    }

    @Test("activation queued during retained Fire movement keeps its acquisition opportunity")
    func activationBehindMovementOffersFireAcquisition() async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(), transport: .live, now: Date.init
        )
        let point = makeContext(latitude: 39.5, longitude: -104.5)
        let store = HomeProjectionStore(modelContainer: container)
        _ = try await store.updateSlowProducts(
            stormRisk: .allClear, severeRisk: .allClear, fireRisk: .critical, for: point, loadedAt: .now
        )
        let location = FakeLocationSession(currentContext: point, preparedContext: point)
        let spc = FakeSpcProvider()
        let gate = AsyncGate()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader(gate: gate)
        )
        let recorder = FireDeliveryRecorder()

        await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            let movement = Task { try await coordinator.enqueueAndWait(.foregroundLocationChange, locationContext: point) }
            let movementReachedRead = await waitUntil { await gate.isWaiting() }
            #expect(movementReachedRead)
            #expect(await recorder.assessments.map(\.result) == [.risk(.critical)])
            #expect(await spc.syncMapProductsCount() == 0)
            let activation = Task { try await coordinator.enqueueAndWait(.foregroundActivate, locationContext: point) }
            let submitted = await waitUntil { await coordinator.testWaiterCountForWaiterCharacterization() == 2 }
            #expect(submitted)
            await gate.open()
            await #expect(throws: TestFailure.failedRead) { _ = try await movement.value }
            await #expect(throws: TestFailure.failedRead) { _ = try await activation.value }
        }
        #expect(await spc.syncMapProductsCount() == 1)
    }

    @Test("Day 1 progress tracks ordinary maps and Fire revalidation through the proper endpoint",
          arguments: [false, true], [false, true])
    func day1ProgressTracksBothMapPaths(freshMaps: Bool, acceptsUndated: Bool) async throws {
        actor Trace {
            enum Entry: Equatable {
                case progress(HomeIngestionProgressEvent)
                case core(acceptedDay1: Bool)
            }
            private(set) var entries: [Entry] = []
            func append(_ entry: Entry) { entries.append(entry) }
        }
        let now = Date() - 5
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        if freshMaps {
            for id in ["spc.map.convective", "spc.map.fire", "spc.outlook"] {
                _ = try await feed.update(.init(
                    feedID: id, attemptedAt: now, networkSucceededAt: now,
                    canonicalAcceptedAt: now, transportSource: .live
                ))
            }
        }
        if acceptsUndated {
            try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedAllClearConvectiveBatch(
                syncTime: now
            )
        }
        let fake = FakeSpcProvider(mapSyncOutcome: .init(
            convective: acceptsUndated ? .accepted : .rejected,
            fire: .rejected,
            convectiveSource: acceptsUndated ? .acceptedAllClear(at: now) : nil
        ))
        let point = makeContext(timestamp: now.timeIntervalSince1970)
        let location = FakeLocationSession(currentContext: point, preparedContext: point)
        let alerts = FakeAlertProvider(activeAlerts: [])
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: FireRiskRepo(modelContainer: container), location: location, spc: fake,
            feed: feed, snapshotStore: HomeSnapshotStore(
                spcRisk: fake, spcOutlook: fake, arcusAlerts: alerts, arcusMesos: fake
            )
        )
        let trace = Trace()
        let trigger: HomeRefreshTrigger = freshMaps ? .foregroundActivate : .manualRefresh
        _ = try await coordinator.enqueueAndWait(
            .init(trigger: trigger, locationContext: point),
            progress: { update in
                if let event = update.latestEvent { await trace.append(.progress(event)) }
            },
            publication: { update in
                if case .core(let core) = update.stage {
                    await trace.append(.core(acceptedDay1: core.acceptedDay1 != nil))
                }
            }
        )
        #expect(await fake.syncMapProductsCount() == 1)
        #expect(await fake.mapRevalidationCalls == (freshMaps ? 1 : 0))
        let fire = HomeIngestionProgressScope.fireProducts(refreshKey: point.refreshKey)
        let entries = await trace.entries.filter {
            [.progress(.started(.day1Products)), .progress(.completed(.day1Products)),
             .progress(.started(fire)), .progress(.completed(fire)), .core(acceptedDay1: false),
             .core(acceptedDay1: true)].contains($0)
        }
        let start: [Trace.Entry] = [.progress(.started(.day1Products)), .progress(.started(fire)),
                                    .progress(.completed(fire))]
        let day1Complete = Trace.Entry.progress(.completed(.day1Products))
        let core = Trace.Entry.core(acceptedDay1: acceptsUndated)
        #expect(entries == start + (acceptsUndated ? [core, day1Complete] : [day1Complete, core]))
    }

    @Test("movement with terminal Fire evidence does not signal Fire work during convective fetch")
    func convectiveOnlyRefreshDoesNotReportFireActivity() async throws {
        let container = try fireAssessmentContainer()
        let now = Date()
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeNoAreaData(issue: spcTimestamp(now - 3600), valid: spcTimestamp(now - 3600),
                                 expire: spcTimestamp(now + 3600)),
            transport: .live, now: { now }
        )
        let point = makeContext(latitude: 51, longitude: -104.5, timestamp: now.timeIntervalSince1970 - 2)
        let location = FakeLocationSession(currentContext: point, preparedContext: point)
        let gate = AsyncGate()
        let store = HomeProjectionStore(modelContainer: container)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: FireRiskRepo(modelContainer: container), location: location,
            spc: FakeSpcProvider(), snapshotStore: FailingHomeSnapshotReader(), projectionStore: store
        )
        let slowProducts = HomeIngestionProgressScope.lane(.slowProducts, refreshKey: point.refreshKey)
        let run = Task {
            try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundLocationChange, locationContext: point),
                progress: { progress in
                    let fireProducts = HomeIngestionProgressScope.fireProducts(refreshKey: point.refreshKey)
                    #expect(!progress.activeScopes.contains(fireProducts))
                    if progress.latestEvent == .started(slowProducts) { await gate.wait() }
                }
            )
        }
        let gated = await waitUntil { await gate.isWaiting() }
        let terminal = try? await store.currentFireProjection(for: point.snapshot)
        await gate.open()
        await #expect(throws: TestFailure.failedRead) { _ = try await run.value }
        #expect(gated)
        #expect(terminal?.observation.hasSameObservation(as: point.snapshot) == true)
        #expect(terminal?.risk == nil)
    }

    @Test("foreground retained Fire commits while the admitted hot-alert response is suspended")
    func foregroundFireCommitsDuringHotAlertResponse() async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("hot-alert-overlap.store")
        let container = try openFireAssessmentDiskStore(at: url)
        let now = Date()
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(issue: spcTimestamp(now - 3600), valid: spcTimestamp(now - 3600),
                               expire: spcTimestamp(now + 3600)),
            transport: .live, now: Date.init
        )
        let point = makeContext(latitude: 39.5, longitude: -104.5, timestamp: now.timeIntervalSince1970 - 2)
        let location = FakeLocationSession(currentContext: point, preparedContext: point)
        location.fireObservationAuthority = LocationObservationAuthority(point.snapshot)
        let gate = AsyncGate()
        let warning = Self.fireOverlapWarning(at: now)
        let alerts = FakeAlertProvider(activeAlerts: [warning], syncGate: gate)
        let spc = FakeSpcProvider()
        let store = HomeProjectionStore(modelContainer: container)
        let coordinator = HomeIngestionCoordinator(executor: HomeIngestionExecutor(environment: .init(
            logger: .appHomeRefresh, spcSync: spc, arcusAlertSync: alerts,
            weatherClient: FakeWeatherClient(result: .failure), locationSession: location,
            snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
            projectionStore: store, widgetSnapshotRefresher: nil, fireRiskRepo: FireRiskRepo(modelContainer: container)
        )))
        let hot = Task { try await coordinator.enqueueAndWait(.sessionTick) }
        let admitted = await waitUntil { await gate.isWaiting() }
        let fire = Task { try await coordinator.enqueueAndWait(
            .init(trigger: .foregroundFireObservation, fireObservation: point.snapshot)
        ) }
        let committedBeforeRelease = await waitUntil {
            (try? await store.currentFireProjection(for: point.snapshot))?.risk == .critical
        }
        let diskFireBeforeRelease = Result {
            let reopened = try ModelContext(openFireAssessmentDiskStore(at: url))
            let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: reopened)
            let projection = try reopened.fetch(FetchDescriptor<HomeFireProjection>()).first?.record
            return HomeVisibleRevision.Fire.current(projection, point: point.snapshot, source: source, at: .now)
        }
        let requestsBeforeRelease = await spc.syncMapProductsCount()
        await gate.open()
        let snapshot = try await hot.value
        _ = try await fire.value

        #expect(admitted)
        #expect(committedBeforeRelease)
        #expect(requestsBeforeRelease == 0)
        #expect(await spc.syncMapProductsCount() == 0)
        #expect(await alerts.syncCount() == 1)
        #expect(snapshot.alerts.map(\.id) == [warning.id])
        let regional = try #require(await store.projection(for: point))
        let currentFire = try #require(await store.currentFireProjection(for: point.snapshot))
        #expect(try diskFireBeforeRelease.get() == .point(currentFire))
        #expect(regional.activeAlerts.map(\.id) == [warning.id])
        let primary = SummaryAwarenessPrimaryState.resolve(
            stormRisk: nil, severeRisk: nil, fireRisk: currentFire.risk, alerts: regional.activeAlerts,
            todayContentState: .current, isStormRiskResolving: false, isSevereRiskResolving: false,
            isFireRiskResolving: false, isOffline: false
        )
        guard case .alert(let title, _, _, _) = primary else {
            Issue.record("Expected the accepted warning to take precedence over critical Fire Risk")
            return
        }
        #expect(title == warning.title)
    }

    @Test("foreground Fire keeps its execution opportunity beside expired background work", arguments: [false, true])
    func foregroundFireSurvivesPendingBackgroundDeadline(foregroundFirst: Bool) async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(), transport: .live, now: Date.init
        )
        let point = makeContext(latitude: 39.5, longitude: -104.5, timestamp: Date().timeIntervalSince1970 - 2)
        let location = FakeLocationSession(currentContext: point, preparedContext: point)
        let spc = FakeSpcProvider()
        let gate = AsyncGate()
        let store = HomeProjectionStore(modelContainer: container)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader(gate: gate), projectionStore: store
        )
        let recorder = FireDeliveryRecorder()
        let background = BackgroundRefreshExecutionContext(budget: .standard(start: .now))

        await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            let active = Task { try await coordinator.enqueueAndWait(.sessionTick) }
            let activeReachedRead = await waitUntil { await gate.isWaiting() }
            #expect(activeReachedRead)

            func queueBackground() -> Task<HomeSnapshot, Error> {
                Task {
                    try await BackgroundRefreshExecutionContext.$current.withValue(background) {
                        try await coordinator.enqueueAndWait(.backgroundLocationChange)
                    }
                }
            }
            func queueForeground() -> Task<HomeSnapshot, Error> {
                Task {
                    try await BackgroundRefreshExecutionContext.$current.withValue(background) {
                        try await coordinator.enqueueAndWait(
                            .init(trigger: .foregroundFireObservation, fireObservation: point.snapshot)
                        )
                    }
                }
            }

            func foregroundCommitted() async -> Bool {
                await waitUntil {
                    (try? await store.currentFireProjection(for: point.snapshot))?.risk == .critical
                }
            }

            let foreground: Task<HomeSnapshot, Error>
            let bounded: Task<HomeSnapshot, Error>
            if foregroundFirst {
                foreground = queueForeground()
                #expect(await foregroundCommitted())
                bounded = queueBackground()
                #expect(await waitUntil { await coordinator.testPendingPlanForWaiterCharacterization() != nil })
                await background.deadlineState.markExceeded()
            } else {
                bounded = queueBackground()
                #expect(await waitUntil { await coordinator.testPendingPlanForWaiterCharacterization() != nil })
                await background.deadlineState.markExceeded()
                foreground = queueForeground()
                #expect(await foregroundCommitted())
            }
            await gate.open()

            await #expect(throws: TestFailure.failedRead) { _ = try await active.value }
            await #expect(throws: CancellationError.self) { _ = try await bounded.value }
            do {
                _ = try await foreground.value
            } catch {
                Issue.record("Foreground Fire inherited the background execution failure: \(error)")
            }
        }
        #expect(await recorder.assessments.map(\.observation) == [point.snapshot])
        #expect(await spc.syncMapProductsCount() == 0)
    }

    private static func fireOverlapWarning(at now: Date) -> AlertDTO {
        AlertDTO(
            id: "fire-overlap-warning", messageId: nil, title: "Tornado Warning", headline: "Tornado Warning",
            issued: now - 120, expires: now + 3600, ends: now + 3600, messageType: "Alert", sender: nil,
            severity: "Severe", urgency: "Immediate", certainty: "Observed", description: "",
            instruction: nil, response: nil, areaSummary: "", tornadoDetection: nil,
            tornadoDamageThreat: nil, maxWindGust: nil, maxHailSize: nil, windThreat: nil,
            hailThreat: nil, thunderstormDamageThreat: nil, flashFloodDetection: nil, flashFloodDamageThreat: nil
        )
    }

    @Test("overlapping ordinary and local Fire preserve the newer committed point and derived files",
          arguments: [false, true])
    func foregroundFireWinsOverDelayedOrdinaryAssessment(atPublication: Bool) async throws {
        let container = try fireAssessmentContainer()
        let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let repo = FireRiskRepo(modelContainer: container)
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let awareness = WeatherAwarenessSnapshotStore(directoryURL: directory)
        let widgetFile = WidgetSnapshotStore(directoryURL: directory)
        let widget = WidgetSnapshotRefreshCoordinator(store: widgetFile, reloadTimeline: { _ in })
        await store.configureAwarenessSnapshots(awareness)

        let now = Date()
        let issue = spcTimestamp(now - 3600)
        let expiry = spcTimestamp(now + 3600)
        _ = try await maps.commitAcceptedFireBatch(
            data: makeFireData(issue: issue, valid: issue, expire: expiry), transport: .live, now: { now - 20 }
        )
        let provider = LocationProvider(geocoder: FireFixtureGeocoder())
        let firstPoint = CLLocationCoordinate2D(latitude: 39.51, longitude: -104.9999)
        let secondPoint = CLLocationCoordinate2D(latitude: 39.51, longitude: -105.0001)
        let cell = try SwiftyH3Hasher().h3Cell(for: firstPoint)
        try #require(try SwiftyH3Hasher().h3Cell(for: secondPoint) == cell)
        let first = makeContext(latitude: firstPoint.latitude, longitude: firstPoint.longitude, h3Cell: cell,
                                timestamp: now.timeIntervalSince1970 - 10)
        let second = makeContext(latitude: secondPoint.latitude, longitude: secondPoint.longitude, h3Cell: cell,
                                 timestamp: now.timeIntervalSince1970 - 5)
        func accept(_ point: LocationSnapshot) async -> Bool {
            await provider.send(update: .init(
                coordinates: point.coordinates, timestamp: point.timestamp, accuracy: point.accuracy, forceAcceptance: true
            )) == .accepted
        }

        try #require(await accept(first.snapshot))
        let location = FakeLocationSession(currentContext: first, preparedContext: first)
        location.fireObservationAuthority = provider.observationAuthority
        let resumedOrdinaryGate = AsyncGate()
        let spc = FakeSpcProvider(convectiveOutlookGate: resumedOrdinaryGate)
        let warning = Self.fireOverlapWarning(at: now)
        let alerts = FakeAlertProvider(activeAlerts: [warning])
        let coordinator = HomeIngestionCoordinator(executor: HomeIngestionExecutor(environment: .init(
            logger: .appHomeRefresh, spcSync: spc, arcusAlertSync: alerts,
            weatherClient: FakeWeatherClient(result: .failure), locationSession: location,
            snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
            projectionStore: store, widgetSnapshotRefresher: widget, fireRiskRepo: repo
        )))
        let gate = AsyncGate()
        if atPublication {
            await store.setAwarenessPublicationCheckpointForTesting { _ in await gate.wait() }
        }
        let ordinary = Task {
            try await HomeFireAssessmentDelivery.$observer.withValue({ _ in
                if !atPublication { await gate.wait() }
            }) {
                try await coordinator.enqueueAndWait(.foregroundLocationChange, locationContext: first)
            }
        }
        let suspended = await waitUntil { await gate.isWaiting() }
        await store.setAwarenessPublicationCheckpointForTesting(nil)

        // Release the older run on every failure path.
        let winner: Result<(HomeFireProjectionRecord, WeatherAwarenessResult, WidgetSnapshot), Error>
        do {
            try #require(suspended)
            let previous = try await store.currentFireProjection(for: first.snapshot)
            #expect(previous?.risk == (atPublication ? .critical : nil))
            try #require(await accept(second.snapshot))
            location.latestFireObservation = second.snapshot
            if atPublication {
                let replacement = spcTimestamp(now - 1800)
                _ = try await maps.commitAcceptedFireBatch(
                    data: makeNoAreaData(issue: replacement, valid: replacement, expire: expiry),
                    transport: .live, now: { now - 1 }
                )
                await store.publishFireSourceReplacement(widgetRefresher: widget)
            }
            let local = Task { try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: second.snapshot)
            ) }
            let publishedWhileSuspended = await waitUntil {
                guard case .snapshot(let saved) = widgetFile.load() else { return false }
                return saved.fireSource?.observedAt == second.snapshot.timestamp
            }
            if !publishedWhileSuspended { local.cancel() }
            _ = await local.result
            try #require(publishedWhileSuspended)
            let committed = try #require(await store.currentFireProjection(for: second.snapshot))
            let localAwareness = await awareness.read(now: .now)
            guard case .assessment(let assessment) = localAwareness,
                  case .snapshot(let saved) = widgetFile.load() else {
                throw TestFailure.failedRead
            }
            #expect(assessment.fireSource?.observedAt == second.snapshot.timestamp)
            #expect(assessment.fireSource?.revision == committed.revision)
            #expect(assessment.fireSource == saved.fireSource)
            winner = .success((committed, localAwareness, saved))
        } catch {
            winner = .failure(error)
        }
        await gate.open()
        // The ordinary run has returned from the older Fire commit and attempted any associated
        // file writes. It cannot yet reassess or publish from its later core transaction.
        let resumed = await waitUntil { await resumedOrdinaryGate.isWaiting() }
        let resumedAwareness = await awareness.read(now: .now)
        let resumedWidget = widgetFile.load()
        await resumedOrdinaryGate.open()
        let result = try await ordinary.value
        let (committed, localAwareness, localWidget) = try winner.get()

        #expect(resumed)
        #expect(resumedAwareness == localAwareness)
        guard case .snapshot(let afterResume) = resumedWidget else {
            Issue.record("Expected the local Fire widget to remain published while ordinary ingestion resumes")
            return
        }
        #expect(afterResume.fireSource == localWidget.fireSource)
        #expect(afterResume.fireRisk == localWidget.fireRisk)
        #expect(afterResume.selectedAlert == localWidget.selectedAlert)
        #expect(committed.risk == .clear)
        #expect(committed.observation.hasSameObservation(as: second.snapshot))
        #expect(try await store.currentFireProjection(for: second.snapshot) == committed)
        #expect(try await store.currentFireProjection(for: first.snapshot) == nil)
        let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        #expect(committed.revision == source?.id)
        #expect(result.alerts.map(\.id) == [warning.id])
        #expect(result.riskProfileChange == nil)
        #expect(await spc.syncMapProductsCount() == 0)
        let savedAwareness = await awareness.read(now: .now)
        guard case .assessment(let assessment) = savedAwareness, case .snapshot(let saved) = widgetFile.load() else {
            Issue.record("Expected accepted awareness and widget files after both runs")
            return
        }
        #expect(assessment.risks.fire == .clear)
        #expect(assessment.events.map(\.id) == [warning.id])
        #expect(saved.fireRisk?.severity == 0)
        #expect(saved.selectedAlert?.title == warning.title)
        #expect(assessment.fireSource == saved.fireSource)
        #expect(saved.fireSource?.observedAt == second.snapshot.timestamp)
        #expect(saved.fireSource?.revision == committed.revision)
    }

    private func openFireAssessmentDiskStore(at url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: url)
        return try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                                  configurations: configuration)
    }

    @Test("accepted Fire point changes use retained geometry before optional Home reads")
    func retainedFireAssessmentFollowsAcceptedMovement() async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("movement.store")
        let container = try openFireAssessmentDiskStore(at: url)
        let repo = FireRiskRepo(modelContainer: container)
        let feed = FeedStateStore(directoryURL: directory)
        let spc = makeSpcProviderForMapSyncTests(
            container: container,
            client: FireMockClient(fireData: makeFireData(squareAt: (-104.00005, 39))),
            feedStateStore: feed
        )
        try #require(await spc.syncMapProductsOutcome().fire == .accepted)
        let accepted = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        let freshness = try #require(await feed.record(for: "spc.map.fire"))
        let now = Date()
        let cell = try SwiftyH3Hasher().h3Cell(for: .init(latitude: 39.5, longitude: -104.00006))
        let sameCell = try SwiftyH3Hasher().h3Cell(for: .init(latitude: 39.5, longitude: -104.00004))
        let otherCell = try SwiftyH3Hasher().h3Cell(for: .init(latitude: 39.5, longitude: -103.98))
        try #require(cell == sameCell && cell != otherCell)
        let origin = makeContext(latitude: 39.5, longitude: -104.00006, h3Cell: cell,
                                 timestamp: now.timeIntervalSince1970 - 3)
        let sameKey = makeContext(latitude: 39.5, longitude: -104.00004, h3Cell: sameCell,
                                  timestamp: now.timeIntervalSince1970 - 2)
        let crossed = makeContext(latitude: 39.5, longitude: -103.98, h3Cell: otherCell,
                                  timestamp: now.timeIntervalSince1970 - 1)
        try #require(origin.refreshKey == sameKey.refreshKey && sameKey.refreshKey != crossed.refreshKey)
        try #require(HomeProjection.projectionKey(for: origin) == HomeProjection.projectionKey(for: sameKey))
        let location = FakeLocationSession(currentContext: origin, preparedContext: origin)
        let recorder = FireDeliveryRecorder()
        let widgets = RecordingWidgetSnapshotRefresher()
        let store = HomeProjectionStore(modelContainer: container)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader(), widgetSnapshotRefresher: widgets, projectionStore: store
        )

        func expectReopenedFire(at point: LocationContext) throws {
            // Read through a new container after the movement and exercise Today's cold presentation.
            let reopened = try openFireAssessmentDiskStore(at: url)
            let read = ModelContext(reopened)
            let source = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: read))
            let committed = try #require(try read.fetch(FetchDescriptor<HomeFireProjection>()).first?.record)
            #expect(source.id == accepted.id)
            #expect(source.acceptedAt == accepted.acceptedAt)
            #expect(committed.observation.hasSameObservation(as: point.snapshot))
            #expect(committed.risk == .critical)
            let today = HomeView.presentationSnapshot(
                now: .now, visibleRevision: nil, startupProjection: nil, currentContext: point,
                pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: point.snapshot,
                fire: .current(committed, point: point.snapshot, source: source, at: .now)
            )
            #expect(today.fireRisk == .critical)
        }

        try await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            _ = try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: origin.snapshot)
            )
            let prior = try #require(try await repo.assessDay1WindRH(origin.snapshot, at: .now))
            let gate = AsyncGate()
            let lateSave = Task {
                try await HomeFireAssessmentDelivery.$observer.withValue({ _ in await gate.wait() }) {
                    try await store.commitFire(.init(
                        assessment: prior, acceptingRevision: nil, observationAuthority: nil,
                        observationExpiresAt: now + 300
                    ))
                }
            }
            do {
                try #require(await waitUntil { await gate.isWaiting() })
                location.latestFireObservation = sameKey.snapshot
                _ = try await coordinator.enqueueAndWait(
                    .init(trigger: .foregroundFireObservation, fireObservation: sameKey.snapshot)
                )
            } catch {
                await gate.open()
                _ = try? await lateSave.value
                throw error
            }
            await gate.open()
            #expect(try await lateSave.value == nil)
            try expectReopenedFire(at: sameKey)
            location.currentContext = crossed
            location.latestFireObservation = crossed.snapshot
            await #expect(throws: TestFailure.failedRead) {
                _ = try await coordinator.enqueueAndWait(.foregroundLocationChange, locationContext: crossed)
            }
        }

        let delivered = await recorder.assessments
        #expect(delivered.map(\.observation) == [origin.snapshot, sameKey.snapshot, crossed.snapshot])
        #expect(delivered.map(\.result) == [.risk(.clear), .risk(.critical), .risk(.critical)])
        #expect(try await feed.record(for: "spc.map.fire") == freshness)
        #expect(delivered.map(\.acceptedAt) == Array(repeating: accepted.acceptedAt, count: 3))
        #expect(delivered.map(\.revision) == Array(repeating: accepted.id, count: 3))

        try expectReopenedFire(at: crossed)
        #expect(widgets.refreshCallCount() == 3)
        #expect(widgets.lastInput()?.publication?.fire?.source.observedAt == crossed.snapshot.timestamp)
        #expect(widgets.lastInput()?.fireRisk == .critical)
        #expect(widgets.lastInput()?.riskSnapshotTimestamp == nil)
        #expect(widgets.lastInput()?.alertSnapshotTimestamp == nil)
    }

    @Test("duplicate Fire callbacks share an active read and canceled reads remain retryable")
    func fireObservationCoalescesAndRetriesAfterCancellation() async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(), transport: .live, now: Date.init
        )
        let context = makeContext(latitude: 39.5, longitude: -104.00001)
        let moved = makeContext(latitude: 39.5, longitude: -103.99999, timestamp: 101)
        let location = FakeLocationSession(currentContext: context, preparedContext: context)
        let recorder = FireDeliveryRecorder()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: FakeSpcProvider(),
            snapshotStore: FailingHomeSnapshotReader()
        )

        try await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            let gate = AsyncGate()
            location.fireObservationGate = gate
            let request = HomeIngestionRequest(trigger: .foregroundFireObservation, fireObservation: context.snapshot)
            let first = Task { try await coordinator.enqueueAndWait(request) }
            let duplicate = Task { try await coordinator.enqueueAndWait(request) }
            await coordinator.waitForTestWaiterCount(atLeast: 2)
            await gate.open()
            _ = try await first.value
            _ = try await duplicate.value
            // One assessment plus one commit-time observation check for both waiters.
            #expect(location.fireObservationReadCount == 2)

            let cancelGate = AsyncGate()
            location.fireObservationGate = cancelGate
            location.latestFireObservation = moved.snapshot
            let retry = HomeIngestionRequest(trigger: .foregroundFireObservation, fireObservation: moved.snapshot)
            let cancelled = Task { try await coordinator.enqueueAndWait(retry) }
            let started = await waitUntil { location.fireObservationReadCount == 3 }
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
            await cancelGate.open()
            #expect(started)
            _ = try await coordinator.enqueueAndWait(retry)
        }

        let delivered = await recorder.assessments
        #expect(delivered.map(\.observation) == [context.snapshot, moved.snapshot])
    }

    @Test("a delayed older Fire callback cannot wait on a queued newer point")
    func olderFireObservationCannotJoinPendingNewerPoint() async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(), transport: .live, now: Date.init
        )
        let origin = makeContext(timestamp: 100)
        let newest = makeContext(latitude: 39.8, timestamp: 102)
        let older = makeContext(latitude: 39.7, timestamp: 101)
        let location = FakeLocationSession(currentContext: origin, preparedContext: origin)
        let gate = AsyncGate()
        location.fireObservationGate = gate
        let recorder = FireDeliveryRecorder()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: FakeSpcProvider(),
            snapshotStore: FailingHomeSnapshotReader()
        )
        let olderCompleted = CompletionFlag()

        try await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            let active = Task { try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: origin.snapshot)
            ) }
            await coordinator.waitForTestWaiterCount(atLeast: 1)
            let latest = Task { try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: newest.snapshot)
            ) }
            await coordinator.waitForTestWaiterCount(atLeast: 2)
            let delayed = Task {
                do {
                    _ = try await coordinator.enqueueAndWait(
                        .init(trigger: .foregroundFireObservation, fireObservation: older.snapshot)
                    )
                    await olderCompleted.markFinished()
                } catch {
                    await olderCompleted.markFinished()
                    throw error
                }
            }
            let cancelledWhileQueued = await waitUntil { await olderCompleted.isFinished() }
            if !cancelledWhileQueued { delayed.cancel() }
            location.latestFireObservation = newest.snapshot
            await gate.open()
            _ = try await active.value
            _ = try await latest.value
            #expect(cancelledWhileQueued)
            await #expect(throws: CancellationError.self) { _ = try await delayed.value }
        }
        #expect(await recorder.assessments.map(\.observation) == [newest.snapshot])
    }

    @Test("activation during movement delivers the newest accepted point before optional reads")
    func activationDeliversLatestFireObservation() async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(squareAt: (-105.5, 39)), transport: .live, now: Date.init
        )
        let origin = makeContext(latitude: 39.5, longitude: -104.00001)
        let moved = makeContext(latitude: 39.5, longitude: -103.99999)
        let locationGate = AsyncGate()
        let location = FakeLocationSession(currentContext: nil, preparedContext: origin, prepareGate: locationGate)
        let spc = FakeSpcProvider()
        let recorder = FireDeliveryRecorder()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader()
        )
        let pipeline = HomeRefreshPipeline()
        let environment = HomeRefreshPipeline.Environment(
            logger: .appHomeRefresh, sync: spc, outlooks: spc, coordinator: coordinator, locationSession: location
        )

        await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            await pipeline.handleScenePhaseChange(.active, environment: environment)
            let started = await waitUntil { !location.prepareCalls.isEmpty }
            location.latestFireObservation = moved.snapshot
            await locationGate.open()
            #expect(started)
            await pipeline.waitForIdle()
            await pipeline.handleScenePhaseChange(.inactive, environment: environment)
        }

        let delivered = await recorder.assessments
        #expect(delivered.map(\.observation) == [moved.snapshot])
        #expect(delivered.map(\.result) == [.risk(.clear)])
    }

    @Test("stationary source acceptance delivers the real undated UUID only in the accepting run")
    func undatedFireAssessmentIsScopedToAcceptance() async throws {
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        let now = Date()
        let repo = FireRiskRepo(modelContainer: container)
        let context = makeContext(latitude: 39.5, longitude: -104.00001)
        let location = FakeLocationSession(currentContext: context, preparedContext: context)
        let recorder = FireDeliveryRecorder()
        let spc = makeConvectiveMovementProviders(
            container: container, now: now, feedStateStore: feed, coherentUpcoming: true
        ).effective
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc, feed: feed,
            snapshotStore: FailingHomeSnapshotReader()
        )
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(), transport: .live, now: Date.init
        )

        try await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            _ = try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: context.snapshot)
            )
            let pipeline = HomeRefreshPipeline()
            await pipeline.forceRefreshCurrentContext(
                showsLoading: true,
                environment: .init(logger: .appHomeRefresh, sync: spc, outlooks: spc,
                                   coordinator: coordinator, locationSession: location)
            )
            await #expect(throws: TestFailure.failedRead) {
                _ = try await coordinator.enqueueAndWait(.manualRefresh)
            }
            let moved = makeContext(latitude: 39.5, longitude: -104.00002, timestamp: 101)
            location.latestFireObservation = moved.snapshot
            _ = try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: moved.snapshot)
            )
        }

        let delivered = await recorder.assessments
        let stored = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        let revision = try #require(stored)
        #expect(delivered.map(\.result) == [.risk(.critical), .risk(.clear)])
        #expect(delivered.last?.revision == revision.id)
        #expect(delivered.first?.revision != revision.id)
        #expect(delivered.last?.expires == nil)
    }

    @Test("background Fire opportunities deliver dated no-areas with exact-point coverage",
          arguments: [(HomeRefreshTrigger.backgroundRefresh, true), (.backgroundLocationChange, false)])
    func backgroundFireAssessmentRespectsCoverage(entry: (HomeRefreshTrigger, Bool)) async throws {
        let (trigger, covered) = entry
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        let now = Date()
        let issued = spcTimestamp(now - 3600)
        let expires = spcTimestamp(now + 3600)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeNoAreaData(issue: issued, valid: issued, expire: expires), transport: .live, now: Date.init
        )
        let context = covered ? makeContext(latitude: 39.5, longitude: -104.5)
            : makeContext(latitude: 51, longitude: -104.5)
        let location = FakeLocationSession(currentContext: nil, preparedContext: context)
        let recorder = FireDeliveryRecorder()
        let spc = FakeSpcProvider(mapSyncOutcome: .skipped)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader()
        )
        let budget = BackgroundRefreshExecutionContext(budget: .standard(start: .now))
        await BackgroundRefreshExecutionContext.$current.withValue(budget) {
            await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
                await #expect(throws: TestFailure.failedRead) {
                    _ = try await coordinator.enqueueAndWait(trigger)
                }
            }
        }

        let delivered = await recorder.assessments
        #expect(delivered.map(\.observation) == [context.snapshot])
        #expect(delivered.map(\.result) == [covered ? .risk(.clear) : .noMatchUnknownCoverage])
        #expect(location.scheduledPrepareCallCount == (trigger == .backgroundRefresh ? 1 : 0))
        #expect(try await repo.assessDay1WindRH(context.snapshot, at: try #require(expires.asUTCDate())) == nil)
        if trigger == .backgroundLocationChange {
            #expect(await spc.syncMapProductsCount() == 0)
        }
    }

    @Test("an overlapping background movement callback delivers the new point without reacquiring Fire")
    func overlappingBackgroundCallbacksDeliverBothAcceptedFirePoints() async throws {
        let container = try fireAssessmentContainer()
        let repo = FireRiskRepo(modelContainer: container)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(squareAt: (-105.50005, 39)), transport: .live, now: Date.init
        )
        let origin = makeContext(latitude: 39.5, longitude: -104.00006)
        let moved = makeContext(latitude: 39.5, longitude: -104.00004, timestamp: 101)
        let location = FakeLocationSession(currentContext: origin, preparedContext: origin)
        let recorder = FireDeliveryRecorder()
        let snapshotGate = AsyncGate()
        let spc = FakeSpcProvider()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader(gate: snapshotGate)
        )
        let notifications = DisabledFireTestNotifications()
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: WatchEngine(rule: WatchRule(), gate: WatchGate(store: InMemoryNotificationStore()),
                                     composer: WatchComposer(), sender: notifications),
            riskChangeEngine: RiskChangeEngine(rule: RiskChangeRule(),
                                               gate: RiskChangeGate(store: InMemoryNotificationStore()),
                                               composer: RiskChangeComposer(), sender: notifications),
            notificationSettingsProvider: notifications,
            acceptedFireObservation: { await location.fireObservation(
                fallback: nil, allowsScheduledReuse: false, requiresAlwaysAuthorization: true
            ) }
        )

        await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            let first = Task { await handler.handleLocationChange() }
            let firstDelivered = await waitUntil { await snapshotGate.isWaiting() }
            #expect(firstDelivered)
            guard firstDelivered else {
                await snapshotGate.open()
                await first.value
                return
            }
            location.latestFireObservation = moved.snapshot
            let overlapping = Task { await handler.handleLocationChange() }
            let submitted = await waitUntil { await coordinator.testWaiterCountForWaiterCharacterization() == 2 }
            #expect(submitted)
            await snapshotGate.open()
            await overlapping.value
            await first.value
        }

        let deliveries = await recorder.assessments
        #expect(deliveries.map(\.observation) == [origin.snapshot, moved.snapshot])
        #expect(deliveries.map(\.result) == [.risk(.critical), .risk(.clear)])
        #expect(await spc.syncMapProductsCount() == 0)
    }

    @Test("cold foreground hydration offers a retained dated revision without NWS or Fire acquisition",
          arguments: [false, true])
    func coldFireHydrationUsesOnlyApplicableStoredEvidence(undated: Bool) async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let url = directory.appendingPathComponent("cold-fire.store")
        func reopen() throws -> ModelContainer {
            try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                               configurations: ModelConfiguration(schema: schema, url: url))
        }
        let now = Date()
        let issued = spcTimestamp(now - 3600)
        let expires = spcTimestamp(now + 3600)
        let restored = makeContext(latitude: 39.5, longitude: -104.5, timestamp: now.timeIntervalSince1970 - 1)
        do {
            let container = try reopen()
            let data = undated ? Data(#"{"type":"FeatureCollection","features":[]}"#.utf8)
                : makeNoAreaData(issue: issued, valid: issued, expire: expires)
            let accepted = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
                data: data, transport: .live, now: Date.init
            )
            if undated {
                let repo = FireRiskRepo(modelContainer: container)
                let assessment = try #require(await repo.assessDay1WindRH(
                    restored.snapshot, at: .now, acceptingRevision: accepted.acceptingRevision
                ))
                let store = HomeProjectionStore(modelContainer: container)
                let acknowledgement = try await store.commitFire(.init(
                    assessment: assessment, acceptingRevision: accepted.acceptingRevision,
                    observationAuthority: nil, observationExpiresAt: now + 300
                ))
                #expect(acknowledgement?.risk == .clear)
            }
        }
        let didHydrate = AsyncStream<Void>.makeStream()
        let location = LocationSession(
            locationClient: .init(snapshot: { restored.snapshot }, updates: {
                didHydrate.continuation.yield(())
                didHydrate.continuation.finish()
                return AsyncStream { $0.finish() }
            }),
            locationManager: LocationManager(manager: PresenceAuthorization(), onUpdate: { _ in .accepted }),
            locationContextResolver: PresenceContextResolver(context: restored, offline: true),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(), presenceNow: { now }
        )
        var hydration = didHydrate.stream.makeAsyncIterator()
        _ = await hydration.next()
        #expect(location.currentContext == nil)
        #expect(location.foregroundFireObservation(in: .background, at: now) == nil)
        let observation = try #require(location.foregroundFireObservation(in: .active, at: now))
        #expect(observation.hasSameObservation(as: restored.snapshot))
        #expect(observation.placemarkSummary == nil)

        let container = try reopen()
        if undated {
            let read = ModelContext(container)
            let projection = try #require(try read.fetch(FetchDescriptor<HomeFireProjection>()).first?.record)
            let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: read)
            #expect(projection.applies(to: restored.snapshot, source: source, at: .now))
            #expect(!projection.applies(to: restored.snapshot, source: source, at: .now, processID: UUID()))
        }
        let spc = FakeSpcProvider()
        let recorder = FireDeliveryRecorder()
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: FireRiskRepo(modelContainer: container), location: location, spc: spc,
            snapshotStore: FailingHomeSnapshotReader()
        )
        try await HomeFireAssessmentDelivery.$observer.withValue({ await recorder.record($0) }) {
            _ = try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: observation))
        }
        #expect(await recorder.assessments.map(\.result) == (undated ? [] : [.risk(.clear)]))
        #expect(await spc.syncMapProductsCount() == 0)
    }

    @Test("Fire selection honors scheduled reuse, authorization and newer ineligible evidence")
    func fireObservationUsesRealLocationAuthority() async {
        let clock = PresenceScenario()
        let fallback = makeContext(timestamp: clock.now.timeIntervalSince1970 - 600)
        var latest: LocationSnapshot? = fallback.snapshot
        let location = LocationSession(
            locationClient: .init(snapshot: { await MainActor.run { latest } }, updates: { AsyncStream { $0.finish() } }),
            locationManager: LocationManager(manager: ManualPresenceAuthorization(), onUpdate: { _ in .accepted }),
            locationContextResolver: PresenceContextResolver(context: fallback, offline: true),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(), presenceNow: { clock.now }
        )
        func observation(scheduled: Bool, always: Bool = false) async -> LocationSnapshot? {
            await location.fireObservation(fallback: fallback.snapshot, allowsScheduledReuse: scheduled,
                                           requiresAlwaysAuthorization: always)
        }
        location.currentSnapshot = fallback.snapshot
        #expect(location.acceptedCurrentPoint(at: clock.now) == nil)
        #expect(location.acceptedLocationForPresentation?.hasSameObservation(as: fallback.snapshot) == true)
        #expect(await observation(scheduled: false) == nil)
        #expect(await observation(scheduled: true) == fallback.snapshot)
        #expect(await observation(scheduled: true, always: true) == nil)
        location.authorizationStatus = .authorizedAlways
        #expect(await observation(scheduled: true, always: true) == fallback.snapshot)
        clock.now = fallback.snapshot.timestamp + BackgroundLocationContextReusePolicy.maximumReuseAge
        #expect(await observation(scheduled: true) == fallback.snapshot)
        clock.now += 1
        #expect(await observation(scheduled: true) == nil)

        clock.now = fallback.snapshot.timestamp + 600
        var invalid = makeContext(latitude: 39.8, timestamp: clock.now.timeIntervalSince1970).snapshot
        invalid.h3Cell = nil
        latest = invalid
        #expect(await observation(scheduled: true) == nil)
        latest = fallback.snapshot
        location.accuracyAuthorization = .reducedAccuracy
        #expect(await observation(scheduled: true) == nil)
        #expect(location.acceptedLocationForPresentation == nil)
        location.accuracyAuthorization = .fullAccuracy
        location.authorizationStatus = .denied
        #expect(await observation(scheduled: true) == nil)
    }

    @Test("Fire-only commits publish one point and source to both readers, even with late writes",
          arguments: [false, true])
    func fireOnlyPublicationPreservesRegionalEvidence(hasRegional: Bool) async throws {
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = WeatherAwarenessSnapshotStore(directoryURL: directory)
        let widgetFile = WidgetSnapshotStore(directoryURL: directory)
        let widget = WidgetSnapshotRefreshCoordinator(store: widgetFile, reloadTimeline: { _ in })
        let store = HomeProjectionStore(modelContainer: container)
        let retention = HomeProjectionRetentionCoordinator.forStore(container)
        defer { retention.setActiveProjectionKey(nil) }
        let now = Date()
        let acceptedAt = now - 30
        let issue = spcTimestamp(now - 3600)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(issue: issue, valid: issue, expire: spcTimestamp(now + 3600)),
            transport: .live, now: { acceptedAt }
        )
        let first = makeContext(latitude: 39.51, longitude: -104.9999, timestamp: now.timeIntervalSince1970 - 10)
        let second = makeContext(latitude: 39.51, longitude: -105.0001, timestamp: now.timeIntervalSince1970 - 5)
        let warning = AlertDTO(
            id: "retained-warning", messageId: nil, title: "Tornado Warning", headline: "Tornado Warning",
            issued: now - 120, expires: now + 4000, ends: now + 4000, messageType: "Alert", sender: nil,
            severity: "Severe", urgency: "Immediate", certainty: "Observed", description: "",
            instruction: nil, response: nil, areaSummary: "", tornadoDetection: nil,
            tornadoDamageThreat: nil, maxWindGust: nil, maxHailSize: nil, windThreat: nil,
            hailThreat: nil, thunderstormDamageThreat: nil, flashFloodDetection: nil, flashFloodDamageThreat: nil
        )
        let regional: HomeProjectionRecord?
        if hasRegional {
            regional = try await store.commitCore(
                .init(
                    slowProducts: (.slight, .allClear, nil),
                    convectiveSource: .forecast(issued: now - 120, valid: now - 120, expires: now + 7200),
                    hotAlerts: ([warning], [])
                ), for: first, loadedAt: now - 60
            ).record
        } else {
            regional = nil
        }
        await store.configureAwarenessSnapshots(file)

        let repo = FireRiskRepo(modelContainer: container)
        func commit(_ context: LocationContext) async throws -> HomeFireProjectionCommit {
            .init(assessment: try #require(await repo.assessDay1WindRH(context.snapshot, at: now)),
                  acceptingRevision: nil, observationAuthority: nil, observationExpiresAt: now + 300)
        }

        let older = try await commit(first)
        let newer = try await commit(second)
        let gate = AsyncGate()
        await store.setAwarenessPublicationCheckpointForTesting { _ in await gate.wait() }
        let delayed = Task { try await store.commitFire(older, now: { now }) }
        let suspended = await waitUntil { await gate.isWaiting() }
        guard suspended else {
            await gate.open()
            _ = try await delayed.value
            Issue.record("Expected the older awareness publication to suspend")
            return
        }
        let lateWidget = await store.widgetPublicationAfterFireCommit()
        await store.setAwarenessPublicationCheckpointForTesting(nil)
        let winnerResult = await Task { try await store.commitFire(newer, now: { now }) }.result
        let winningWidget = await store.widgetPublicationAfterFireCommit()
        await gate.open()
        _ = try await delayed.value
        let winner = try winnerResult.get()

        let currentWidget = try #require(winningWidget)
        let oldWidget = try #require(lateWidget)
        try widget.refresh(scope: .riskOrLocationProjection, input: .init(publication: currentWidget, generatedAt: now))
        try widget.refresh(scope: .riskOrLocationProjection, input: .init(publication: oldWidget, generatedAt: now + 1))
        guard case .snapshot(let saved) = widgetFile.load() else {
            Issue.record("Expected a cold widget snapshot")
            return
        }
        let source = try #require(saved.fireSource)
        let cold = await file.read(now: now + 1)
        guard case .assessment(let assessment) = cold else {
            Issue.record("Expected a cold awareness assessment")
            return
        }
        let acceptedSource = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        #expect(HomeVisibleRevision.Fire.current(winner, point: second.snapshot, source: acceptedSource, at: now)
            == .point(winner))
        #expect(oldWidget.fire?.risk == .critical)
        #expect(winner?.risk == .clear)
        #expect(winner?.observation.hasSameObservation(as: second.snapshot) == true)
        #expect(saved.fireRisk?.severity == 0)
        #expect(saved.scopedFireRisk?.label.contains("saved Fire location") == true)
        #expect(WeatherAwarenessResponseFormatter.make(from: cold).contains("Fire Risk for a saved Fire location"))
        #expect(saved.selectedAlert?.title == (hasRegional ? warning.title : nil))
        #expect(assessment.events.map(\.id) == (hasRegional ? [warning.id] : []))
        #expect(!assessment.hasCurrentQuietAlerts)
        #expect(assessment.risks.fire == winner?.risk)
        #expect(assessment.fireSource == source)
        #expect(source.revision == winner?.revision)
        #expect(source.observedAt == second.snapshot.timestamp)
        #expect(source.acceptedAt == acceptedAt)
        #expect(source.locationSummary == nil)
        #expect(saved.freshness.timestamp == regional?.lastSlowProductsLoadAt)
        #expect(assessment.risks.assessedAt == regional?.lastSlowProductsLoadAt)
        #expect(assessment.risks.convectiveSourceToken == regional?.convectiveSourceToken)
        #expect(saved.alertFreshness?.timestamp == regional?.lastHotAlertsLoadAt)
        #expect(assessment.alertsAssessedAt == regional?.lastHotAlertsLoadAt)

        let unresolved = makeContext(h3Cell: 654_321, timestamp: now.timeIntervalSince1970)
        retention.setActiveProjectionKey(HomeProjection.projectionKey(for: unresolved))
        await store.publishAcceptedAwareness()
        #expect(await file.read(now: now + 1) == cold)

        let timeline = WidgetCombinedTimeline.states(for: saved, now: now)
        let atExpiry = try #require(timeline.first { $0.date == source.expiresAt })
        #expect(atExpiry.snapshot.fireRisk == nil)
        #expect(atExpiry.snapshot.selectedAlert?.title == (hasRegional ? warning.title : nil))
        guard case .assessment(let expired) = await file.read(now: source.expiresAt) else {
            Issue.record("Expected saved awareness after Fire expires")
            return
        }
        #expect(expired.risks.fire == nil)
        #expect(expired.fireSource == nil)
    }

    @Test("Replacing the Fire source retires both saved publications even when the new point save fails",
          arguments: [false, true])
    func fireSourceReplacementRetiresDownstreamEvidence(hasRegional: Bool) async throws {
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        let awareness = WeatherAwarenessSnapshotStore(directoryURL: directory)
        let widgetFile = WidgetSnapshotStore(directoryURL: directory)
        let widget = WidgetSnapshotRefreshCoordinator(store: widgetFile, reloadTimeline: { _ in })
        let store = HomeProjectionStore(modelContainer: container)
        let repo = FireRiskRepo(modelContainer: container)
        let now = Date()
        let context = makeContext(latitude: 39.51, longitude: -104.99, timestamp: now.timeIntervalSince1970 - 20)
        let issued = spcTimestamp(now - 3600)
        let initialProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: FireMockClient(fireData: makeFireData(issue: issued, valid: issued, expire: spcTimestamp(now + 3600))),
            feedStateStore: feed
        )
        try #require(await initialProvider.syncMapProductsOutcome(now: { now - 10 }).fire == .accepted)
        let initialFeed = try #require(await feed.record(for: "spc.map.fire"))
        let map = MapFeatureModel(nowProvider: { now })
        let warnings = StubArcusAlertQuerying(activeWarnings: .success([]))
        let mesos = StubHomeMesoQuery()
        await map.reload(using: initialProvider, mesoSource: mesos, warningSource: warnings, selectedLayer: .fire)
        let initialScene = map.activeScene
        #expect(initialScene.legendState.fireItems.map(\.riskLevel) == [8])
        #expect(initialScene.canvasState.overlays.isEmpty == false)
        let warning = AlertDTO(
            id: "retained-warning", messageId: nil, title: "Tornado Warning", headline: "Tornado Warning",
            issued: now - 120, expires: now + 3600, ends: now + 3600, messageType: "Alert", sender: nil,
            severity: "Severe", urgency: "Immediate", certainty: "Observed", description: "",
            instruction: nil, response: nil, areaSummary: "", tornadoDetection: nil,
            tornadoDamageThreat: nil, maxWindGust: nil, maxHailSize: nil, windThreat: nil,
            hailThreat: nil, thunderstormDamageThreat: nil, flashFloodDetection: nil, flashFloodDamageThreat: nil
        )
        let regional = if hasRegional {
            try await store.commitCore(.init(
                slowProducts: (.enhanced, .allClear, nil),
                convectiveSource: .forecast(issued: now - 120, valid: now - 120, expires: now + 3600),
                hotAlerts: ([warning], [])
            ), for: context, loadedAt: now - 60).record as HomeProjectionRecord?
        } else {
            nil as HomeProjectionRecord?
        }
        await store.configureAwarenessSnapshots(awareness)

        let first = try #require(await repo.assessDay1WindRH(context.snapshot, at: now))
        let commit = HomeFireProjectionCommit(
            assessment: first, acceptingRevision: nil, observationAuthority: nil, observationExpiresAt: now + 300
        )
        let committed = try #require(await store.commitFire(commit, now: { now }))
        let widgetA = try #require(await store.latestWidgetPublication())
        try widget.refresh(scope: .fireProjection, input: .init(publication: widgetA, generatedAt: now))
        let before = await awareness.read(now: now)
        guard case .assessment(let firstAwareness) = before else {
            Issue.record("Expected Fire revision A in cold awareness")
            return
        }
        #expect(firstAwareness.risks.fire == .critical)
        #expect(widgetA.fire?.source.revision == committed.revision)
        guard case .snapshot(let firstWidget) = widgetFile.load() else {
            Issue.record("Expected Fire revision A in cold widget data")
            return
        }
        #expect(firstWidget.fireRisk?.severity == 8)

        func provider(data: Data, failure: SpcMapBatchPersistenceFailureInjection = .none) -> SpcProvider {
            makeSpcProviderForMapSyncTests(
                container: container, client: FireMockClient(fireData: data),
                persistenceFailureInjection: failure, feedStateStore: feed,
                onFireRevisionReplaced: {
                    let latest = try? await store.latestWidgetPublication()
                    #expect(latest?.fire == nil)
                    #expect(latest?.projection == regional)
                    await store.publishFireSourceReplacement(widgetRefresher: widget)
                }
            )
        }

        let rejected = await provider(data: Data()).syncMapProductsOutcome(now: { now - 3 })
        #expect(rejected.fire == .rejected)
        let replacement = spcTimestamp(now - 1800)
        let replacementData = makeNoAreaData(issue: replacement, valid: replacement, expire: spcTimestamp(now + 7200))
        let failed = await provider(data: replacementData, failure: .afterFireMutation).syncMapProductsOutcome(now: { now - 2 })
        #expect(failed.fire == .failed)
        #expect(try await feed.record(for: "spc.map.fire")?.generation == initialFeed.generation)
        #expect(try await initialProvider.getFireRisk().map(\.riskLevel) == [8])
        #expect(map.activeScene.canvasState.overlayRevision == initialScene.canvasState.overlayRevision)
        #expect(await awareness.read(now: now) == before)
        #expect(try await store.latestWidgetPublication() == widgetA)
        #expect(widgetFile.load() == .snapshot(firstWidget))

        let gate = AsyncGate()
        await store.setAwarenessPublicationCheckpointForTesting { _ in await gate.wait() }
        let delayed = Task { try await store.commitFire(commit, now: { now }) }
        let suspended = await waitUntil { await gate.isWaiting() }
        let lateWidget = await store.widgetPublicationAfterFireCommit()
        await store.setAwarenessPublicationCheckpointForTesting(nil)
        guard suspended else {
            await gate.open()
            _ = try await delayed.value
            Issue.record("Expected revision A's awareness write to suspend")
            return
        }

        let replacementProvider = provider(data: replacementData)
        let accepted = await replacementProvider.syncMapProductsOutcome(now: { now - 1 })
        await gate.open()
        _ = try await delayed.value
        #expect(accepted.fire == .accepted)
        let updatedFeed = try #require(await feed.record(for: "spc.map.fire"))
        #expect(updatedFeed.generation == initialFeed.generation + 1)
        try #require(map.invalidateAcceptedInputs(for: .init(feedID: updatedFeed.feedID, generation: updatedFeed.generation)))
        await map.reloadAcceptedInputs(
            using: replacementProvider, mesoSource: mesos, warningSource: warnings, selectedLayer: .fire
        )
        #expect(map.activeScene.legendState.fireItems.isEmpty)
        #expect(map.activeScene.canvasState.overlays.isEmpty)

        let second = try #require(await repo.assessDay1WindRH(context.snapshot, at: now + 1))
        #expect(first.revision != second.revision)
        let failedCommit = HomeFireProjectionCommit(
            assessment: second, acceptingRevision: nil, observationAuthority: nil, observationExpiresAt: now + 300
        )
        await store.failNextSaveForTesting()
        await #expect(throws: (any Error).self) {
            try await store.commitFire(failedCommit, now: { now + 1 })
        }
        #expect(try await store.currentFireProjection(for: context.snapshot) == nil)
        let late = try #require(lateWidget)
        #expect(late.fire?.source.revision == first.revision)
        try widget.refresh(scope: .fireProjection, input: .init(publication: late, generatedAt: now + 1))

        guard case .snapshot(let cleared) = widgetFile.load() else {
            Issue.record("Expected a replacement widget publication")
            return
        }
        #expect(cleared.fireRisk == nil)
        #expect(cleared.fireSource == nil)
        #expect(cleared.locationSummary == firstWidget.locationSummary)
        #expect(cleared.stormRisk == firstWidget.stormRisk)
        #expect(cleared.severeRisk == firstWidget.severeRisk)
        #expect(cleared.freshness == firstWidget.freshness)
        #expect(cleared.alertFreshness == firstWidget.alertFreshness)
        #expect(cleared.activeAlerts == firstWidget.activeAlerts)
        #expect(await awareness.read(now: now + 1) == .select(
            .init(regional: regional, fire: nil), now: now + 1
        ))
        let retry = try #require(await store.commitFire(failedCommit, now: { now + 1 }))
        #expect(retry.risk == .clear)
        #expect(retry.revision == second.revision)
        #expect(try await store.latestWidgetPublication()?.fire?.source.revision == second.revision)
        #expect(try await feed.record(for: "spc.map.fire") == updatedFeed)
    }

    private func fireAssessmentContainer() throws -> ModelContainer {
        try TestStore.container(
            for: [HomeProjection.self, ConvectiveOutlook.self, MD.self, Watch.self,
                  StormRisk.self, SevereRisk.self, FireRisk.self, SPCAcceptedDay1Convective.self,
                  SPCAcceptedFire.self, HomeFireProjection.self]
        )
    }

    enum FireCommitInterruption: CaseIterable {
        case sameKeyMove, returnToOrigin, replacement, expiry, observationExpiry, cancellation
    }

    private struct FireFixtureGeocoder: LocationGeocoding {
        func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String { "Denver, CO" }
    }

    @Test("Same-cell Fire handoff through production ingestion", arguments: [false, true])
    func sameCellFireHandoff(crossesBoundary: Bool) async throws {
        let container = try fireAssessmentContainer()
        let store = HomeProjectionStore(modelContainer: container)
        let now = Date()
        let issued = spcTimestamp(now - 3600)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeFireData(issue: issued, valid: issued, expire: spcTimestamp(now + 3600)),
            transport: .live, now: { now }
        )
        let a = CLLocationCoordinate2D(latitude: 39.51, longitude: -104.9999)
        let b = CLLocationCoordinate2D(latitude: 39.51, longitude: crossesBoundary ? -105.0001 : -104.9998)
        let cell = try SwiftyH3Hasher().h3Cell(for: a)
        let nextCell = try SwiftyH3Hasher().h3Cell(for: b)
        try #require(cell == nextCell)
        let first = makeContext(latitude: a.latitude, longitude: a.longitude, h3Cell: cell,
                                timestamp: now.timeIntervalSince1970 - 2)
        let next = makeContext(latitude: b.latitude, longitude: b.longitude, h3Cell: nextCell,
                               timestamp: now.timeIntervalSince1970 - 1)
        let location = FakeLocationSession(currentContext: first, preparedContext: nil)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: FireRiskRepo(modelContainer: container), location: location,
            spc: FakeSpcProvider(), snapshotStore: FailingHomeSnapshotReader()
        )
        _ = try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: first.snapshot))
        let original = try #require(await store.currentFireProjection(for: first.snapshot))
        #expect(original.risk == .critical)

        location.latestFireObservation = next.snapshot
        let gate = AsyncGate()
        let replacement = Task {
            try await HomeFireAssessmentDelivery.$observer.withValue({ _ in await gate.wait() }) {
                try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: next.snapshot))
            }
        }
        let suspended = await waitUntil { await gate.isWaiting() }
        let source = try? SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        func present(at time: Date, cutoff: Date, completed: HomeVisibleRevision.Fire.Reassessment? = nil) -> HomeVisibleRevision.Fire {
            .current(original, point: next.snapshot, source: source, at: time,
                     historicalCutoff: cutoff, completed: completed)
        }
        let between = present(at: now, cutoff: first.snapshot.timestamp)
        await gate.open()
        _ = try await replacement.value
        try #require(suspended)
        #expect(between == .historical(original))
        let presentation = HomeView.presentationSnapshot(
            now: now, visibleRevision: nil, startupProjection: nil, currentContext: nil,
            pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: next.snapshot, fire: between
        )
        #expect(presentation.hasCachedContent && presentation.previousFireRisk == .critical)
        #expect(presentation.fireRisk == nil)
        #expect(present(at: now, cutoff: next.snapshot.timestamp) == .point(nil))
        let expiry = first.snapshot.timestamp + LocationSession.foregroundMaximumAcceptedLocationAge
        #expect(present(at: expiry, cutoff: first.snapshot.timestamp) == .point(nil))
        #expect(present(at: now, cutoff: first.snapshot.timestamp,
                        completed: .init(observation: next.snapshot, projection: nil)) == .terminalUnavailable)
        let updated = try #require(await store.currentFireProjection(for: next.snapshot))
        #expect(present(at: .now, cutoff: first.snapshot.timestamp,
                        completed: .init(observation: next.snapshot, projection: updated)) == .point(updated))
        #expect(updated.observation.hasSameObservation(as: next.snapshot))
        #expect(updated.risk == (crossesBoundary ? .clear : .critical))

        if crossesBoundary {
            // Model B's committed unknown coverage while the query still returns A.
            let unknown = HomeFireProjectionRecord(observation: updated.observation, revision: updated.revision,
                                                   risk: nil, acceptingProcess: updated.acceptingProcess)
            let completion = HomeVisibleRevision.Fire.Reassessment(observation: next.snapshot, projection: unknown)
            #expect(present(at: now, cutoff: first.snapshot.timestamp, completed: completion) == .point(unknown))

            let c = CLLocationCoordinate2D(latitude: a.latitude, longitude: -104.9997)
            let thirdCell = try SwiftyH3Hasher().h3Cell(for: c)
            try #require(thirdCell == cell)
            let third = makeContext(latitude: c.latitude, longitude: c.longitude, h3Cell: thirdCell,
                                    timestamp: now.timeIntervalSince1970)
            #expect(HomeVisibleRevision.Fire.current(
                original, point: third.snapshot, source: source, at: now,
                historicalCutoff: first.snapshot.timestamp, completed: completion
            ) == .point(nil))
        }
    }

    @Test("Fire rejects supersession between spatial assessment and durable save",
          arguments: FireCommitInterruption.allCases)
    func fireProjectionCommitFences(interruption: FireCommitInterruption) async throws {
        let container = try fireAssessmentContainer()
        let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
        let fire = FireRiskRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let provider = LocationProvider(geocoder: FireFixtureGeocoder())
        let now = Date()
        let issue = spcTimestamp(now - 3600)
        let sourceExpiry = spcTimestamp(now + 3600)
        _ = try await maps.commitAcceptedFireBatch(
            data: makeFireData(issue: issue, valid: issue, expire: sourceExpiry),
            transport: .live, now: { now - 10 }
        )
        // Points lie on opposite sides of the fixture's west edge and within one real H3 cell.
        let a = CLLocationCoordinate2D(latitude: 39.51, longitude: -104.9999)
        let b = CLLocationCoordinate2D(latitude: 39.51, longitude: -105.0001)
        func accept(_ point: CLLocationCoordinate2D, at time: Date) async throws -> LocationSnapshot {
            let result = await provider.send(update: .init(
                coordinates: point, timestamp: time, accuracy: 25, forceAcceptance: true
            ))
            try #require(result == .accepted)
            return try #require(await provider.snapshot())
        }
        func assess(_ point: LocationSnapshot) async throws -> FirePointAssessment {
            try #require(await fire.assessDay1WindRH(point, at: now))
        }
        func commit(_ assessment: FirePointAssessment) -> HomeFireProjectionCommit {
            .init(assessment: assessment, acceptingRevision: nil, observationAuthority: provider.observationAuthority,
                  observationExpiresAt: interruption == .observationExpiry ? now : now + 7200)
        }
        func saveWinner(_ assessment: FirePointAssessment) async throws -> HomeFireProjectionRecord {
            let acknowledgement = try await store.commitFire(commit(assessment), now: { now })
            return try #require(acknowledgement)
        }

        let first = try await accept(a, at: now - 3)
        let candidate = try await assess(first)
        #expect(candidate.result == .risk(.critical))
        let staged = commit(candidate)
        let release = AsyncGate()
        let saveTime = interruption == .expiry ? now + 3600 : now
        let delayed = Task {
            try await HomeFireAssessmentDelivery.$observer.withValue({ _ in await release.wait() }) {
                try await store.commitFire(staged, now: { saveTime })
            }
        }
        var winner: HomeFireProjectionRecord?
        do {
            try #require(await waitUntil { await release.isWaiting() })
            switch interruption {
            case .sameKeyMove, .returnToOrigin:
                let moved = try await accept(b, at: now - 2)
                try #require(moved.h3Cell == first.h3Cell)
                let movedAssessment = try await assess(moved)
                #expect(movedAssessment.result == .risk(.clear))
                winner = try await saveWinner(movedAssessment)
                if interruption == .returnToOrigin {
                    let returned = try await accept(a, at: now - 1)
                    let newAssessment = try await assess(returned)
                    winner = try await saveWinner(newAssessment)
                }
            case .replacement:
                _ = try await maps.commitAcceptedFireBatch(
                    data: makeNoAreaData(issue: issue, valid: issue, expire: sourceExpiry),
                    transport: .live, now: { now - 1 }
                )
                let replacement = try await assess(first)
                #expect(replacement.revision != candidate.revision)
                winner = try await saveWinner(replacement)
            case .expiry, .observationExpiry:
                break
            case .cancellation:
                delayed.cancel()
            }
        } catch {
            await release.open()
            _ = try? await delayed.value
            throw error
        }
        await release.open()
        if interruption == .cancellation {
            await #expect(throws: CancellationError.self) { _ = try await delayed.value }
        } else {
            #expect(try await delayed.value == nil)
        }
        let persisted = try ModelContext(container).fetch(FetchDescriptor<HomeFireProjection>()).map(\.record)
        #expect(persisted == winner.map { [$0] } ?? [])
    }

    @Test("Today retains applicable Fire during a stationary handoff and retires superseded proof")
    func todayFireAssessmentHandoff() async throws {
        let container = try fireAssessmentContainer()
        let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let provider = LocationProvider(geocoder: FireFixtureGeocoder())
        let spc = FakeSpcProvider()
        let now = Date()
        let issue = spcTimestamp(now - 3600)
        let expiry = spcTimestamp(now + 3600)
        // The points are on opposite sides of the polygon's west edge in one H3 cell.
        let inside = CLLocationCoordinate2D(latitude: 39.51, longitude: -104.9999)
        let outside = CLLocationCoordinate2D(latitude: 39.51, longitude: -105.0001)
        let cell = try SwiftyH3Hasher().h3Cell(for: .init(latitude: inside.latitude, longitude: inside.longitude))
        let outsideCell = try SwiftyH3Hasher().h3Cell(for: .init(latitude: outside.latitude, longitude: outside.longitude))
        try #require(cell == outsideCell)
        let context = makeContext(latitude: inside.latitude, longitude: inside.longitude, h3Cell: cell,
                                  timestamp: (now - 10).timeIntervalSince1970)
        let clock = PresenceScenario()
        clock.now = now
        let authorization = PresenceAuthorization()
        let manager = LocationManager(manager: authorization, onUpdate: { _ in .accepted })
        let session = LocationSession(
            locationClient: makeLocationClient(provider: provider),
            locationManager: manager,
            locationContextResolver: PresenceContextResolver(context: context, offline: true),
            locationUploadCoordinator: NoOpLocationUploadCoordinator(),
            presenceNow: { clock.now }
        )
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: FireRiskRepo(modelContainer: container), location: session, spc: spc,
            snapshotStore: FailingHomeSnapshotReader(), projectionStore: store
        )
        let regional = try await store.commitCore(
            .init(weather: .some(sampleWeather()), slowProducts: (.allClear, .allClear, nil), hotAlerts: ([], [])),
            for: context, loadedAt: now - 20
        ).record
        let visible = HomeVisibleRevision.derive(previous: nil, observed: regional, projectionKey: regional.projectionKey)
        let pipeline = HomeRefreshPipeline()
        let resolution = SummaryResolutionState(resolvingSections: [.fireRisk])

        func expectToday(
            _ risk: FireRiskLevel?, hero: SummaryAwarenessSource, at time: Date = .now, isResolving: Bool = true
        ) throws {
            let read = ModelContext(container)
            let committed = try read.fetch(FetchDescriptor<HomeFireProjection>()).first?.record
            let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: read)
            let point = session.acceptedCurrentPoint(at: time)
            let presentation = HomeView.presentationSnapshot(
                now: time, visibleRevision: visible, startupProjection: regional, currentContext: context,
                pipeline: pipeline, isUITestStaticMode: false, acceptedLocation: session.acceptedLocationForPresentation,
                fire: .current(committed, point: point, source: source, at: time,
                               stationarySince: session.stationaryEvidenceStart(for: point))
            )
            let panel = PrimaryAwarenessPanel(
                stormRisk: presentation.stormRisk, severeRisk: presentation.severeRisk, fireRisk: presentation.fireRisk,
                alerts: presentation.alerts, todayContentState: .quietRefreshing, resolutionState: resolution,
                showsOfflineToken: false, onOpenMapLayer: { _ in }, onOpenAlerts: {}
            )
            let primary = SummaryAwarenessPrimaryState.resolve(
                stormRisk: presentation.stormRisk, severeRisk: presentation.severeRisk, fireRisk: presentation.fireRisk,
                alerts: presentation.alerts, todayContentState: .quietRefreshing, isStormRiskResolving: false,
                isSevereRiskResolving: false, isFireRiskResolving: isResolving, isOffline: false
            )
            #expect(presentation.fireRisk == risk)
            let cardValue = risk == .clear ? "None" : risk?.status ?? "Unavailable"
            #expect(panel.fireValue == cardValue)
            #expect(primary.source == hero)
            let location = try #require(session.acceptedLocationForPresentation)
            #expect(presentation.locationSnapshot?.hasSameObservation(as: location) == true)
            #expect(presentation.stormRisk == .allClear)
            #expect(presentation.severeRisk == .allClear)
            #expect(presentation.weather == regional.weather)
            #expect(presentation.alerts == regional.activeAlerts)
        }

        func accept(_ coordinates: CLLocationCoordinate2D, at time: Date, accuracy: Double = 25) async throws {
            let result = await provider.send(update: .init(
                coordinates: coordinates, timestamp: time, accuracy: accuracy, forceAcceptance: true
            ))
            try #require(result == .accepted)
            try #require(await waitUntil { session.currentSnapshot?.timestamp == time })
        }

        func reassess(commits: Bool = true, whilePending inspect: () throws -> Void) async throws {
            let point = try #require(session.acceptedCurrentPoint(at: .now))
            let gate = AsyncGate()
            let run = Task {
                try await HomeFireAssessmentDelivery.$observer.withValue({ _ in await gate.wait() }) {
                    try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: point))
                }
            }
            do {
                try #require(await waitUntil { await gate.isWaiting() })
                try inspect()
            } catch {
                await gate.open()
                _ = try? await run.value
                throw error
            }
            await gate.open()
            _ = try await run.value
            let committed = try await store.currentFireProjection(for: point)
            #expect((committed?.observation.hasSameObservation(as: point) == true) == commits)
        }

        try await accept(inside, at: now - 10)
        let originalPoint = try #require(session.acceptedCurrentPoint(at: .now))
        try expectToday(nil, hero: .loading)
        _ = try await maps.commitAcceptedFireBatch(
            data: makeFireData(issue: issue, valid: issue, expire: expiry), transport: .live, now: { now }
        )
        try await reassess { try expectToday(nil, hero: .loading) }
        try expectToday(.critical, hero: .fireRisk)

        try await accept(inside, at: now - 9, accuracy: 12)
        await #expect(throws: SpcFireSourceRejection.self) {
            _ = try await maps.commitAcceptedFireBatch(data: Data(), transport: .cacheFallback, now: { now })
        }
        await store.failNextSaveForTesting()
        try await reassess(commits: false) {
            try expectToday(.critical, hero: .fireRisk)
            let deadline = originalPoint.timestamp + LocationSession.foregroundMaximumAcceptedLocationAge
            try expectToday(nil, hero: .loading, at: deadline)
        }
        try expectToday(.critical, hero: .fireRisk)
        try await reassess { try expectToday(.critical, hero: .fireRisk) }

        try await accept(outside, at: now - 8)
        try expectToday(nil, hero: .loading)
        try await accept(inside, at: now - 7)
        try await reassess { try expectToday(nil, hero: .loading) }
        try await accept(outside, at: now - 6)
        try await reassess { try expectToday(nil, hero: .loading) }
        try expectToday(.clear, hero: .synthesizedQuietState) // The eligible coverage proves a clear result outside the polygon.

        _ = try await maps.commitAcceptedFireBatch(
            data: makeNoAreaData(issue: issue, valid: issue, expire: expiry), transport: .live, now: { now }
        )
        try await reassess { try expectToday(nil, hero: .loading) }
        try expectToday(.clear, hero: .synthesizedQuietState)
        try await accept(outside, at: now - 4)
        try await reassess { try expectToday(.clear, hero: .synthesizedQuietState) }
        try expectToday(.clear, hero: .synthesizedQuietState)

        _ = try await maps.commitAcceptedFireBatch(
            data: makeFireData(issue: issue, valid: issue, expire: expiry, squareAt: (-105.5, 39)),
            transport: .live, now: { now }
        )
        try await reassess { try expectToday(nil, hero: .loading) }
        try expectToday(.critical, hero: .fireRisk)

        clock.now = now - 3
        authorization.simulatedStatus = .denied
        manager.locationManagerDidChangeAuthorization(authorization)
        try #require(await waitUntil { session.authorizationStatus == .denied })
        #expect(session.acceptedCurrentPoint(at: .now) == nil)
        clock.now = now - 2
        authorization.simulatedStatus = .authorizedWhenInUse
        manager.locationManagerDidChangeAuthorization(authorization)
        try #require(await waitUntil { session.authorizationStatus == .authorizedWhenInUse })
        try await accept(outside, at: now - 1)
        try await reassess { try expectToday(nil, hero: .loading) }
        try expectToday(.critical, hero: .fireRisk)
        try expectToday(nil, hero: .unavailable, at: now + 300, isResolving: false)
        #expect(await spc.syncMapProductsCount() == 0)
    }

    @Test("Today hydrates the acknowledged Fire slice independently of weather and Day 1")
    func fireOnlyProjectionHydratesAndPreservesOtherDomains() async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fire-projection.store")
        let now = Date()
        let hasher = SwiftyH3Hasher()
        let context = makeContext(
            latitude: 39.5, longitude: -104.5,
            h3Cell: try hasher.h3Cell(for: .init(latitude: 39.5, longitude: -104.5)),
            timestamp: now.timeIntervalSince1970 - 3
        )
        let crossed = makeContext(
            latitude: 39.55, longitude: -104.5,
            h3Cell: try hasher.h3Cell(for: .init(latitude: 39.55, longitude: -104.5)),
            timestamp: now.timeIntervalSince1970 - 2
        )
        try #require(crossed.h3Cell != context.h3Cell)
        let stable: HomeProjectionRecord
        do {
            let schema = Schema(versionedSchema: SkyAwarePersistenceSchemaV9.self)
            let legacy = try ModelContainer(for: schema, configurations: .init(schema: schema, url: url))
            stable = try await HomeProjectionStore(modelContainer: legacy).commitCore(
                .init(weather: .some(sampleWeather()), slowProducts: (.allClear, .allClear, nil),
                      hotAlerts: ([], [])),
                for: context, loadedAt: now - 20
            ).record
        }
        func reopen() throws -> ModelContainer {
            let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
            return try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                                      configurations: .init(schema: schema, url: url))
        }
        func reduce(_ container: ModelContainer, at point: LocationSnapshot, time: Date) throws -> HomeVisibleRevision.Fire {
            let read = ModelContext(container)
            let projection = try read.fetch(FetchDescriptor<HomeFireProjection>()).first?.record
            let source = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: read)
            return .current(projection, point: point, source: source, at: time)
        }
        let visible = HomeVisibleRevision.derive(
            previous: nil, observed: stable, projectionKey: stable.projectionKey
        )
        func present(
            _ fire: HomeVisibleRevision.Fire, with context: LocationContext?, point: LocationSnapshot
        ) -> HomeView.HomePresentationSnapshot {
            HomeView.presentationSnapshot(
                now: .now, visibleRevision: context == nil ? nil : visible, startupProjection: stable,
                currentContext: context, pipeline: HomeRefreshPipeline(), isUITestStaticMode: false,
                acceptedLocation: point, fire: fire
            )
        }
        let issue = spcTimestamp(now - 3600)
        let expires = spcTimestamp(now + 3600)
        var committed: HomeFireProjectionRecord?
        do {
            let container = try reopen()
            let store = HomeProjectionStore(modelContainer: container)
            let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
            let location = FakeLocationSession(currentContext: context, preparedContext: nil)
            let spc = FakeSpcProvider()
            let coordinator = fireAssessmentCoordinator(
                container: container, repo: FireRiskRepo(modelContainer: container), location: location, spc: spc,
                snapshotStore: FailingHomeSnapshotReader()
            )
            #expect(try reduce(container, at: context.snapshot, time: .now) == .point(nil))
            _ = try await maps.commitAcceptedFireBatch(
                data: makeNoAreaData(issue: issue, valid: issue, expire: expires), transport: .live, now: { now }
            )
            _ = try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: context.snapshot))
            let clear = try #require(await store.currentFireProjection(for: context.snapshot))
            #expect(clear.risk == .clear)
            let clearPresentation = try present(
                reduce(container, at: context.snapshot, time: .now), with: context, point: context.snapshot
            )
            #expect(clearPresentation.fireRisk == .clear)
            let coldClear = try present(
                reduce(reopen(), at: context.snapshot, time: .now), with: context, point: context.snapshot
            )
            #expect(coldClear.fireRisk == clearPresentation.fireRisk)

            _ = try await maps.commitAcceptedFireBatch(
                data: makeFireData(issue: issue, valid: issue, expire: expires), transport: .live, now: { now }
            )
            #expect(try reduce(container, at: context.snapshot, time: .now) == .point(nil))
            _ = try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: context.snapshot))
            let critical = try #require(await store.currentFireProjection(for: context.snapshot))
            #expect(critical.risk == .critical)
            let criticalPresentation = try present(
                reduce(container, at: context.snapshot, time: .now), with: context, point: context.snapshot
            )
            #expect(criticalPresentation.fireRisk == .critical)
            #expect(criticalPresentation.stormRisk == clearPresentation.stormRisk)
            #expect(criticalPresentation.severeRisk == clearPresentation.severeRisk)
            #expect(criticalPresentation.weather == clearPresentation.weather)

            location.latestFireObservation = crossed.snapshot
            _ = try await coordinator.enqueueAndWait(.init(trigger: .foregroundFireObservation, fireObservation: crossed.snapshot))
            let moved = try #require(await store.currentFireProjection(for: crossed.snapshot))
            committed = moved
            #expect(moved.risk == critical.risk)
            #expect(moved.observation.hasSameObservation(as: crossed.snapshot))
            #expect(try reduce(container, at: context.snapshot, time: .now) == .point(nil))
            #expect(try reduce(container, at: crossed.snapshot, time: .now) == .point(moved))
            let pendingContext = present(.point(moved), with: context, point: crossed.snapshot)
            #expect(pendingContext.locationSnapshot?.hasSameObservation(as: crossed.snapshot) == true)
            #expect(pendingContext.fireRisk == .critical)
            #expect(pendingContext.weather == nil)
            let expiredFire = try reduce(container, at: crossed.snapshot, time: now + 3600)
            let pendingAfterExpiry = present(expiredFire, with: context, point: crossed.snapshot)
            #expect(pendingAfterExpiry.fireRisk == nil)
            #expect(pendingAfterExpiry.locationSnapshot?.hasSameObservation(as: crossed.snapshot) == true)
            #expect(pendingAfterExpiry.locationDisplayName == pendingContext.locationDisplayName)
            #expect(pendingAfterExpiry.projection == nil)
            #expect(pendingAfterExpiry.weather == nil)
            #expect(try await store.projection(for: context) == stable)
            #expect(await spc.syncMapProductsCount() == 0)

            // A failed same-point save must leave the applicable committed record intact.
            let candidate = try #require(await FireRiskRepo(modelContainer: container).assessDay1WindRH(crossed.snapshot, at: .now))
            await store.failNextSaveForTesting()
            await #expect(throws: (any Error).self) {
                _ = try await store.commitFire(.init(
                    assessment: candidate, acceptingRevision: nil, observationAuthority: nil,
                    observationExpiresAt: now + 60
                ))
            }
            #expect(try reduce(container, at: crossed.snapshot, time: .now) == .point(moved))
        }
        let cold = try reopen()
        #expect(try reduce(cold, at: crossed.snapshot, time: .now) == .point(committed))
        let hydrated = try present(reduce(cold, at: crossed.snapshot, time: .now), with: nil, point: crossed.snapshot)
        #expect(hydrated.fireRisk == .critical)
        #expect(hydrated.locationSnapshot?.hasSameObservation(as: crossed.snapshot) == true)
        #expect(HomeView.readinessState(
            startupState: .failed("context-resolution"), hasContext: false, hasResolvedLocalData: false,
            stormRisk: hydrated.stormRisk, severeRisk: hydrated.severeRisk, fireRisk: hydrated.fireRisk,
            hasAcceptedLocation: hydrated.hasAcceptedLocation
        ) == .loadingLocalData)
        #expect(try reduce(cold, at: crossed.snapshot, time: now + 3600) == .point(nil))
        #expect(try await HomeProjectionStore(modelContainer: cold).projection(for: context) == stable)
    }

    @Test("Fire projection disk round trip preserves every risk level and unknown coverage",
          arguments: FireRiskLevel.allCases.map { Optional($0) } + [nil])
    func fireProjectionDiskRiskValues(level: FireRiskLevel?) async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("fire-risk.store"))
        let now = Date()
        let point = makeContext(timestamp: now.timeIntervalSince1970 - 1).snapshot
        let revision = UUID()
        let expected: HomeFireProjectionRecord
        do {
            let container = try ModelContainer(for: schema, configurations: configuration)
            let context = ModelContext(container)
            let assessment = FirePointAssessment(
                observation: point, evaluatedAt: now, revision: revision,
                source: .acceptedAllClear(at: now), acceptedAt: now, issued: nil, validFrom: nil, expires: nil,
                result: level.map { .risk($0) } ?? .noMatchUnknownCoverage
            )
            let model = HomeFireProjection(
                assessment: assessment, h3Cell: try #require(point.h3Cell), acceptingRevision: revision
            )
            context.insert(model)
            try context.save()
            expected = model.record
        }
        let reopened = try ModelContainer(for: schema, configurations: configuration)
        let restored = try #require(ModelContext(reopened).fetch(FetchDescriptor<HomeFireProjection>()).first?.record)
        #expect(restored == expected)
        #expect(restored.risk == level)
        #expect(restored.observation.hasSameObservation(as: point))
        #expect(restored.acceptingProcess == HomeFireProjection.processID)
    }

    enum FireRolloverScenario: CaseIterable {
        case background, foreground, interrupted, deferred
    }

    @Test("Fire rollover publishes a new point and only background consumes the comparison",
          arguments: FireRolloverScenario.allCases)
    func fireRolloverPublishesAndComparesReplacement(scenario: FireRolloverScenario) async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let container = try ModelContainer(
            for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
            configurations: .init(schema: schema, url: directory.appendingPathComponent("fire-rollover.store"))
        )
        let now = Date()
        let previousTime = now - 240
        let previousIssue = spcTimestamp(previousTime - 3600)
        let rolloverTime = spcTimestamp(now - 60)
        let feed = FeedStateStore(directoryURL: directory)
        let spcBefore = makeSpcProviderForMapSyncTests(
            container: container,
            client: FireMockClient(fireData: makeFireData(issue: previousIssue, valid: previousIssue, expire: rolloverTime)),
            feedStateStore: feed
        )
        let previous = await spcBefore.syncMapProductsOutcome(now: { previousTime })
        try #require(previous.fire == .accepted)
        let oldSource = try #require(previous.fireSource)
        let priorContext = makeContext(
            latitude: 39.5, longitude: -104.5, timestamp: previousTime.timeIntervalSince1970 - 1
        )
        let context = makeContext(
            latitude: 39.5, longitude: -104.5, timestamp: now.timeIntervalSince1970 - 1
        )
        let repo = FireRiskRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let prior = try #require(try await repo.assessDay1WindRH(priorContext.snapshot, at: previousTime))
        try #require(prior.result == .risk(.critical))
        _ = try await store.commitFire(.init(
            assessment: prior, acceptingRevision: nil, observationAuthority: nil,
            observationExpiresAt: previousTime + 300
        ), now: { previousTime })
        // Seed the baseline consumed by the preceding background opportunity.
        _ = try await store.commitCore(
            .init(slowProducts: (nil, nil, .critical), updatesConvectiveRisk: false, fireSource: oldSource),
            for: priorContext, loadedAt: previousTime
        )
        #expect(try await repo.assessDay1WindRH(context.snapshot, at: now) == nil)

        let successorStart = scenario == .deferred ? spcTimestamp(now + 1800) : rolloverTime
        let client = FireRolloverClient(data: makeNoAreaData(
            issue: rolloverTime, valid: successorStart, expire: spcTimestamp(now + 3600)
        ))
        let spc = makeSpcProviderForMapSyncTests(container: container, client: client, feedStateStore: feed)
        let location = FakeLocationSession(currentContext: context, preparedContext: context)
        let alerts = FakeAlertProvider(activeAlerts: [])
        let awareness = WeatherAwarenessSnapshotStore(directoryURL: directory)
        let widgetFile = WidgetSnapshotStore(directoryURL: directory)
        let widget = WidgetSnapshotRefreshCoordinator(store: widgetFile, reloadTimeline: { _ in })
        await store.configureAwarenessSnapshots(awareness)
        let coordinator = fireAssessmentCoordinator(
            container: container, repo: repo, location: location, spc: spc, feed: feed,
            snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts,
                                             arcusMesos: StubHomeMesoQuery()),
            widgetSnapshotRefresher: widget, projectionStore: store
        )
        let expired = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        let expiry = try #require(expired.expires)
        let oldProjection = try #require(try await store.currentFireProjection(
            for: priorContext.snapshot, observationAuthority: nil, now: { previousTime }
        ))
        let priorCompletion = HomeVisibleRevision.Fire.Reassessment(
            observation: priorContext.snapshot, projection: oldProjection
        )
        #expect(HomeVisibleRevision.Fire.current(
            oldProjection, point: priorContext.snapshot, source: expired, at: expiry - 1, completed: priorCompletion
        ) == .point(oldProjection))
        #expect(HomeVisibleRevision.Fire.current(
            oldProjection, point: priorContext.snapshot, source: expired, at: expiry,
            completed: priorCompletion, isForegroundResolving: true
        ) == .resolving)
        #expect(HomeVisibleRevision.Fire.current(
            oldProjection, point: priorContext.snapshot, source: expired, at: expiry, completed: priorCompletion
        ) == .terminalUnavailable)
        #expect(HomeVisibleRevision.Fire.rolloverRequest(
            source: expired, point: priorContext.snapshot, isVisible: true, at: expiry - 1
        ) == nil)
        #expect(HomeVisibleRevision.Fire.rolloverRequest(
            source: expired, point: priorContext.snapshot, isVisible: true, at: expiry
        ) == .acquire(expired.id))
        #expect(HomeVisibleRevision.Fire.rolloverRequest(
            source: expired, point: nil, isVisible: true, at: expiry
        ) == nil)
        #expect(HomeVisibleRevision.Fire.rolloverRequest(
            source: expired, point: priorContext.snapshot, isVisible: false, at: expiry
        ) == nil)
        let snapshot: HomeSnapshot
        if scenario != .background {
            let request = HomeVisibleRevision.Fire.RolloverRequest.acquire(expired.id)
            let priorAttempt = HomeVisibleRevision.Fire.RolloverAttempt(request: request, startedAt: now)
            let cadence = HomeRefreshPipeline.foregroundRefreshCadence
            #expect(!priorAttempt.permits(request, at: now + 1, cadence: cadence))
            #expect(priorAttempt.permits(request, at: now + cadence, cadence: cadence))
            #expect(priorAttempt.permits(.acquire(UUID()), at: now + 1, cadence: cadence))
            _ = try await coordinator.enqueueAndWait(.sessionTick, locationContext: context)
            _ = try await coordinator.enqueueAndWait(
                .init(trigger: .foregroundFireObservation, fireObservation: context.snapshot)
            )
            #expect(await client.explicitCount == 0)
            #expect(try await store.currentFireProjection(for: context.snapshot) == nil)
            if scenario == .deferred {
                _ = try await coordinator.enqueueAndWait(.foregroundFireRollover)
                let scheduled = try await feed.record(for: "spc.map.fire")
                #expect(scheduled?.lastDeferredUntil == successorStart.asUTCDate())
                _ = try await coordinator.enqueueAndWait(.foregroundFireRollover)
                #expect(await client.explicitCount == 1)
                #expect(await client.ordinaryProducts.isEmpty)
                #expect(try await store.currentFireProjection(for: context.snapshot) == nil)
                #expect(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))?.id == expired.id)
                return
            } else if scenario == .interrupted {
                let gate = AsyncGate()
                let first = Task {
                    try await HomeFireAssessmentDelivery.$observer.withValue({ _ in await gate.wait() }) {
                        try await coordinator.enqueueAndWait(.foregroundFireRollover)
                    }
                }
                let suspended = await waitUntil { await gate.isWaiting() }
                let successor = try? SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
                first.cancel()
                _ = await first.result
                await gate.open()
                try #require(suspended)
                let replacement = try #require(successor)
                #expect(replacement.id != expired.id)
                #expect(try await store.currentFireProjection(for: context.snapshot) == nil)
                let repair = HomeVisibleRevision.Fire.rolloverRequest(
                    source: replacement, point: context.snapshot, isVisible: true, at: .now,
                    unfinishedOrigin: expired.id
                )
                try #require(repair == .assess(replacement.id, context.snapshot.withoutPlacemark))
                snapshot = try await coordinator.enqueueAndWait(
                    .init(trigger: .foregroundFireObservation, fireObservation: context.snapshot)
                )
            } else {
                snapshot = try await coordinator.enqueueAndWait(.foregroundFireRollover)
            }
            #expect(snapshot.riskProfileChange == nil)
            #expect(await client.explicitCount == 1)
            #expect(await client.ordinaryProducts.isEmpty)
        } else {
            snapshot = try await coordinator.enqueueAndWait(.backgroundRefresh, locationContext: context)
        }
        let accepted = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        let point = try #require(try await store.currentFireProjection(for: context.snapshot))
        #expect(accepted.id != prior.revision)
        #expect(accepted.acceptedAt > prior.acceptedAt)
        #expect(accepted.valid == rolloverTime.asUTCDate())
        #expect(point.revision == accepted.id)
        #expect(point.observation.hasSameObservation(as: context.snapshot))
        #expect(point.risk == .clear)
        let backgroundResult = if scenario == .background {
            snapshot
        } else {
            try await coordinator.enqueueAndWait(.backgroundRefresh, locationContext: context)
        }
        #expect(backgroundResult.riskProfileChange?.changedDimensions == [.fire])
        #expect(backgroundResult.riskProfileChange?.previous.fireRisk == .critical)
        #expect(backgroundResult.riskProfileChange?.current.fireRisk == .clear)
        let today = HomeView.presentationSnapshot(
            now: .now, visibleRevision: nil, startupProjection: nil, currentContext: context,
            pipeline: HomeRefreshPipeline(), isUITestStaticMode: false, acceptedLocation: context.snapshot,
            fire: .current(point, point: context.snapshot, source: accepted, at: .now)
        )
        #expect(today.fireRisk == .clear)
        guard case .snapshot(let publishedWidget) = widgetFile.load(),
              case .assessment(let publishedAwareness) = await awareness.read(now: .now) else {
            Issue.record("Expected snapshots for the replacement Fire revision")
            return
        }
        #expect(publishedWidget.fireSource?.revision == accepted.id)
        #expect(publishedWidget.fireSource?.acceptedAt == accepted.acceptedAt)
        #expect(publishedWidget.fireSource?.observedAt == context.snapshot.timestamp)
        #expect(publishedAwareness.fireSource == publishedWidget.fireSource)
        #expect(publishedAwareness.risks.fire == .clear)
    }

    @Test("A suspended Today rollover cannot block Map or replace its winning revision", arguments: [false, true])
    func suspendedRolloverDoesNotBlockOrReplaceMap(cancelled: Bool) async throws {
        let container = try fireAssessmentContainer()
        let now = Date.now
        try await seedExpiredFire(in: container, at: now)
        let issued = spcTimestamp(now - 60)
        let expires = spcTimestamp(now + 3600)
        let gate = AsyncGate()
        let client = FireRolloverClient(
            data: makeFireData(issue: issued, valid: issued, expire: expires),
            explicitGate: gate,
            explicitData: makeNoAreaData(issue: issued, valid: issued, expire: expires)
        )
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)
        let rollover = Task { await provider.revalidateFireForRollover() }
        let started = await waitUntil { await gate.isWaiting() }
        if cancelled { rollover.cancel() }
        let map = Task { await provider.syncMapProductsOutcome() }
        let mapStarted = await waitUntil { await !client.ordinaryProducts.isEmpty }
        if !mapStarted { await gate.open() }
        let ordinary = await map.value
        let winner = try? SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))
        if mapStarted { await gate.open() }
        let superseded = await rollover.value
        #expect(started)
        #expect(mapStarted)
        #expect(superseded.fire != .accepted)
        #expect(ordinary.fire == .accepted)
        #expect(await client.explicitCount == 1)
        let final = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        #expect(final.id == winner?.id)
        #expect(!final.geometryRowIDs.isEmpty)
    }

    @Test("A cancelled Today caller still records a Fire revision already saved")
    func cancelledRolloverPublishesCommittedSourceGeneration() async throws {
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        let now = Date.now
        try await seedExpiredFire(in: container, at: now)
        let gate = AsyncGate()
        let issued = spcTimestamp(now - 60)
        let client = FireRolloverClient(data: makeNoAreaData(
            issue: issued, valid: issued, expire: spcTimestamp(now + 3600)
        ))
        let provider = makeSpcProviderForMapSyncTests(
            container: container, client: client, feedStateStore: feed,
            onFireRevisionReplaced: { await gate.wait() }
        )
        let rollover = Task { await provider.revalidateFireForRollover() }
        let saved = await waitUntil { await gate.isWaiting() }
        rollover.cancel()
        await gate.open()
        #expect(await rollover.value.fire == .accepted)
        #expect(saved)
        #expect(try await feed.record(for: "spc.map.fire")?.generation == 1)
    }

    private func seedExpiredFire(in container: ModelContainer, at now: Date) async throws {
        let predecessor = spcTimestamp(now - 3600)
        _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
            data: makeNoAreaData(issue: predecessor, valid: predecessor, expire: spcTimestamp(now - 60)),
            transport: .live, now: { now - 120 }
        )
    }

    private actor FireRolloverClient: SpcClient {
        let data: Data
        let explicitGate: AsyncGate?
        let explicitData: Data?
        private(set) var explicitCount = 0
        private(set) var ordinaryProducts: [GeoJSONProduct] = []

        init(data: Data, explicitGate: AsyncGate? = nil, explicitData: Data? = nil) {
            self.data = data
            self.explicitGate = explicitGate
            self.explicitData = explicitData
        }

        func fetchRssData(for product: RssProduct) async throws -> Data {
            throw SpcError.missingRssData
        }

        func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
            ordinaryProducts.append(product)
            guard product == .fireRH else { throw SpcError.missingGeoJsonData }
            return data
        }

        func fetchRevalidatedFireResponse() async throws -> HTTPResponse {
            explicitCount += 1
            await explicitGate?.wait()
            return .init(status: 200, headers: [:], data: explicitData ?? data)
        }
    }

    enum FireComparisonScenario: CaseIterable {
        case sameCell, differentCell, newIssuance
    }

    @Test("Fire point display and background notification comparison have separate eligibility",
          arguments: FireComparisonScenario.allCases)
    func firePointNotificationComparison(scenario: FireComparisonScenario) async throws {
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        func reopen() throws -> ModelContainer {
            try ModelContainer(
                for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                configurations: .init(schema: schema, url: directory.appendingPathComponent("fire-comparison.store"))
            )
        }
        let now = Date()
        let hasher = SwiftyH3Hasher()
        func point(_ longitude: Double, age: TimeInterval) throws -> LocationContext {
            let coordinates = CLLocationCoordinate2D(latitude: 39.51, longitude: longitude)
            return makeContext(
                latitude: coordinates.latitude, longitude: longitude, h3Cell: try hasher.h3Cell(for: coordinates),
                timestamp: now.timeIntervalSince1970 - age
            )
        }
        let origin = try point(-104.9999, age: 3)
        let destination = switch scenario {
        case .sameCell: try point(-105.0001, age: 2)
        case .differentCell: try point(-105.1, age: 2)
        case .newIssuance: origin
        }
        let originKey = HomeProjection.riskComparisonLocationKey(for: origin)
        let destinationKey = HomeProjection.riskComparisonLocationKey(for: destination)
        try #require((originKey == destinationKey) == (scenario != .differentCell))

        func refresh(
            _ trigger: HomeRefreshTrigger, at context: LocationContext, in container: ModelContainer,
            mapOutcome: SpcMapSyncOutcome = .skipped
        ) async throws -> HomeSnapshot {
            let spc = FakeSpcProvider(mapSyncOutcome: mapOutcome, fireRiskValue: .elevated)
            let coordinator = fireAssessmentCoordinator(
                container: container, repo: FireRiskRepo(modelContainer: container),
                location: FakeLocationSession(currentContext: context, preparedContext: context), spc: spc,
                snapshotStore: HomeSnapshotStore(
                    spcRisk: spc, spcOutlook: spc, arcusAlerts: FakeAlertProvider(activeAlerts: []),
                    arcusMesos: StubHomeMesoQuery()
                )
            )
            let result = try await coordinator.enqueueAndWait(trigger, locationContext: context)
            if trigger == .backgroundRefresh {
                #expect(await spc.syncMapProductsCount() == 1)
            }
            return result
        }
        do {
            let container = try reopen()
            let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
            let issued = spcTimestamp(now - 3600)
            let expires = spcTimestamp(now + 3600)
            _ = try await maps.commitAcceptedFireBatch(
                data: makeFireData(issue: issued, valid: issued, expire: expires),
                transport: .live, now: { now - 10 }
            )
            let initial = try await refresh(.backgroundLocationChange, at: origin, in: container)
            #expect(initial.riskProfileChange == nil)
            if scenario == .newIssuance {
                let newer = spcTimestamp(now - 1800)
                _ = try await maps.commitAcceptedFireBatch(
                    data: makeNoAreaData(issue: newer, valid: newer, expire: expires),
                    transport: .live, now: { now - 1 }
                )
                for outcome in [SpcMapSyncDomainOutcome.failed, .deferred(until: now + 600)] {
                    let rejected = try await refresh(
                        .backgroundRefresh, at: destination, in: container,
                        mapOutcome: .init(convective: .skipped, fire: outcome)
                    )
                    #expect(rejected.riskProfileChange == nil)
                }
            }
            let foreground = try await refresh(.foregroundLocationChange, at: destination, in: container)
            #expect(foreground.riskProfileChange == nil)
            let displayed = try await HomeProjectionStore(modelContainer: container)
                .currentFireProjection(for: destination.snapshot)
            #expect(displayed?.risk == .clear)
        }

        let container = try reopen()
        let background = try await refresh(.backgroundLocationChange, at: destination, in: container)
        if scenario == .sameCell {
            #expect(background.riskProfileChange == nil)
            let row = try #require(ModelContext(container).fetch(FetchDescriptor<HomeProjection>()).first)
            #expect(RiskComparisonBaselineState.decode(row.fireRiskComparisonSourceKey)?.profile?.fireRisk == .clear)
            return
        }
        let change = try #require(background.riskProfileChange)
        #expect(change.changedDimensions == [.fire])
        #expect(change.previous.fireRisk == .critical)
        #expect(change.current.fireRisk == .clear)
        #expect(change.comparisonLocationKey == destinationKey)

        let deliveryState = InMemoryNotificationStore()
        let sender = FireComparisonNotificationSender()
        func engine() -> RiskChangeEngine {
            RiskChangeEngine(rule: RiskChangeRule(), gate: RiskChangeGate(store: deliveryState),
                             composer: RiskChangeComposer(), sender: sender)
        }
        #expect(await engine().run(change: change, activeLocationKey: destinationKey) == false)
        let retry = try await refresh(.backgroundLocationChange, at: destination, in: container)
        #expect(retry.riskProfileChange == nil)
        #expect(await engine().run(change: retry.riskProfileChange, activeLocationKey: destinationKey))
        #expect(await engine().run(change: change, activeLocationKey: destinationKey) == false)
        #expect(await sender.attempts == [RiskChangeRule.identifier(for: change), RiskChangeRule.identifier(for: change)])
    }

    enum InvalidFireComparison: CaseIterable {
        case unknownCoverage, expiredSource, cancelled, supersededObservation, supersededProjection, supersededSource
        case saveFailure
    }

    @Test("Rejected Fire evidence leaves its baseline and convective comparison independent",
          arguments: InvalidFireComparison.allCases)
    func invalidFireComparisonPreservesBaselines(invalid: InvalidFireComparison) async throws {
        let container = try fireAssessmentContainer()
        let maps = SpcMapBatchPersistenceRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let repo = FireRiskRepo(modelContainer: container)
        let now = Date()
        let old = now - 600
        let evaluatedAt = invalid == .expiredSource ? old : now
        let context = invalid == .unknownCoverage ? makeContext(latitude: 51, longitude: -104.5)
            : makeContext(latitude: 39.51, longitude: -105.1)
        let expires = spcTimestamp(evaluatedAt + 300)
        let issued = spcTimestamp(old - 1800)
        let original = SpcMapSourceIdentity.forecast(issued: old - 3600, valid: old - 3600, expires: now + 3600)
        _ = try await store.commitCore(
            .init(slowProducts: (.marginal, .allClear, .critical), convectiveSource: original, fireSource: original),
            for: context
        )
        _ = try await maps.commitAcceptedFireBatch(
            data: makeNoAreaData(issue: issued, valid: issued, expire: expires),
            transport: .live, now: { evaluatedAt - 1 }
        )
        let point = context.snapshot
        let assessment = try #require(await repo.assessDay1WindRH(point, at: evaluatedAt))
        #expect(assessment.result == (invalid == .unknownCoverage ? .noMatchUnknownCoverage : .risk(.clear)))
        let proof = HomeFireProjectionCommit(
            assessment: assessment, acceptingRevision: nil, observationAuthority: nil, observationExpiresAt: now + 900
        )
        try #require(await store.commitFire(proof, now: { evaluatedAt }) != nil)
        let candidate: HomeFireProjectionCommit
        switch invalid {
        case .supersededObservation:
            let newer = makeContext(latitude: 39.51, longitude: -105.11, timestamp: 101)
            candidate = .init(
                assessment: assessment, acceptingRevision: nil,
                observationAuthority: LocationObservationAuthority(newer.snapshot), observationExpiresAt: now + 900
            )
        case .supersededSource:
            let newer = spcTimestamp(old - 900)
            _ = try await maps.commitAcceptedFireBatch(
                data: makeFireData(issue: newer, valid: newer, expire: expires),
                transport: .live, now: { now - 1 }
            )
            candidate = proof
        case .supersededProjection:
            let newer = makeContext(latitude: 39.51, longitude: -105.11, timestamp: 101)
            let replacement = try #require(await repo.assessDay1WindRH(newer.snapshot, at: now))
            try #require(await store.commitFire(.init(
                assessment: replacement, acceptingRevision: nil,
                observationAuthority: nil, observationExpiresAt: now + 900
            )) != nil)
            candidate = proof
        case .unknownCoverage, .expiredSource, .cancelled, .saveFailure:
            candidate = proof
        }
        let newConvective = SpcMapSourceIdentity.forecast(issued: old, valid: old, expires: now + 3600)
        let update = HomeProjectionCoreCommit(
            slowProducts: (.enhanced, .allClear, .clear), updatesFireRisk: false,
            convectiveSource: newConvective, committedFire: candidate
        )
        if invalid == .saveFailure {
            await store.failNextSaveForTesting()
            await #expect(throws: (any Error).self) {
                try await store.commitCore(update, for: context)
            }
            let row = try #require(ModelContext(container).fetch(FetchDescriptor<HomeProjection>()).first)
            #expect(RiskComparisonBaselineState.decode(row.fireRiskComparisonSourceKey)?.baselineSourceKey
                    == original.persistenceToken)
            #expect(RiskComparisonBaselineState.decode(row.convectiveRiskComparisonSourceKey)?.baselineSourceKey
                    == original.persistenceToken)
            let retry = try await store.commitCore(update, for: context)
            #expect(retry.riskProfileChange?.changedDimensions == [.storm, .fire])
            return
        }
        let comparison = Task {
            if invalid == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            return try await store.commitCore(update, for: context)
        }
        let result = try await comparison.value
        #expect(result.riskProfileChange?.changedDimensions == [.storm])
        #expect(result.record.fireRisk == .critical)
        let row = try #require(ModelContext(container).fetch(FetchDescriptor<HomeProjection>()).first)
        #expect(RiskComparisonBaselineState.decode(row.fireRiskComparisonSourceKey)?.baselineSourceKey
                == original.persistenceToken)
    }

    private func fireAssessmentCoordinator(
        container: ModelContainer, repo: FireRiskRepo, location: any HomeContextPreparing, spc: any SpcSyncing,
        feed: FeedStateStore? = nil, snapshotStore: any HomeSnapshotReading,
        widgetSnapshotRefresher: (any WidgetSnapshotRefreshing)? = nil, projectionStore: HomeProjectionStore? = nil
    ) -> HomeIngestionCoordinator {
        HomeIngestionCoordinator(executor: HomeIngestionExecutor(environment: .init(
            logger: .appHomeRefresh, spcSync: spc, arcusAlertSync: FakeAlertProvider(activeAlerts: []),
            weatherClient: FakeWeatherClient(result: .failure), locationSession: location,
            snapshotStore: snapshotStore, projectionStore: projectionStore ?? HomeProjectionStore(modelContainer: container),
            feedStateStore: feed, widgetSnapshotRefresher: widgetSnapshotRefresher, fireRiskRepo: repo
        )))
    }

    @Test("A new Day 1 revision promotes visible convective risk with unavailable Fire and retained weather")
    func newDay1RevisionPromotesIndependentlyOfFire() async throws {
        let container = try fireAssessmentContainer()
        let directory = try makeFeedStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let context = makeContext(latitude: 51, longitude: -104.5, timestamp: now.timeIntervalSince1970 - 2)
        let store = HomeProjectionStore(modelContainer: container)
        let prior = try await store.commitCore(
            .init(weather: .some(sampleWeather()), slowProducts: (.enhanced, .tornado(probability: 0.15), nil)),
            for: context, loadedAt: now - 600
        ).record
        let visibleBefore = try #require(HomeVisibleRevision.derive(
            previous: nil, observed: prior, projectionKey: prior.projectionKey
        ))
        let provider = makeConvectiveMovementProviders(
            container: container, now: now, feedStateStore: FeedStateStore(directoryURL: directory),
            coherentUpcoming: true
        ).effective
        let alerts = FakeAlertProvider(activeAlerts: [])
        let publications = PipelinePublicationRecorder()
        let executor = HomeIngestionExecutor(environment: .init(
            logger: .appHomeRefresh, spcSync: provider, arcusAlertSync: alerts,
            weatherClient: FakeWeatherClient(result: .failure),
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
            snapshotStore: HomeSnapshotStore(
                spcRisk: provider, spcOutlook: provider, arcusAlerts: alerts, arcusMesos: StubHomeMesoQuery()
            ),
            projectionStore: store, widgetSnapshotRefresher: nil, fireRiskRepo: FireRiskRepo(modelContainer: container)
        ))
        _ = try await executor.run(
            plan: .init(request: .init(trigger: .manualRefresh, locationContext: context)),
            progress: .init(markHotAlertsCompleted: {}, report: { _ in }, publish: { await publications.append($0) })
        )

        let fire = try await store.currentFireProjection(for: context.snapshot)
        #expect(fire?.risk == nil)
        let persisted = try #require(await store.projection(for: context))
        #expect(persisted.stormRisk == .allClear)
        #expect(persisted.severeRisk == .allClear)
        #expect(persisted.lastWeatherLoadAt == prior.lastWeatherLoadAt)
        #expect(persisted.weather == prior.weather)
        let timestamp = try #require(persisted.lastSlowProductsLoadAt)
        #expect(timestamp > (prior.lastSlowProductsLoadAt ?? .distantPast))
        let publication = try #require(await publications.firstCore())
        #expect(publication.hasAcceptedCoreSnapshot)
        let visibleAfter = try #require(HomeVisibleRevision.derive(
            previous: visibleBefore, observed: persisted, projectionKey: prior.projectionKey
        ))
        #expect(visibleAfter.stormRisk == .allClear)
        #expect(visibleAfter.severeRisk == .allClear)
        #expect(visibleAfter.weather == visibleBefore.weather)
    }

    @Test("movement reprojects effective convective risk for deferred and rejected replacements", arguments: [false, true])
    func slowProductRefresh_reprojectsEffectiveConvectiveRiskAtNewLocation(coherentUpcoming: Bool) async throws {
        let container = try TestStore.container(
            for: [HomeProjection.self, ConvectiveOutlook.self, MD.self, Watch.self,
                  StormRisk.self, SevereRisk.self, FireRisk.self, SPCAcceptedDay1Convective.self, SPCAcceptedFire.self]
        )
        let testDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: testDirectory) }
        let feedState = FeedStateStore(directoryURL: testDirectory.appendingPathComponent("feed"))
        let awareness = WeatherAwarenessSnapshotStore(directoryURL: testDirectory.appendingPathComponent("awareness"))
        let providers = makeConvectiveMovementProviders(
            container: container, now: .now, feedStateStore: feedState, coherentUpcoming: coherentUpcoming
        )
        let upcomingValid = try #require(providers.valid)
        let origin = makeContext(latitude: 38, longitude: -104.5)
        let destination = makeContext(latitude: 39.5, longitude: -104.5, h3Cell: 654_321)
        let store = HomeProjectionStore(modelContainer: container)
        let widgets = RecordingWidgetSnapshotRefresher()
        let alerts = FakeAlertProvider(activeAlerts: [])
        await store.configureAwarenessSnapshots(awareness)

        func refresh(
            _ trigger: HomeRefreshTrigger, at context: LocationContext, with provider: SpcProvider,
            progress: HomeIngestionRunProgress = .none
        ) async throws -> HomeSnapshot {
            let executor = HomeIngestionExecutor(
                environment: .init(
                    logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                    spcSync: provider,
                    arcusAlertSync: alerts,
                    weatherClient: FakeWeatherClient(result: .failure),
                    locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                    snapshotStore: HomeSnapshotStore(
                        spcRisk: provider, spcOutlook: provider, arcusAlerts: alerts, arcusMesos: StubHomeMesoQuery()
                    ),
                    projectionStore: store,
                    widgetSnapshotRefresher: widgets
                )
            )
            return try await executor.run(
                plan: .init(request: .init(trigger: trigger, locationContext: context)), progress: progress
            )
        }

        func comparisonState(for key: String) throws -> (locationKey: String?, state: RiskComparisonBaselineState?) {
            let rows = try ModelContext(container).fetch(FetchDescriptor<HomeProjection>())
            let row = try #require(rows.first { $0.projectionKey == key })
            return (row.convectiveRiskComparisonLocationKey,
                    RiskComparisonBaselineState.decode(row.convectiveRiskComparisonSourceKey))
        }

        _ = try await refresh(.backgroundLocationChange, at: origin, with: providers.effective)
        let prior = try #require(await store.projection(for: origin))
        try #require(prior.stormRisk == .allClear)
        try #require(prior.severeRisk == .allClear)
        let baseline = try comparisonState(for: prior.projectionKey)
        try #require(baseline.locationKey == HomeProjection.riskComparisonLocationKey(for: origin))
        try #require(baseline.state?.baselineSourceKey == prior.convectiveSourceToken)
        try #require(baseline.state?.profile?.stormRisk == .allClear)
        let priorWidgetTime = try #require(widgets.lastInput()?.riskSnapshotTimestamp)
        let source = try #require(await feedState.record(for: "spc.map.convective"))
        try #require(source.generation == 1)
        try #require(await store.projection(for: destination) == nil)

        // The foreground display can assess the new point without a regional row or a transport request.
        let retained = try #require(await store.retainedDay1Risk(for: destination.snapshot))
        let storedRevision = try SpcMapBatchPersistenceRepo.acceptedDay1Revision(in: ModelContext(container))
        let acceptedRevision = try #require(storedRevision)
        #expect(retained.storm == .marginal)
        #expect(retained.severe == .tornado(probability: 0.02))
        #expect(retained.revision == acceptedRevision.id && retained.acceptedAt == acceptedRevision.acceptedAt)
        #expect(try await store.projection(for: destination) == nil)

        let publications = PipelinePublicationRecorder()
        let snapshot = try await refresh(
            .foregroundLocationChange, at: destination, with: providers.futureOnly,
            progress: .init(markHotAlertsCompleted: {}, report: { _ in }, publish: { await publications.append($0) })
        )
        let latest = try #require(await feedState.record(for: "spc.map.convective"))
        try #require(latest.lastFailure == (coherentUpcoming ? nil : .rejected))
        #expect(latest.lastDeferredUntil == (coherentUpcoming ? upcomingValid : nil))
        #expect(latest.generation == source.generation)
        #expect(latest.lastCanonicalAcceptanceAt == source.lastCanonicalAcceptanceAt)
        #expect(snapshot.riskProfileChange == nil)
        try #require(await providers.futureOnly.getStormRisk(for: destination.snapshot.coordinates) == .marginal)
        try #require(
            await providers.futureOnly.getSevereRisk(for: destination.snapshot.coordinates) == .tornado(probability: 0.02)
        )
        let projected = try #require(await store.projection(for: destination))
        #expect(snapshot.fireRisk == .critical)
        #expect(projected.fireRisk == .critical)
        #expect(snapshot.stormRisk == .marginal)
        #expect(snapshot.severeRisk == .tornado(probability: 0.02))
        #expect(projected.stormRisk == .marginal)
        #expect(projected.severeRisk == .tornado(probability: 0.02))
        #expect(projected.convectiveSourceToken == prior.convectiveSourceToken)
        let core = try #require(await publications.firstCore())
        #expect(core.hasAcceptedCoreSnapshot)
        #expect(core.refreshKey == destination.refreshKey)
        #expect(core.stormRisk == projected.stormRisk)
        #expect(core.severeRisk == projected.severeRisk)
        #expect(core.fireRisk == projected.fireRisk)
        #expect(core.acceptedDay1 == .init(observation: destination.snapshot, risk: retained))
        let widget = try #require(widgets.lastInput())
        #expect(widget.publication?.projection == projected)
        #expect(widget.riskSnapshotTimestamp == priorWidgetTime)
        if case .assessment(let assessment) = await awareness.read(expectedProjectionKey: projected.projectionKey) {
            #expect(assessment.risks.storm == .marginal)
            #expect(assessment.risks.severe == .tornado(probability: 0.02))
            #expect(assessment.risks.convectiveSourceToken == prior.convectiveSourceToken)
        } else {
            Issue.record("Expected an accepted awareness snapshot for the destination")
        }

        for trigger in [HomeRefreshTrigger.manualRefresh, .backgroundLocationChange] {
            let repeated = try await refresh(trigger, at: destination, with: providers.futureOnly)
            #expect(repeated.stormRisk == .marginal)
            #expect(repeated.severeRisk == .tornado(probability: 0.02))
            #expect(repeated.riskProfileChange == nil)
            #expect(try await store.projection(for: destination)?.lastSlowProductsLoadAt == projected.lastSlowProductsLoadAt)
        }

        let retainedBaseline = try comparisonState(for: prior.projectionKey)
        #expect(retainedBaseline.locationKey == baseline.locationKey)
        #expect(retainedBaseline.state == baseline.state)
        let destinationBaseline = try comparisonState(for: projected.projectionKey)
        #expect(destinationBaseline.locationKey == nil)
        #expect(destinationBaseline.state?.baselineSourceKey == nil)
        #expect(destinationBaseline.state?.observedSourceKey == prior.convectiveSourceToken)

        guard case .available(let supersededRisk) = await store.day1Risk(for: destination, newlyAcceptedSource: nil) else {
            Issue.record("Expected proven destination risk before a replacement")
            return
        }
        let retention = HomeProjectionRetentionCoordinator.forStore(container)
        retention.setActiveProjectionKey(prior.projectionKey)
        defer { retention.setActiveProjectionKey(nil) }
        await #expect(throws: CancellationError.self) {
            try await store.commitCore(
                .init(slowProducts: (.allClear, .allClear, nil), day1Risk: supersededRisk), for: destination
            )
        }
        retention.setActiveProjectionKey(projected.projectionKey)

        let replacement = Date()
        try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedAllClearConvectiveBatch(
            syncTime: replacement, window: (replacement, replacement, replacement.addingTimeInterval(3600))
        )
        let obsolete = try await store.commitCore(
            .init(slowProducts: (.allClear, .allClear, nil), updatesFireRisk: false, day1Risk: supersededRisk),
            for: destination
        )
        #expect(obsolete.acceptedDay1Risk == nil)
        #expect(obsolete.record.stormRisk == .marginal)
        #expect(obsolete.record.severeRisk == .tornado(probability: 0.02))

        let updated = try await refresh(.manualRefresh, at: destination, with: providers.futureOnly)
        #expect(updated.stormRisk == .allClear)
        #expect(updated.severeRisk == .allClear)
        #expect(updated.fireRisk == .critical)
        #expect(updated.riskProfileChange == nil)
    }

    @Test("rejected convective domain preserves expired values while accepted fire clears and retries")
    func slowProductRefresh_rejectedConvectivePreservesBaselineAndRetriesWithoutReversal() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let widgetRecorder = RecordingWidgetSnapshotRefresher()

        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            convectiveSource: testMapSource(revision: 1),
            fireSource: testMapSource(revision: 1),
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )

        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .init(
                convective: .rejected,
                fire: .accepted,
                fireSource: testMapSource(revision: 2)
            ),
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )

        let first = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        #expect(first.stormRisk == .slight)
        #expect(first.severeRisk == .tornado(probability: 0.15))
        #expect(first.fireRisk == .clear)
        #expect(first.riskProfileChange?.changedDimensions == [.fire])
        let partialProjection = try #require(await projectionStore.projection(for: context))
        #expect(partialProjection.lastSlowProductsLoadAt == Date(timeIntervalSince1970: 200))

        await spc.configureMapSync(
            outcome: acceptedMapSyncOutcome(revision: 3),
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .clear
        )
        let retry = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let projection = try #require(await projectionStore.projection(for: context))
        #expect(projection.stormRisk == .slight)
        #expect(projection.severeRisk == .tornado(probability: 0.15))
        #expect(projection.fireRisk == .clear)
        #expect(retry.riskProfileChange == nil)
        #expect(await spc.syncMapProductsCount() == 2)
        #expect(widgetRecorder.refreshCallCount() == 2)
    }

    @Test("accepted convective all-clear preserves an unavailable rejected fire domain")
    func slowProductRefresh_acceptedConvectiveAllClearPreservesRejectedFire() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let widgetRecorder = RecordingWidgetSnapshotRefresher()

        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            convectiveSource: testMapSource(revision: 1),
            fireSource: testMapSource(revision: 1),
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )

        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .init(
                convective: .accepted,
                fire: .rejected,
                convectiveSource: .forecast(
                    issued: Date(timeIntervalSince1970: 300),
                    valid: Date(timeIntervalSince1970: 310),
                    expires: Date(timeIntervalSince1970: 390)
                )
            ),
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )

        let snapshot = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let projection = try #require(await projectionStore.projection(for: context))
        #expect(snapshot.stormRisk == .allClear)
        #expect(snapshot.severeRisk == .allClear)
        #expect(snapshot.fireRisk == .critical)
        #expect(snapshot.riskProfileChange?.changedDimensions == [.storm, .severe])
        #expect(projection.stormRisk == .allClear)
        #expect(projection.severeRisk == .allClear)
        #expect(projection.fireRisk == .critical)
        #expect(projection.lastSlowProductsLoadAt == Date(timeIntervalSince1970: 200))
        #expect(widgetRecorder.lastInput()?.riskSnapshotTimestamp == Date(timeIntervalSince1970: 300))

        await spc.configureMapSync(
            outcome: acceptedMapSyncOutcome(revision: 3),
            stormRisk: .allClear,
            severeRisk: .allClear,
            fireRisk: .critical
        )
        let retry = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let retriedProjection = try #require(await projectionStore.projection(for: context))
        #expect(retry.fireRisk == .critical)
        #expect(retry.riskProfileChange == nil)
        #expect(retriedProjection.fireRisk == .critical)
        #expect(await spc.syncMapProductsCount() == 2)
    }

    @Test("background coordinate movement within one projection does not publish a risk change")
    func backgroundLocationChange_sameProjectionAndSourceRebasesWithoutRiskChange() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let firstContext = makeContext(latitude: 39.7500, longitude: -104.4400, timestamp: 100)
        let movedContext = makeContext(latitude: 39.7509, longitude: -104.4409, timestamp: 200)
        let locationSession = FakeLocationSession(currentContext: firstContext, preparedContext: firstContext)
        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: acceptedMapSyncOutcome(revision: 1),
            stormRiskValue: .marginal,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: locationSession,
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )

        let baseline = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )
        locationSession.currentContext = movedContext
        locationSession.preparedContext = movedContext
        await spc.configureMapSync(
            outcome: acceptedMapSyncOutcome(revision: 1),
            stormRisk: .allClear,
            severeRisk: .allClear,
            fireRisk: .clear
        )
        let moved = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundLocationChange)),
            progress: .none
        )

        #expect(HomeProjection.projectionKey(for: firstContext) == HomeProjection.projectionKey(for: movedContext))
        #expect(baseline.riskProfileChange == nil)
        #expect(moved.riskProfileChange == nil)
        #expect(moved.stormRisk == .allClear)
    }

    @Test("foreground risk ingestion preserves a newer-source transition for background delivery")
    func foregroundRiskRefresh_doesNotConsumeBackgroundComparisonBaseline() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: acceptedMapSyncOutcome(revision: 1),
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: locationSession,
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )

        let baseline = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )
        await spc.configureMapSync(
            outcome: acceptedMapSyncOutcome(revision: 2),
            stormRisk: .marginal,
            severeRisk: .hail(probability: 0.15),
            fireRisk: .clear
        )
        let foreground = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .manualRefresh)),
            progress: .none
        )
        let background = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        #expect(baseline.riskProfileChange == nil)
        #expect(foreground.riskProfileChange == nil)
        #expect(background.riskProfileChange?.changedDimensions == [.storm, .severe])
    }

    @Test("hot-alert sync joins the alert provider before completion")
    func hotAlertSync_joinsAlertProviderBeforeCompletion() async throws {
        let context = makeContext()
        let alertGate = AsyncGate()
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider(syncGate: alertGate)
        let recorder = IngestionProgressRecorder()
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )
        let task = Task {
            try await executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .sessionTick)),
                progress: .init(
                    markHotAlertsCompleted: { await recorder.markHotAlertsCompleted() },
                    report: { event in
                        if case .completed(.lane(.hotAlerts, _)) = event {
                            await recorder.recordHotLaneCompletion()
                        }
                    }
                )
            )
        }

        let hotProvidersStarted = await waitUntil {
            let alertStarted = await alerts.syncCount() == 1
            return alertStarted
        }
        #expect(hotProvidersStarted)
        let hotAlertsMarkedBeforeRelease = await recorder.isHotAlertsMarked()
        #expect(hotAlertsMarkedBeforeRelease == false)
        await alertGate.open()
        _ = try await task.value

        let hotLaneCompletedBeforeMark = await recorder.hotLaneCompletedBeforeMark()
        let hotAlertsMarked = await recorder.isHotAlertsMarked()
        #expect(hotLaneCompletedBeforeMark)
        #expect(hotAlertsMarked)
        let hotSpcModes = await spc.observedHTTPModes()
        let hotAlertModes = await alerts.observedHTTPModes()
        #expect(hotSpcModes.isEmpty)
        #expect(hotAlertModes == [.foreground])
    }

    @Test("location resolution inherits the campaign HTTP execution policy")
    func locationResolution_inheritsCampaignHTTPExecutionPolicy() async throws {
        let context = makeContext()
        let cases: [(String, HomeIngestionPlan, HTTPExecutionMode)] = [
            ("foreground", .init(request: .init(trigger: .foregroundActivate)), .foreground),
            ("background", .init(request: .init(trigger: .backgroundRefresh)), .background),
            ("mixed ownership", {
                var plan = HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
                plan.merge(with: .init(request: .init(trigger: .foregroundActivate)))
                return plan
            }(), .foreground)
        ]

        for (name, plan, expectedMode) in cases {
            let locationSession = FakeLocationSession(currentContext: nil, preparedContext: context)
            let spc = FakeSpcProvider(activeMesos: [])
            let alerts = FakeAlertProvider(activeAlerts: [])
            let executor = HomeIngestionExecutor(
                environment: .init(
                    logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                    spcSync: spc,
                    arcusAlertSync: alerts,
                    weatherClient: FakeWeatherClient(),
                    locationSession: locationSession,
                    snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                    projectionStore: nil,
                    widgetSnapshotRefresher: nil
                )
            )

            _ = try await executor.run(plan: plan)
            #expect(locationSession.observedHTTPModes == [expectedMode], "\(name)")
        }
    }

    @Test("hot projection advances only after complete location-scoped acceptance")
    func hotProjection_requiresCompleteLocationScopedAcceptance() async throws {
        let cases: [(String, ArcusLocationSyncOutcome, Bool)] = [
            ("accepted", .accepted, true),
            ("Arcus failure", .failed, false),
            ("Arcus cancellation", .cancelled, false)
        ]

        for (name, alertOutcome, acceptsHotSnapshot) in cases {
            let container = try TestStore.container(for: [HomeProjection.self])
            let projectionStore = HomeProjectionStore(modelContainer: container)
            let context = makeContext()
            let originalAlert = Watch.sampleWatchRows[0]
            let originalMeso = MD.sampleDiscussionDTOs[0]
            let refreshedAlert = Watch.sampleWatchRows[1]
            let refreshedMeso = MD.sampleDiscussionDTOs[1]
            let priorLoadAt = Date(timeIntervalSince1970: 200)

            _ = try await projectionStore.updateHotAlerts(
                alerts: [originalAlert],
                mesos: [originalMeso],
                for: context,
                loadedAt: priorLoadAt
            )

            let spc = FakeSpcProvider(
                activeMesos: [refreshedMeso]
            )
            let alerts = FakeAlertProvider(
                activeAlerts: [refreshedAlert],
                locationSyncOutcome: alertOutcome
            )
            let widgetRecorder = RecordingWidgetSnapshotRefresher()
            let executor = HomeIngestionExecutor(
                environment: .init(
                    logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                    spcSync: spc,
                    arcusAlertSync: alerts,
                    weatherClient: FakeWeatherClient(),
                    locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                    snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                    projectionStore: projectionStore,
                    widgetSnapshotRefresher: widgetRecorder
                )
            )

            let snapshot = try await executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
            )
            let projection = try #require(await projectionStore.projection(for: context), "\(name)")

            #expect(projection.activeAlerts == (acceptsHotSnapshot ? [refreshedAlert] : [originalAlert]), "\(name)")
            #expect(projection.activeMesos == (acceptsHotSnapshot ? [refreshedMeso] : [originalMeso]), "\(name)")
            #expect((projection.lastHotAlertsLoadAt != priorLoadAt) == acceptsHotSnapshot, "\(name)")
            #expect((snapshot.freshness.lastHotFeedSyncAt != nil) == acceptsHotSnapshot, "\(name)")
            #expect(widgetRecorder.refreshCallCount() == (acceptsHotSnapshot ? 1 : 0), "\(name)")
        }
    }

    @Test("Signal meso responses replace only canonically accepted Home slices")
    func signalMesos_preserveOrReplaceAcceptedProjection() async throws {
        let context = makeContext()
        let original = MD.sampleDiscussionDTOs[0]
        let changed = MD.sampleDiscussionDTOs[1]
        let cases: [(String, StubHomeMesoQuery, Bool)] = [
            ("changed", .init(mesos: [changed]), true),
            ("revalidated", .init(mesos: [changed], source: .cacheRevalidated304), true),
            ("empty", .init(), true),
            ("fallback", .init(mesos: [changed], source: .cacheFallback), false),
            ("cached empty", .init(source: .localCache), false),
            ("failed", .init(fails: true), false)
        ]
        for (name, query, accepts) in cases {
            let store = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
            let priorDate = Date(timeIntervalSince1970: 200)
            _ = try await store.updateHotAlerts(alerts: [], mesos: [original], for: context, loadedAt: priorDate)
            let cached = try #require(await store.projection(for: context))
            #expect(cached.activeMesos == [original])
            // The remaining local consumer may fail independently of the Home server read.
            let spc = FakeSpcProvider()
            let alerts = FakeAlertProvider()
            var checkedQuery = query
            checkedQuery.expectedH3Cell = context.h3Cell
            checkedQuery.expectedMode = .background
            let widgets = RecordingWidgetSnapshotRefresher()
            let executor = HomeIngestionExecutor(environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "SignalHomeMesos"),
                spcSync: spc, arcusAlertSync: alerts, weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts,
                                                arcusMesos: checkedQuery),
                projectionStore: store, widgetSnapshotRefresher: widgets
            ))
            var plan = HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
            plan.lanes = [.hotAlerts]
            let snapshot = try await executor.run(plan: plan)
            let stored = try #require(await store.projection(for: context))
            #expect(stored.activeMesos == (accepts ? query.mesos : [original]), "\(name)")
            #expect(snapshot.mesos == stored.activeMesos, "\(name)")
            #expect((stored.lastHotAlertsLoadAt != priorDate) == accepts, "\(name)")
            #expect((snapshot.freshness.lastHotFeedSyncAt != nil) == accepts, "\(name)")
            #expect(widgets.refreshCallCount() == (accepts ? 1 : 0), "\(name)")
            #expect(await spc.activeMesosQueryCount() == 0)
            #expect(await spc.syncMesoscaleDiscussionsCount() == 0)
        }
    }

    @Test("accepted hot state suppresses a redundant sync after feed state reopens")
    func hotAdmission_reopenedAcceptedStateSkipsSync() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let firstSpc = FakeSpcProvider()
        let firstAlerts = FakeAlertProvider()
        let firstStore = FeedStateStore(directoryURL: directory)
        let first = makeHotExecutor(
            spc: firstSpc, alerts: firstAlerts, context: context,
            projectionStore: projectionStore, feedStateStore: firstStore
        )

        _ = try await first.run(plan: .init(request: .init(trigger: .sessionTick)))

        let feedID = "home.hot.\(HomeProjection.projectionKey(for: context))"
        let accepted = try #require(await firstStore.record(for: feedID))
        #expect(accepted.generation == 1)
        #expect(accepted.lastCanonicalAcceptanceAt != nil)
        #expect(try #require(accepted.lastCanonicalAcceptanceAt) >= accepted.lastAttemptAt)

        let secondSpc = FakeSpcProvider()
        let secondAlerts = FakeAlertProvider()
        let reopened = makeHotExecutor(
            spc: secondSpc, alerts: secondAlerts, context: context,
            projectionStore: projectionStore, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        let snapshot = try await reopened.run(plan: .init(request: .init(trigger: .sessionTick)))

        #expect(await secondSpc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await secondSpc.signalMesoQueryCount() == 0)
        #expect(await secondAlerts.syncCount() == 0)
        #expect(snapshot.freshness.lastHotFeedSyncAt == accepted.lastCanonicalAcceptanceAt)
    }

    @Test("fallback and failed hot attempts remain retry eligible after reopen", arguments: [
        ArcusLocationSyncOutcome.errorFallback, .failed
    ])
    func hotAdmission_incompleteAttemptRetriesAfterReopen(outcome: ArcusLocationSyncOutcome) async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let alerts = FakeAlertProvider()
        let store = FeedStateStore(directoryURL: directory)
        let executor = makeHotExecutor(
            spc: FakeSpcProvider(), alerts: alerts, context: context,
            projectionStore: projectionStore, feedStateStore: store
        )
        _ = try await executor.run(plan: .init(request: .init(trigger: .sessionTick)))

        await alerts.setLocationSyncOutcome(outcome)
        let incomplete = try await executor.run(plan: .init(request: .init(trigger: .foregroundPrime)))
        #expect(incomplete.freshness.lastHotFeedSyncAt == nil)

        let feedID = "home.hot.\(HomeProjection.projectionKey(for: context))"
        let record = try #require(await store.record(for: feedID))
        #expect(record.generation == 1)
        #expect(record.lastFailure == .transport)

        let retrySpc = FakeSpcProvider()
        let retryAlerts = FakeAlertProvider()
        let reopened = makeHotExecutor(
            spc: retrySpc, alerts: retryAlerts, context: context,
            projectionStore: projectionStore, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: .init(request: .init(trigger: .sessionTick)))
        #expect(await retrySpc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await retryAlerts.syncCount() == 1)
    }

    @Test("cancelled hot work leaves its previous acceptance retry eligible")
    func hotAdmission_cancelledAttemptRetriesAfterReopen() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let store = FeedStateStore(directoryURL: directory)
        let alertGate = AsyncGate()
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider(syncGate: alertGate)
        let executor = makeHotExecutor(
            spc: spc, alerts: alerts, context: context,
            projectionStore: projectionStore, feedStateStore: store
        )
        let task = Task {
            try await executor.run(plan: .init(request: .init(trigger: .foregroundPrime)))
        }
        #expect(await waitUntil {
            let alertStarted = await alerts.syncCount() == 1
            return alertStarted
        })
        task.cancel()
        await alertGate.open()
        _ = try? await task.value

        let feedID = "home.hot.\(HomeProjection.projectionKey(for: context))"
        #expect(try await store.record(for: feedID)?.lastFailure == .cancelled)

        let retrySpc = FakeSpcProvider()
        let reopened = makeHotExecutor(
            spc: retrySpc, alerts: FakeAlertProvider(), context: context,
            projectionStore: projectionStore, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: .init(request: .init(trigger: .sessionTick)))
        #expect(await retrySpc.syncMesoscaleDiscussionsCount() == 0)
    }

    @Test("projection failure does not durably accept a complete hot sync")
    func hotAdmission_projectionFailureRetriesAfterReopen() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let store = FeedStateStore(directoryURL: directory)
        let executor = makeHotExecutor(
            spc: FakeSpcProvider(), alerts: FakeAlertProvider(), context: context,
            projectionStore: projectionStore, feedStateStore: store
        )
        _ = try await executor.run(plan: .init(request: .init(trigger: .sessionTick)))

        await projectionStore.failNextSaveForTesting()
        let failed = try await executor.run(plan: .init(request: .init(trigger: .foregroundPrime)))
        #expect(failed.freshness.lastHotFeedSyncAt == nil)

        let feedID = "home.hot.\(HomeProjection.projectionKey(for: context))"
        let record = try #require(await store.record(for: feedID))
        #expect(record.generation == 1)
        #expect(record.lastFailure == .persistence)

        let retrySpc = FakeSpcProvider()
        let reopened = makeHotExecutor(
            spc: retrySpc, alerts: FakeAlertProvider(), context: context,
            projectionStore: projectionStore, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await reopened.run(plan: .init(request: .init(trigger: .sessionTick)))
        #expect(await retrySpc.syncMesoscaleDiscussionsCount() == 0)
    }

    @Test("coherent hot admission is location scoped and targeted alerts do not accept it")
    func hotAdmission_locationsAndTargetedAlertsStayDistinct() async throws {
        let firstContext = makeContext(h3Cell: 123_456)
        let secondContext = makeContext(h3Cell: 654_321)
        let store = FeedStateStore(directoryURL: try makeFeedStateDirectory())
        let projectionStore = HomeProjectionStore(modelContainer: try TestStore.container(for: [HomeProjection.self]))
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider()
        let executor = makeHotExecutor(
            spc: spc, alerts: alerts, context: firstContext,
            projectionStore: projectionStore, feedStateStore: store
        )
        let firstFeedID = "home.hot.\(HomeProjection.projectionKey(for: firstContext))"

        _ = try await executor.run(plan: .init(request: .init(
            trigger: .remoteHotAlertReceived,
            locationContext: firstContext,
            remoteAlertContext: .init(alertID: Watch.sampleWatchRows[0].id)
        )))
        #expect(try await store.record(for: firstFeedID) == nil)
        #expect(await spc.signalMesoQueryCount() == 0)

        _ = try await executor.run(plan: .init(request: .init(trigger: .sessionTick, locationContext: firstContext)))
        _ = try await executor.run(plan: .init(request: .init(trigger: .sessionTick, locationContext: secondContext)))
        _ = try await executor.run(plan: .init(request: .init(trigger: .sessionTick, locationContext: firstContext)))

        #expect(await spc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await alerts.syncCount() == 3)
        #expect(try await store.record(for: firstFeedID)?.generation == 1)
        #expect(try await store.record(for: "home.hot.\(HomeProjection.projectionKey(for: secondContext))")?.generation == 1)
    }

    @Test("risk widget refresh preserves the coherent hot slice after partial hot acceptance")
    func riskWidgetRefresh_preservesCoherentHotSliceAfterPartialHotAcceptance() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let originalAlert = Watch.sampleWatchRows[0]
        let originalMeso = MD.sampleDiscussionDTOs[0]
        _ = try await projectionStore.updateHotAlerts(
            alerts: [originalAlert],
            mesos: [originalMeso],
            for: context,
            loadedAt: Date(timeIntervalSince1970: 200)
        )

        let spc = FakeSpcProvider(activeMesos: [MD.sampleDiscussionDTOs[1]])
        let alerts = FakeAlertProvider(
            activeAlerts: [Watch.sampleWatchRows[1]],
            locationSyncOutcome: .failed
        )
        let widgetRecorder = RecordingWidgetSnapshotRefresher()
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )

        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh, locationContext: context))
        )

        let input = try #require(widgetRecorder.lastInput())
        #expect(input.alerts == [originalAlert])
        #expect(input.mesos == [originalMeso])
        #expect(input.snapshotTimestamp == Date(timeIntervalSince1970: 200))
    }

    @Test("targeted remote hot ingestion does not advance the coherent hot projection")
    func targetedRemoteHotIngestion_preservesCoherentHotProjection() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let originalAlert = Watch.sampleWatchRows[0]
        let originalMeso = MD.sampleDiscussionDTOs[0]
        let priorLoadAt = Date(timeIntervalSince1970: 200)

        _ = try await projectionStore.updateHotAlerts(
            alerts: [originalAlert],
            mesos: [originalMeso],
            for: context,
            loadedAt: priorLoadAt
        )

        let spc = FakeSpcProvider(activeMesos: [MD.sampleDiscussionDTOs[1]])
        let alerts = FakeAlertProvider(activeAlerts: [Watch.sampleWatchRows[1]])
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )

        let snapshot = try await executor.run(
            plan: HomeIngestionPlan(
                request: .init(
                    trigger: .remoteHotAlertReceived,
                    locationContext: context,
                    remoteAlertContext: .init(alertID: Watch.sampleWatchRows[1].id)
                )
            )
        )
        let projection = try #require(await projectionStore.projection(for: context))

        #expect(projection.activeAlerts == [originalAlert])
        #expect(projection.activeMesos == [originalMeso])
        #expect(projection.lastHotAlertsLoadAt == priorLoadAt)
        #expect(snapshot.freshness.lastHotFeedSyncAt == nil)
    }

    @Test("merged manual remote-alert refresh invalidates freshness when location alerts fail")
    func mergedManualRemoteAlertRefresh_requiresLocationAlertAcceptance() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider()
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: projectionStore,
                widgetSnapshotRefresher: nil
            )
        )
        let manualPlan = HomeIngestionPlan(
            request: .init(trigger: .manualRefresh, locationContext: context)
        )
        let baseline = try await executor.run(plan: manualPlan)
        #expect(baseline.freshness.lastHotFeedSyncAt != nil)

        await alerts.setLocationSyncOutcome(.failed)
        var mergedPlan = manualPlan
        mergedPlan.merge(
            with: HomeIngestionPlan(
                request: .init(
                    trigger: .remoteHotAlertReceived,
                    remoteAlertContext: .init(alertID: Watch.sampleWatchRows[1].id)
                )
            )
        )
        let refreshed = try await executor.run(plan: mergedPlan)

        #expect(refreshed.freshness.lastHotFeedSyncAt == nil)
    }

    @Test("slow-product providers overlap, join, and preserve map outcome")
    func slowProductSync_overlapsProvidersAndPreservesMapOutcome() async throws {
        let context = makeContext()
        let mapGate = AsyncGate()
        let outlookGate = AsyncGate()
        let spc = FakeSpcProvider(
            mapSyncGate: mapGate,
            convectiveOutlookGate: outlookGate,
            mapSyncOutcome: .accepted
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let recorder = IngestionProgressRecorder()
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )
        var plan = HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
        plan.merge(with: .init(request: .init(trigger: .foregroundActivate)))
        plan.lanes = [.slowProducts]
        plan.forcedLanes = [.slowProducts]
        #expect(plan.provenance.contains(.background))
        #expect(plan.executionClass == .foreground)
        let task = Task {
            try await executor.run(
                plan: plan,
                progress: .init(
                    markHotAlertsCompleted: {},
                    report: { event in
                        if case .completed(.lane(.slowProducts, _)) = event {
                            await recorder.recordSlowLaneCompletion()
                        }
                    }
                )
            )
        }

        let slowProvidersStarted = await waitUntil {
            let mapStarted = await spc.syncMapProductsCount() == 1
            let outlookStarted = await spc.syncConvectiveOutlooksCount() == 1
            return mapStarted && outlookStarted
        }
        #expect(slowProvidersStarted)
        let slowLaneCompletedBeforeRelease = await recorder.isSlowLaneCompleted()
        #expect(slowLaneCompletedBeforeRelease == false)
        await mapGate.open()
        let slowLaneCompletedAfterMapRelease = await recorder.isSlowLaneCompleted()
        #expect(slowLaneCompletedAfterMapRelease == false)
        await outlookGate.open()
        let snapshot = try await task.value

        #expect(snapshot.refreshKey == context.refreshKey)
        let slowLaneCompleted = await recorder.isSlowLaneCompleted()
        #expect(slowLaneCompleted)
        let slowSpcModes = await spc.observedHTTPModes()
        #expect(slowSpcModes == [.foreground, .foreground])
    }

    @Test("slow-product freshness retries only the failed feed and skips fresh feeds independently")
    func slowProductFreshness_retriesOnlyFailedFeed() async throws {
        let context = makeContext()
        let spc = FakeSpcProvider(mapSyncOutcome: .accepted, outlookSyncOutcome: .failed)
        let executor = makeSlowProductExecutor(spc: spc, context: context)
        let forcedPlan = slowProductPlan(forced: true)

        _ = try await executor.run(plan: forcedPlan)
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)

        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 2)

        await spc.configureOutlookSync(outcome: .revalidated)
        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 3)

        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 3)
    }

    @Test("slow-product freshness retries failed maps while skipping a fresh outlook")
    func slowProductFreshness_retriesFailedMaps() async throws {
        let context = makeContext()
        let spc = FakeSpcProvider(mapSyncOutcome: .failed, outlookSyncOutcome: .accepted)
        let executor = makeSlowProductExecutor(spc: spc, context: context)

        _ = try await executor.run(plan: slowProductPlan(forced: true))
        _ = try await executor.run(plan: slowProductPlan())

        #expect(await spc.syncMapProductsCount() == 2)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)
    }

    @Test("failed map sync retains accepted risk while an accepted outlook remains available")
    func slowProductRefresh_failedMapsRetainAcceptedRiskAndPublishOutlook() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousLoad = Date(timeIntervalSince1970: 200)
        _ = try await projectionStore.updateWeather(sampleWeather(), for: context, loadedAt: previousLoad)
        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            convectiveSource: testMapSource(revision: 1),
            fireSource: testMapSource(revision: 1),
            for: context,
            loadedAt: previousLoad
        )
        let cached = try #require(await projectionStore.projection(for: context))
        let outlooks = sampleOutlooks()
        let spc = FakeSpcProvider(
            outlooks: outlooks,
            mapSyncOutcome: .failed,
            outlookSyncOutcome: .accepted,
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let executor = HomeIngestionExecutor(environment: .init(
            logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
            spcSync: spc,
            arcusAlertSync: alerts,
            weatherClient: FakeWeatherClient(),
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
            snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
            projectionStore: projectionStore,
            widgetSnapshotRefresher: nil
        ))

        let snapshot = try await executor.run(plan: slowProductPlan(forced: true))
        let persisted = try #require(await projectionStore.projection(for: context))
        let visible = HomeVisibleRevision.derive(
            previous: HomeVisibleRevision.derive(previous: nil, observed: cached, projectionKey: cached.projectionKey),
            observed: persisted,
            projectionKey: persisted.projectionKey
        )

        #expect(snapshot.stormRisk == .slight)
        #expect(snapshot.severeRisk == .tornado(probability: 0.15))
        #expect(snapshot.fireRisk == .critical)
        #expect(snapshot.outlooks == outlooks)
        #expect(snapshot.freshness.lastMapProductSyncAt == nil)
        #expect(snapshot.freshness.lastOutlookSyncAt != nil)
        #expect(persisted.lastSlowProductsLoadAt == previousLoad)
        #expect(visible?.core == cached)

        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 2)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)
    }

    @Test("forced slow refresh invokes both fresh feeds")
    func forcedSlowProductRefresh_invokesBothFeeds() async throws {
        let context = makeContext()
        let spc = FakeSpcProvider()
        let executor = makeSlowProductExecutor(spc: spc, context: context)

        _ = try await executor.run(plan: slowProductPlan(forced: true))
        _ = try await executor.run(plan: slowProductPlan(forced: true))

        #expect(await spc.syncMapProductsCount() == 2)
        #expect(await spc.syncConvectiveOutlooksCount() == 2)
    }

    @Test("reopened slow feed state admits maps and outlook independently")
    func slowProductAdmission_reopenedStateMatrix() async throws {
        let context = makeContext()
        let now = Date()
        let recent = now.addingTimeInterval(-60)
        let expired = now.addingTimeInterval(-20 * 60)
        let cases: [(name: String, convective: Date?, fire: Date?, outlook: Date?, maps: Int, outlooks: Int)] = [
            ("all fresh", recent, recent, recent, 0, 0),
            ("maps expired", expired, expired, recent, 1, 0),
            ("outlook expired", recent, recent, expired, 0, 1),
            ("both expired", expired, expired, expired, 1, 1),
            ("one map domain missing", recent, nil, recent, 1, 0)
        ]

        for entry in cases {
            let directory = try makeFeedStateDirectory()
            let store = FeedStateStore(directoryURL: directory)
            if let date = entry.convective {
                _ = try await store.update(.init(
                    feedID: "spc.map.convective", attemptedAt: date, canonicalAcceptedAt: date,
                    transportSource: .live
                ))
            }
            if let date = entry.fire {
                _ = try await store.update(.init(
                    feedID: "spc.map.fire", attemptedAt: date, canonicalAcceptedAt: date,
                    transportSource: .live
                ))
            }
            if let date = entry.outlook {
                _ = try await store.update(.init(
                    feedID: "spc.outlook", attemptedAt: date, canonicalAcceptedAt: date,
                    transportSource: .live
                ))
            }

            let spc = FakeSpcProvider()
            let executor = makeSlowProductExecutor(
                spc: spc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
            )
            _ = try await executor.run(plan: slowProductPlan())
            #expect(await spc.syncMapProductsCount() == entry.maps, "\(entry.name)")
            #expect(await spc.syncConvectiveOutlooksCount() == entry.outlooks, "\(entry.name)")
        }
    }

    @Test("failed slow feeds remain due after the other feed succeeds across reopen")
    func slowProductAdmission_partialFailureRetriesAfterReopen() async throws {
        let context = makeContext()
        let acceptedAt = Date().addingTimeInterval(-60)
        for failedFeed in ["map", "outlook"] {
            let directory = try makeFeedStateDirectory()
            let store = FeedStateStore(directoryURL: directory)
            for feedID in ["spc.map.convective", "spc.map.fire", "spc.outlook"] {
                _ = try await store.update(.init(
                    feedID: feedID, attemptedAt: acceptedAt, canonicalAcceptedAt: acceptedAt,
                    transportSource: .live
                ))
            }
            let failureID = failedFeed == "map" ? "spc.map.fire" : "spc.outlook"
            _ = try await store.update(.init(
                feedID: failureID, attemptedAt: Date(), failure: .transport
            ))

            let spc = FakeSpcProvider()
            let executor = makeSlowProductExecutor(
                spc: spc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
            )
            _ = try await executor.run(plan: slowProductPlan())
            #expect(await spc.syncMapProductsCount() == (failedFeed == "map" ? 1 : 0))
            #expect(await spc.syncConvectiveOutlooksCount() == (failedFeed == "outlook" ? 1 : 0))

            let retrySpc = FakeSpcProvider()
            let reopened = makeSlowProductExecutor(
                spc: retrySpc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
            )
            _ = try await reopened.run(plan: slowProductPlan())
            #expect(await retrySpc.syncMapProductsCount() == (failedFeed == "map" ? 1 : 0))
            #expect(await retrySpc.syncConvectiveOutlooksCount() == (failedFeed == "outlook" ? 1 : 0))
        }
    }

    @Test("forced slow refresh attempts both feeds with fresh durable state")
    func slowProductAdmission_forcedBothAfterReopen() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let store = FeedStateStore(directoryURL: directory)
        let acceptedAt = Date().addingTimeInterval(-60)
        for feedID in ["spc.map.convective", "spc.map.fire", "spc.outlook"] {
            _ = try await store.update(.init(
                feedID: feedID, attemptedAt: acceptedAt, canonicalAcceptedAt: acceptedAt,
                transportSource: .live
            ))
        }
        let spc = FakeSpcProvider()
        let executor = makeSlowProductExecutor(
            spc: spc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await executor.run(plan: slowProductPlan(forced: true))
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)
    }

    @Test("noncanonical slow attempts remain due after reopen")
    func slowProductAdmission_fallbackAndCancellationRetry() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let store = FeedStateStore(directoryURL: directory)
        let acceptedAt = Date().addingTimeInterval(-60)
        for feedID in ["spc.map.convective", "spc.map.fire", "spc.outlook"] {
            _ = try await store.update(.init(
                feedID: feedID, attemptedAt: acceptedAt, canonicalAcceptedAt: acceptedAt,
                transportSource: .live
            ))
        }
        _ = try await store.update(.init(
            feedID: "spc.map.fire", attemptedAt: Date(), failure: .cancelled
        ))
        _ = try await store.update(.init(
            feedID: "spc.outlook", attemptedAt: Date(), transportSource: .localCache
        ))

        let spc = FakeSpcProvider()
        let executor = makeSlowProductExecutor(
            spc: spc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)
    }

    @Test("future dated slow state fails open for admission")
    func slowProductAdmission_futureRecordRetries() async throws {
        let context = makeContext()
        let directory = try makeFeedStateDirectory()
        let future = Date().addingTimeInterval(60)
        let store = FeedStateStore(directoryURL: directory, nowProvider: { future })
        _ = try await store.update(.init(
            feedID: "spc.outlook", attemptedAt: future, canonicalAcceptedAt: future,
            transportSource: .live
        ))

        let spc = FakeSpcProvider()
        let executor = makeSlowProductExecutor(
            spc: spc, context: context, feedStateStore: FeedStateStore(directoryURL: directory)
        )
        _ = try await executor.run(plan: slowProductPlan())
        #expect(await spc.syncMapProductsCount() == 1)
        #expect(await spc.syncConvectiveOutlooksCount() == 1)
    }

    @Test("cancelling a hot sync joins the cancelled alert provider")
    func hotAlertSync_cancellationJoinsAlertProvider() async throws {
        let context = makeContext()
        let alertGate = AsyncGate()
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider(syncGate: alertGate)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )
        let task = Task {
            try await executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: .sessionTick)),
                progress: .none
            )
        }

        let providersStarted = await waitUntil {
            let alertStarted = await alerts.syncCount() == 1
            return alertStarted
        }
        #expect(providersStarted)
        task.cancel()
        await alertGate.open()
        _ = try await task.value

        let spcCancellationCount = await spc.cancelledSyncCount()
        let alertCancellationCount = await alerts.cancelledSyncCount()
        #expect(spcCancellationCount == 0)
        #expect(alertCancellationCount == 1)
    }

    @Test("failed slow-product sync preserves projection, widgets, and retry cadence")
    func slowProductRefresh_failedSyncPreservesProjectionWidgetsAndRetryCadence() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousTimestamp = Date(timeIntervalSince1970: 200)
        let widgetRecorder = RecordingWidgetSnapshotRefresher()

        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            for: context,
            loadedAt: previousTimestamp
        )

        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .failed,
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let weather = FakeWeatherClient()
        let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let projection = try #require(await projectionStore.projection(for: context))
        #expect(projection.stormRisk == .slight)
        #expect(projection.severeRisk == .tornado(probability: 0.15))
        #expect(projection.fireRisk == .critical)
        #expect(projection.lastSlowProductsLoadAt == previousTimestamp)
        #expect(widgetRecorder.refreshCallCount() == 0)
        #expect(await spc.syncMapProductsCount() == 2)
    }

    @Test("accepted slow-product all-clear updates projection and refreshes widgets")
    func slowProductRefresh_acceptedAllClearUpdatesProjectionAndWidgets() async throws {
        let container = try TestStore.container(for: [HomeProjection.self])
        let projectionStore = HomeProjectionStore(modelContainer: container)
        let context = makeContext()
        let previousTimestamp = Date(timeIntervalSince1970: 200)
        let widgetRecorder = RecordingWidgetSnapshotRefresher()

        _ = try await projectionStore.updateSlowProducts(
            stormRisk: .slight,
            severeRisk: .tornado(probability: 0.15),
            fireRisk: .critical,
            for: context,
            loadedAt: previousTimestamp
        )

        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let spc = FakeSpcProvider(
            activeMesos: [],
            outlooks: sampleOutlooks(),
            mapSyncOutcome: .accepted,
            stormRiskValue: .allClear,
            severeRiskValue: .allClear,
            fireRiskValue: .clear
        )
        let alerts = FakeAlertProvider(activeAlerts: [])
        let weather = FakeWeatherClient()
        let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: projectionStore,
                widgetSnapshotRefresher: widgetRecorder
            )
        )
        _ = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
            progress: .none
        )

        let projection = try #require(await projectionStore.projection(for: context))
        #expect(projection.stormRisk == .allClear)
        #expect(projection.severeRisk == .allClear)
        #expect(projection.fireRisk == .clear)
        #expect(projection.lastSlowProductsLoadAt != previousTimestamp)
        #expect(widgetRecorder.refreshCallCount() == 1)
        #expect(widgetRecorder.lastInput()?.stormRisk == .allClear)
        #expect(widgetRecorder.lastInput()?.severeRisk == .allClear)
        // The regional compatibility value has no committed Fire point or validity window.
        #expect(widgetRecorder.lastInput()?.fireRisk == nil)
    }

    @Test("prime success followed by full failure does not resolve the location scope")
    func primeSuccessFullFailure_doesNotResolveLocationScope() async {
        let originalContext = makeContext(timestamp: 100)
        let changedContext = makeContext(timestamp: 200)
        let successSnapshot = HomeSnapshot(
            locationSnapshot: originalContext.snapshot,
            refreshKey: originalContext.refreshKey,
            stormRisk: .enhanced,
            severeRisk: .hail(probability: 0.30),
            fireRisk: .elevated,
            outlooks: sampleOutlooks(),
            latestOutlook: sampleOutlooks().first
        )
        let coordinator = RecordingHomeIngestionCoordinator(
            results: [
                .success(successSnapshot),
                .failure(TestFailure.failedRead)
            ]
        )
        let locationSession = FakeLocationSession(currentContext: originalContext, preparedContext: originalContext)
        let pipeline = HomeRefreshPipeline()
        let environment = makeEnvironment(coordinator: coordinator, locationSession: locationSession)

        await pipeline.handleScenePhaseChange(.active, environment: environment)
        await pipeline.waitForIdle()

        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)

        locationSession.currentContext = changedContext
        await pipeline.enqueueRefresh(.contextChanged, environment: environment)
        await pipeline.waitForIdle()

        #expect(pipeline.lastResolvedLocationScopedRefreshKey == nil)
    }

    @Test("manual outlook refresh only touches outlook sync and query paths")
    func refreshOutlooksManually_onlyTouchesOutlookPaths() async {
        let coordinator = RecordingHomeIngestionCoordinator()
        let spc = FakeSpcProvider(outlooks: sampleOutlooks())
        let locationSession = FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
        let pipeline = HomeRefreshPipeline()

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: spc,
                coordinator: coordinator,
                locationSession: locationSession
            )
        )

        #expect(await spc.syncConvectiveOutlooksCount() == 1)
        #expect(await spc.outlookQueryCount() == 1)
        #expect(await spc.syncMapProductsCount() == 0)
        #expect(await spc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await coordinator.requestCount() == 0)
        #expect(pipeline.outlooks.map(\.title) == sampleOutlooks().map(\.title))
        #expect(pipeline.outlook?.title == "Day 2 Convective Outlook")
        #expect(pipeline.outlookRefreshStatus == .success(hasContent: true))
    }

    @Test("manual outlook refresh accepts revalidated transport")
    func refreshOutlooksManually_revalidatedTransportRefreshesOutlooks() async {
        let spc = FakeSpcProvider(
            outlooks: sampleOutlooks(),
            outlookSyncOutcome: .revalidated
        )
        let pipeline = HomeRefreshPipeline()

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: spc,
                locationSession: FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
            )
        )

        #expect(await spc.outlookQueryCount() == 1)
        #expect(pipeline.outlookRefreshStatus == .success(hasContent: true))
    }

    @Test("manual outlook failure and rejection retain accepted cache and report failure", arguments: [
        SpcOutlookSyncOutcome.failed,
        .rejected
    ])
    func refreshOutlooksManually_nonAcceptedOutcomeRetainsCachedOutlooks(
        outcome: SpcOutlookSyncOutcome
    ) async {
        let cachedOutlooks = sampleOutlooks()
        let spc = FakeSpcProvider(outlooks: [], outlookSyncOutcome: outcome)
        let pipeline = HomeRefreshPipeline(
            initialOutlooks: cachedOutlooks,
            initialOutlook: cachedOutlooks.last
        )

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: spc,
                locationSession: FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
            )
        )

        #expect(await spc.syncConvectiveOutlooksCount() == 1)
        #expect(await spc.outlookQueryCount() == 0)
        #expect(pipeline.outlooks.map(\.title) == cachedOutlooks.map(\.title))
        #expect(pipeline.outlook?.title == cachedOutlooks.last?.title)
        #expect(pipeline.outlookRefreshStatus == .failed)
    }

    @Test("manual outlook query failure retains accepted cache and reports failure")
    func refreshOutlooksManually_acceptedSyncWithQueryFailureRetainsCachedOutlooks() async {
        let cachedOutlooks = sampleOutlooks()
        let coordinator = RecordingHomeIngestionCoordinator()
        let spc = FakeSpcProvider(outlookReadError: TestFailure.failedRead)
        let pipeline = HomeRefreshPipeline(
            initialOutlooks: cachedOutlooks,
            initialOutlook: cachedOutlooks.last
        )

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: spc,
                coordinator: coordinator,
                locationSession: FakeLocationSession(currentContext: makeContext(), preparedContext: makeContext())
            )
        )

        #expect(await spc.syncConvectiveOutlooksCount() == 1)
        #expect(await spc.outlookQueryCount() == 1)
        #expect(await spc.syncMapProductsCount() == 0)
        #expect(await spc.syncMesoscaleDiscussionsCount() == 0)
        #expect(await coordinator.requestCount() == 0)
        #expect(pipeline.outlooks.map(\.title) == cachedOutlooks.map(\.title))
        #expect(pipeline.outlook?.title == cachedOutlooks.last?.title)
        #expect(pipeline.outlookRefreshStatus == .failed)
    }

    @Test("manual outlook failure retains a previously accepted empty result")
    func refreshOutlooksManually_failureRetainsAcceptedEmpty() async {
        let context = makeContext()
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: FakeSpcProvider(outlooks: []),
                locationSession: locationSession
            )
        )
        #expect(pipeline.outlookRefreshStatus == .success(hasContent: false))
        #expect(pipeline.hasAcceptedEmptyOutlookSnapshot)

        await pipeline.refreshOutlooksManually(
            environment: makeEnvironment(
                spc: FakeSpcProvider(outlooks: [], outlookSyncOutcome: .failed),
                locationSession: locationSession
            )
        )
        #expect(pipeline.outlookRefreshStatus == .failed)
        #expect(pipeline.hasAcceptedEmptyOutlookSnapshot)
        #expect(pipeline.outlooks.isEmpty)
    }

    @Test("foreground outlook refresh marks empty results as completed")
    func foregroundOutlookRefresh_marksEmptyResultsAsCompleted() async {
        let context = makeContext()
        let spc = FakeSpcProvider(outlooks: [])
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.handleScenePhaseChange(
            .active,
            environment: makeEnvironment(
                spc: spc,
                locationSession: locationSession
            )
        )
        await pipeline.waitForIdle()

        #expect(pipeline.outlooks.isEmpty)
        #expect(pipeline.outlook == nil)
        #expect(pipeline.outlookRefreshStatus == .success(hasContent: false))
    }

    @Test("rejected foreground outlook empty does not become accepted empty")
    func foregroundOutlookRefresh_rejectedEmptyIsUnavailable() async {
        let context = makeContext()
        let spc = FakeSpcProvider(outlooks: [], outlookSyncOutcome: .rejected)
        let locationSession = FakeLocationSession(currentContext: context, preparedContext: context)
        let pipeline = HomeRefreshPipeline()

        await pipeline.handleScenePhaseChange(
            .active,
            environment: makeEnvironment(spc: spc, locationSession: locationSession)
        )
        await pipeline.waitForIdle()

        #expect(pipeline.outlooks.isEmpty)
        #expect(pipeline.outlookRefreshStatus == .failed)
        #expect(pipeline.hasAcceptedEmptyOutlookSnapshot == false)
    }

    @Test("background location change resolves from latest accepted snapshot instead of stale current context")
    func backgroundLocationChange_resolvesLatestAcceptedSnapshot() async throws {
        let oldSnapshot = LocationSnapshot(
            coordinates: .init(latitude: 39.75, longitude: -104.44),
            timestamp: Date(timeIntervalSince1970: 100),
            accuracy: 25,
            placemarkSummary: "Bennett, CO",
            h3Cell: 111_111
        )
        let oldGrid = GridPointSnapshot(
            nwsId: "BOU/10,20",
            latitude: oldSnapshot.coordinates.latitude,
            longitude: oldSnapshot.coordinates.longitude,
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
        let oldContext = LocationContext(snapshot: oldSnapshot, h3Cell: 111_111, grid: oldGrid)

        let freshSnapshot = LocationSnapshot(
            coordinates: .init(latitude: 40.01, longitude: -104.10),
            timestamp: Date(timeIntervalSince1970: 200),
            accuracy: 20,
            placemarkSummary: "Weld County, CO",
            h3Cell: 222_222
        )
        let freshGrid = GridPointSnapshot(
            nwsId: "BOU/22,30",
            latitude: freshSnapshot.coordinates.latitude,
            longitude: freshSnapshot.coordinates.longitude,
            gridId: "BOU",
            gridX: 22,
            gridY: 30,
            forecastURL: nil,
            forecastHourlyURL: nil,
            forecastGridDataURL: nil,
            observationStationsURL: nil,
            city: "Brighton",
            state: "CO",
            timeZoneId: "America/Denver",
            radarStationId: nil,
            forecastZone: "COZ040",
            countyCode: "COC123",
            fireZone: "COZ250",
            countyLabel: "Weld",
            fireZoneLabel: "Northeast Plains"
        )
        let freshContext = LocationContext(snapshot: freshSnapshot, h3Cell: 222_222, grid: freshGrid)

        let locationSession = FakeLocationSession(currentContext: oldContext, preparedContext: freshContext)
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider()
        let weather = FakeWeatherClient()
        let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )

        let snapshot = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .backgroundLocationChange))
        )

        #expect(locationSession.prepareCalls.count == 1)
        #expect(
            locationSession.prepareCalls[0] == .init(
                requiresFreshLocation: false,
                showsAuthorizationPrompt: false,
                uploadSource: .backgroundLocationChange,
                uploadReason: .locationChanged
            )
        )
        #expect(snapshot.locationSnapshot == freshContext.snapshot)
        #expect(snapshot.refreshKey == freshContext.refreshKey)
    }

    @Test("ingestion trigger location preparation carries deterministic upload source and reason")
    func ingestionTrigger_locationPreparationCarriesExpectedUploadSourceAndReason() async throws {
        let cases: [(HomeRefreshTrigger, LocationUploadSource, LocationUploadReason)] = [
            (.foregroundActivate, .foregroundActivate, .locationResolved),
            (.manualRefresh, .manualRefresh, .locationResolved),
            (.foregroundLocationChange, .foregroundLocationChange, .locationChanged),
            (.backgroundRefresh, .backgroundRefresh, .locationResolved),
            (.backgroundLocationChange, .backgroundLocationChange, .locationChanged)
        ]

        for testCase in cases {
            let locationSession = FakeLocationSession(currentContext: nil, preparedContext: makeContext())
            let spc = FakeSpcProvider()
            let alerts = FakeAlertProvider()
            let weather = FakeWeatherClient()
            let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
            let executor = HomeIngestionExecutor(
                environment: .init(
                    logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                    spcSync: spc,
                    arcusAlertSync: alerts,
                    weatherClient: weather,
                    locationSession: locationSession,
                    snapshotStore: snapshotStore,
                    projectionStore: nil,
                    widgetSnapshotRefresher: nil
                )
            )

            _ = try await executor.run(
                plan: HomeIngestionPlan(request: .init(trigger: testCase.0))
            )

            let prepareCall = try #require(locationSession.prepareCalls.first)
            #expect(prepareCall.uploadSource == testCase.1)
            #expect(prepareCall.uploadReason == testCase.2)
        }
    }

    @Test("session tick continues reusing current prepared context")
    func sessionTick_reusesCurrentPreparedContext() async throws {
        let currentContext = makeContext(timestamp: 100)
        let newerPreparedContext = makeContext(timestamp: 200)
        let locationSession = FakeLocationSession(currentContext: currentContext, preparedContext: newerPreparedContext)
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider()
        let weather = FakeWeatherClient()
        let snapshotStore = HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )

        let snapshot = try await executor.run(
            plan: HomeIngestionPlan(request: .init(trigger: .sessionTick))
        )

        #expect(locationSession.prepareCalls.isEmpty)
        #expect(snapshot.locationSnapshot == currentContext.snapshot)
        #expect(snapshot.refreshKey == currentContext.refreshKey)
    }

    @Test("only a standalone scheduled refresh uses durable-context preparation")
    func scheduledLocationPreparationPreservesMergedForegroundSemantics() async throws {
        let scheduled = HomeIngestionPlan(request: .init(trigger: .backgroundRefresh))
        let remote = HomeIngestionPlan(request: .init(trigger: .remoteHotAlertReceived))
        let foregroundMerged = scheduled.merged(with: .init(request: .init(trigger: .foregroundActivate)))
        let manualMerged = scheduled.merged(with: .init(request: .init(trigger: .manualRefresh)))

        #expect(scheduled.isScheduledBackgroundRefresh)
        #expect(remote.isScheduledBackgroundRefresh == false)
        #expect(foregroundMerged.isScheduledBackgroundRefresh == false)
        #expect(manualMerged.isScheduledBackgroundRefresh == false)
        #expect(scheduled.executionClass == .background)
        #expect(remote.executionClass == .background)
        #expect(foregroundMerged.executionClass == .foreground)
        #expect(manualMerged.executionClass == .foreground)

        for testCase in [scheduled, remote, foregroundMerged, manualMerged] {
            let locationSession = FakeLocationSession(currentContext: nil, preparedContext: makeContext())
            let spc = FakeSpcProvider()
            let alerts = FakeAlertProvider()
            let executor = HomeIngestionExecutor(
                environment: .init(
                    logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                    spcSync: spc,
                    arcusAlertSync: alerts,
                    weatherClient: FakeWeatherClient(),
                    locationSession: locationSession,
                    snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                    projectionStore: nil,
                    widgetSnapshotRefresher: nil
                )
            )

            _ = try await executor.run(plan: testCase)

            #expect(locationSession.scheduledPrepareCallCount == (testCase.isScheduledBackgroundRefresh ? 1 : 0))
            #expect(locationSession.prepareCalls.count == 1)
        }
    }

    private func makeEnvironment(
        spc: FakeSpcProvider = FakeSpcProvider(),
        alerts: FakeAlertProvider = FakeAlertProvider(),
        weather: FakeWeatherClient = FakeWeatherClient(),
        coordinator: (any HomeIngestionCoordinating)? = nil,
        locationSession: FakeLocationSession,
        homeProjectionStore: HomeProjectionStore? = nil
    ) -> HomeRefreshPipeline.Environment {
        .init(
            logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
            sync: spc,
            outlooks: spc,
            coordinator: coordinator ?? makeCoordinator(
                spc: spc,
                alerts: alerts,
                weather: weather,
                locationSession: locationSession,
                homeProjectionStore: homeProjectionStore
            ),
            locationSession: locationSession
        )
    }

    private func makeSlowProductExecutor(
        spc: FakeSpcProvider,
        context: LocationContext,
        feedStateStore: FeedStateStore? = nil
    ) -> HomeIngestionExecutor {
        let alerts = FakeAlertProvider()
        return HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: nil,
                feedStateStore: feedStateStore,
                widgetSnapshotRefresher: nil
            )
        )
    }

    private func makeHotExecutor(
        spc: FakeSpcProvider,
        alerts: FakeAlertProvider,
        context: LocationContext,
        projectionStore: HomeProjectionStore,
        feedStateStore: FeedStateStore
    ) -> HomeIngestionExecutor {
        HomeIngestionExecutor(environment: .init(
            logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
            spcSync: spc,
            arcusAlertSync: alerts,
            weatherClient: FakeWeatherClient(),
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
            snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
            projectionStore: projectionStore,
            feedStateStore: feedStateStore,
            widgetSnapshotRefresher: nil
        ))
    }

    private func makeWeatherExecutor(
        weather: FakeWeatherClient,
        context: LocationContext,
        projectionStore: HomeProjectionStore,
        feedStateStore: FeedStateStore,
        snapshotStore: (any HomeSnapshotReading)? = nil
    ) -> HomeIngestionExecutor {
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider()
        return HomeIngestionExecutor(environment: .init(
            logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
            spcSync: spc,
            arcusAlertSync: alerts,
            weatherClient: weather,
            locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
            snapshotStore: snapshotStore ?? HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
            projectionStore: projectionStore,
            feedStateStore: feedStateStore,
            widgetSnapshotRefresher: nil
        ))
    }

    private func weatherPlan(for context: LocationContext, forced: Bool = false) -> HomeIngestionPlan {
        var plan = HomeIngestionPlan(request: .init(trigger: .sessionTick, locationContext: context))
        plan.lanes = [.weather]
        plan.forcedLanes = forced ? [.weather] : []
        return plan
    }

    private func makeFeedStateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomeHotAdmissionTests")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func slowProductPlan(forced: Bool = false) -> HomeIngestionPlan {
        var plan = HomeIngestionPlan(request: .init(trigger: .sessionTick))
        plan.lanes = [.slowProducts]
        plan.forcedLanes = forced ? [.slowProducts] : []
        return plan
    }

    fileprivate func makeCoordinator(
        spc: FakeSpcProvider,
        alerts: any ArcusAlertSyncing & ArcusAlertQuerying,
        weather: FakeWeatherClient,
        locationSession: FakeLocationSession,
        homeProjectionStore: HomeProjectionStore?,
        feedStateStore: FeedStateStore? = nil,
        wssi: WSSIForeground? = nil
    ) -> any HomeIngestionCoordinating {
        let snapshotStore = HomeSnapshotStore(
            spcRisk: spc,
            spcOutlook: spc,
            arcusAlerts: alerts,
            arcusMesos: spc
        )
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: weather,
                locationSession: locationSession,
                snapshotStore: snapshotStore,
                projectionStore: homeProjectionStore,
                feedStateStore: feedStateStore,
                widgetSnapshotRefresher: nil,
                wssi: wssi
            )
        )
        return HomeIngestionCoordinator(executor: executor)
    }

    fileprivate func makeContext(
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

    private func sampleWeather() -> SummaryWeather {
        SummaryWeather(
            temperature: .init(value: 72, unit: .fahrenheit),
            symbolName: "sun.max.fill",
            conditionText: "Clear",
            asOf: Date(timeIntervalSince1970: 200),
            dewPoint: .init(value: 54, unit: .fahrenheit),
            humidity: 0.45,
            windSpeed: .init(value: 15, unit: .milesPerHour),
            windGust: .init(value: 24, unit: .milesPerHour),
            windDirection: "NW",
            pressure: .init(value: 29.92, unit: .inchesOfMercury),
            pressureTrend: "steady"
        )
    }

    private func makeAirQualityResponse(aqi: Int) throws -> AirQualityCurrentResponse {
        let json = """
        {"aqi":\(aqi),"category":{"identifier":3,"name":"Unhealthy for Sensitive Groups"},"primaryPollutant":"PM2.5","observedAt":"2026-07-12T21:00:00Z","sourceIdentifier":"airnow"}
        """
        return try DecoderFactory.iso8601.decode(AirQualityCurrentResponse.self, from: Data(json.utf8))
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

    private func makeUpdatedMeso(from original: MdDTO, summary: String) -> MdDTO {
        MdDTO(
            number: original.number,
            title: original.title,
            link: original.link,
            issued: original.issued,
            validStart: original.validStart,
            validEnd: original.validEnd,
            areasAffected: original.areasAffected,
            summary: summary,
            concerning: original.concerning,
            watchProbability: original.watchProbabilityText,
            threats: original.threats,
            coordinates: original.coordinates
        )
    }

    fileprivate func sampleOutlooks() -> [ConvectiveOutlookDTO] {
        [
            ConvectiveOutlookDTO(
                title: "Day 1 Convective Outlook",
                link: URL(string: "https://example.com/day1")!,
                published: Date(timeIntervalSince1970: 100),
                summary: "Earlier outlook",
                fullText: "Earlier full text",
                day: 1,
                riskLevel: "SLGT",
                issued: Date(timeIntervalSince1970: 100),
                validUntil: Date(timeIntervalSince1970: 500)
            ),
            ConvectiveOutlookDTO(
                title: "Day 2 Convective Outlook",
                link: URL(string: "https://example.com/day2")!,
                published: Date(timeIntervalSince1970: 200),
                summary: "Latest outlook",
                fullText: "Latest full text",
                day: 2,
                riskLevel: "ENH",
                issued: Date(timeIntervalSince1970: 200),
                validUntil: Date(timeIntervalSince1970: 600)
            )
        ]
    }

    @Test("background deadline exhaustion from a nonthrowing sync fails the executor")
    func backgroundDeadlineExhaustionFromNonthrowingSyncFailsExecutor() async {
        let context = makeContext()
        let spc = FakeSpcProvider()
        let alerts = FakeAlertProvider(activeAlerts: [], marksBackgroundDeadlineDuringSync: true)
        let executor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "HomeRefreshPipelineTests"),
                spcSync: spc,
                arcusAlertSync: alerts,
                weatherClient: FakeWeatherClient(),
                locationSession: FakeLocationSession(currentContext: context, preparedContext: context),
                snapshotStore: HomeSnapshotStore(spcRisk: spc, spcOutlook: spc, arcusAlerts: alerts, arcusMesos: spc),
                projectionStore: nil,
                widgetSnapshotRefresher: nil
            )
        )
        let budget = BackgroundRefreshExecutionContext(budget: .standard(start: ContinuousClock().now))

        await #expect(throws: CancellationError.self) {
            try await BackgroundRefreshExecutionContext.$current.withValue(budget) {
                try await executor.run(
                    plan: HomeIngestionPlan(request: .init(trigger: .backgroundRefresh)),
                    progress: .none
                )
            }
        }
    }
}

private actor FireComparisonNotificationSender: NotificationSending {
    private(set) var attempts: [String] = []

    func send(title: String, body: String, subtitle: String, id: String) async -> Bool {
        attempts.append(id)
        return attempts.count > 1
    }
}

private struct DisabledFireTestNotifications: NotificationSending, NotificationSettingsProviding {
    func send(title: String, body: String, subtitle: String, id: String) async -> Bool { false }

    func current() async -> NotificationSettings {
        .init(morningSummariesEnabled: false, mesoNotificationsEnabled: false, riskChangeNotificationsEnabled: false)
    }
}

private actor FireDeliveryRecorder {
    private(set) var assessments: [FirePointAssessment] = []

    func record(_ assessment: FirePointAssessment) {
        assessments.append(assessment)
    }
}

private actor PipelinePublicationRecorder {
    private var publications: [HomeIngestionPublication] = []

    func append(_ publication: HomeIngestionPublication) {
        publications.append(publication)
    }

    func firstCore() -> HomeIngestionCorePublication? {
        for publication in publications {
            if case .core(let core) = publication.stage {
                return core
            }
        }
        return nil
    }
}

private actor RecordingHomeIngestionCoordinator: HomeIngestionCoordinating {
    private let snapshot: HomeSnapshot
    private var results: [Result<HomeSnapshot, Error>]
    private let runGate: AsyncGate?
    private let progressEvents: [HomeIngestionProgressEvent]
    private var submittedRequests: [HomeIngestionRequest] = []
    private var recordedProgressEvents: [HomeIngestionProgressEvent] = []

    init(
        snapshot: HomeSnapshot = .empty,
        results: [Result<HomeSnapshot, Error>] = [],
        runGate: AsyncGate? = nil,
        progressEvents: [HomeIngestionProgressEvent] = []
    ) {
        self.snapshot = snapshot
        self.results = results
        self.runGate = runGate
        self.progressEvents = progressEvents
    }

    func enqueue(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) {
        submittedRequests.append(
            HomeIngestionRequest(
                trigger: trigger,
                locationContext: locationContext,
                remoteAlertContext: remoteAlertContext
            )
        )
    }

    func enqueueAndWait(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) async throws -> HomeSnapshot {
        let request = HomeIngestionRequest(
            trigger: trigger,
            locationContext: locationContext,
            remoteAlertContext: remoteAlertContext
        )
        return try await enqueueAndWait(request)
    }

    func enqueue(_ request: HomeIngestionRequest) {
        submittedRequests.append(request)
    }

    func enqueueAndWait(_ request: HomeIngestionRequest) async throws -> HomeSnapshot {
        try await enqueueAndWait(request, progress: nil)
    }

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot {
        _ = publication
        submittedRequests.append(request)
        var progressSnapshot = HomeIngestionProgress(runID: UUID())
        for event in progressEvents {
            progressSnapshot.record(event)
            await progress?(progressSnapshot)
            recordedProgressEvents.append(event)
        }
        if let runGate {
            await runGate.wait()
        }
        if results.isEmpty == false {
            let result = results.removeFirst()
            return try result.get()
        }
        return snapshot
    }

    func requests() -> [HomeIngestionRequest] {
        submittedRequests
    }

    func requestCount() -> Int {
        submittedRequests.count
    }

    func progressHistory() -> [HomeIngestionProgressEvent] {
        recordedProgressEvents
    }
}

private enum TestError: Error {
    case failed
}

private actor SupersessionPipelineExecutor: HomeIngestionExecuting {
    private let contexts: [LocationContext]
    private let started: [AsyncGate]
    private let releases: [AsyncGate]
    private var plans: [HomeIngestionPlan] = []

    init(contexts: [LocationContext]) {
        self.contexts = contexts
        started = contexts.map { _ in AsyncGate() }
        releases = contexts.map { _ in AsyncGate() }
    }

    func run(plan: HomeIngestionPlan, progress: HomeIngestionRunProgress) async throws -> HomeSnapshot {
        let index = plans.count
        precondition(contexts.indices.contains(index), "Unexpected extra ingestion run")
        plans.append(plan)
        await started[index].open()
        await releases[index].wait()
        let context = contexts[index]
        return HomeSnapshot(locationContext: context, locationSnapshot: context.snapshot, refreshKey: context.refreshKey)
    }

    func waitForRun(_ index: Int) async { await started[index].wait() }
    func releaseRun(_ index: Int) async { await releases[index].open() }
    func executedPlans() -> [HomeIngestionPlan] { plans }
}

private actor SequencedHomeIngestionCoordinator: HomeIngestionCoordinating {
    private let snapshots: [HomeSnapshot]
    private let gates: [AsyncGate?]
    private var submittedRequests: [HomeIngestionRequest] = []

    init(
        snapshots: [HomeSnapshot],
        gates: [AsyncGate?]
    ) {
        self.snapshots = snapshots
        self.gates = gates
    }

    func enqueue(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) {
        submittedRequests.append(
            HomeIngestionRequest(
                trigger: trigger,
                locationContext: locationContext,
                remoteAlertContext: remoteAlertContext
            )
        )
    }

    func enqueueAndWait(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) async throws -> HomeSnapshot {
        let request = HomeIngestionRequest(
            trigger: trigger,
            locationContext: locationContext,
            remoteAlertContext: remoteAlertContext
        )
        return try await enqueueAndWait(request)
    }

    func enqueue(_ request: HomeIngestionRequest) {
        submittedRequests.append(request)
    }

    func enqueueAndWait(_ request: HomeIngestionRequest) async throws -> HomeSnapshot {
        try await enqueueAndWait(request, progress: nil)
    }

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot {
        _ = progress
        _ = publication
        submittedRequests.append(request)
        let index = submittedRequests.count - 1
        precondition(index < snapshots.count, "Test coordinator received more requests than snapshots")
        if index < gates.count, let gate = gates[index] {
            await gate.wait()
        }
        return snapshots[index]
    }

    func requestCount() -> Int {
        submittedRequests.count
    }

    func requests() -> [HomeIngestionRequest] {
        submittedRequests
    }
}

private actor ScriptedStagedHomeIngestionCoordinator: HomeIngestionCoordinating, HomeStormSetupManualRefreshing {
    struct Run: Sendable {
        let core: HomeIngestionPublication
        let enrichment: HomeIngestionPublication?
        let afterCoreGate: AsyncGate?
        let beforeGatePublications: [HomeIngestionPublication]
        let beforeGateAcknowledgement: AsyncGate?
        let finalSnapshot: HomeSnapshot
        let waitsForCancellation: Bool
        let progressEvents: [HomeIngestionProgressEvent]
        let finalError: Bool
        let stormSetupActivityKey: LocationContext.RefreshKey?

        init(
            core: HomeIngestionPublication,
            enrichment: HomeIngestionPublication? = nil,
            beforeGatePublications: [HomeIngestionPublication] = [],
            beforeGateAcknowledgement: AsyncGate? = nil,
            afterCoreGate: AsyncGate? = nil,
            finalSnapshot: HomeSnapshot,
            waitsForCancellation: Bool = false,
            progressEvents: [HomeIngestionProgressEvent] = [],
            finalError: Bool = false,
            stormSetupActivityKey: LocationContext.RefreshKey? = nil
        ) {
            self.core = core
            self.enrichment = enrichment
            self.afterCoreGate = afterCoreGate
            self.beforeGatePublications = beforeGatePublications
            self.beforeGateAcknowledgement = beforeGateAcknowledgement
            self.finalSnapshot = finalSnapshot
            self.waitsForCancellation = waitsForCancellation
            self.progressEvents = progressEvents
            self.finalError = finalError
            self.stormSetupActivityKey = stormSetupActivityKey
        }
    }

    private let runs: [Run]
    private var submittedRequests: [HomeIngestionRequest] = []
    private(set) var manualStormSetupRequestCount = 0
    private let manualStarted: AsyncGate?
    private let manualGate: AsyncGate?

    init(runs: [Run], manualStarted: AsyncGate? = nil, manualGate: AsyncGate? = nil) {
        self.runs = runs
        self.manualStarted = manualStarted
        self.manualGate = manualGate
    }

    func refreshStormSetupManually(
        context: LocationContext, snapshot: HomeSnapshot
    ) async -> HomeStormSetupIngestion.RefreshDecision {
        manualStormSetupRequestCount += 1
        await manualStarted?.open()
        await manualGate?.wait()
        return .init(result: .skipped, currentResponse: nil, stormSetup: nil)
    }

    func enqueue(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) {
        enqueue(
            HomeIngestionRequest(
                trigger: trigger,
                locationContext: locationContext,
                remoteAlertContext: remoteAlertContext
            )
        )
    }

    func enqueueAndWait(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) async throws -> HomeSnapshot {
        try await enqueueAndWait(
            HomeIngestionRequest(
                trigger: trigger,
                locationContext: locationContext,
                remoteAlertContext: remoteAlertContext
            )
        )
    }

    func enqueue(_ request: HomeIngestionRequest) {
        submittedRequests.append(request)
    }

    func enqueueAndWait(_ request: HomeIngestionRequest) async throws -> HomeSnapshot {
        try await enqueueAndWait(request, progress: nil, publication: nil)
    }

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?
    ) async throws -> HomeSnapshot {
        try await enqueueAndWait(request, progress: progress, publication: nil)
    }

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot {
        submittedRequests.append(request)
        let index = submittedRequests.count - 1
        precondition(index < runs.count, "Test coordinator received more requests than staged runs")
        let run = runs[index]

        var progressSnapshot = HomeIngestionProgress(runID: run.core.runID)
        for event in run.progressEvents {
            progressSnapshot.record(event)
            await progress?(progressSnapshot)
        }
        await publication?(run.core)
        if progressSnapshot.recordStormSetupActivity(run.stormSetupActivityKey) {
            await progress?(progressSnapshot)
        }
        if run.waitsForCancellation {
            try await Task.sleep(for: .seconds(60))
        }
        for update in run.beforeGatePublications { await publication?(update) }
        await run.beforeGateAcknowledgement?.open()
        await run.afterCoreGate?.wait()
        if let enrichment = run.enrichment {
            await publication?(enrichment)
        }
        if run.finalError { throw TestError.failed }
        return run.finalSnapshot
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func isWaiting() -> Bool {
        continuation != nil
    }

    func wait() async {
        if isOpen {
            return
        }

        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor CompletionFlag {
    private var finished = false

    func markFinished() {
        finished = true
    }

    func isFinished() -> Bool {
        finished
    }
}

private actor IngestionProgressRecorder {
    private var events: [String] = []

    func recordHotLaneCompletion() {
        events.append("hotLaneCompleted")
    }

    func markHotAlertsCompleted() {
        events.append("hotAlertsMarked")
    }

    func recordSlowLaneCompletion() {
        events.append("slowLaneCompleted")
    }

    func isHotAlertsMarked() -> Bool {
        events.contains("hotAlertsMarked")
    }

    func isSlowLaneCompleted() -> Bool {
        events.contains("slowLaneCompleted")
    }

    func hotLaneCompletedBeforeMark() -> Bool {
        guard let completedIndex = events.firstIndex(of: "hotLaneCompleted"),
              let markedIndex = events.firstIndex(of: "hotAlertsMarked") else {
            return false
        }
        return completedIndex < markedIndex
    }
}

private enum TestFailure: Error {
    case failedRead
}

@MainActor
private final class FakeLocationSession: HomeLocationContextPreparing, HomeContextPreparing {
    struct PrepareCall: Equatable {
        let requiresFreshLocation: Bool
        let showsAuthorizationPrompt: Bool
        let uploadSource: LocationUploadSource?
        let uploadReason: LocationUploadReason?
    }

    var currentContext: LocationContext?
    var latestFireObservation: LocationSnapshot?
    var fireObservationAuthority: LocationObservationAuthority?

    var fireObservationGate: AsyncGate?
    private(set) var fireObservationReadCount = 0

    func fireObservation(
        fallback: LocationSnapshot?, allowsScheduledReuse: Bool, requiresAlwaysAuthorization: Bool
    ) async -> LocationSnapshot? {
        fireObservationReadCount += 1
        await fireObservationGate?.wait()
        return latestFireObservation ?? fallback ?? currentContext?.snapshot
    }

    var preparedContext: LocationContext?
    var prepareCalls: [PrepareCall] = []
    var scheduledPrepareCallCount = 0
    var observedHTTPModes: [HTTPExecutionMode] = []

    private let prepareGate: AsyncGate?

    init(
        currentContext: LocationContext?,
        preparedContext: LocationContext?,
        prepareGate: AsyncGate? = nil
    ) {
        self.currentContext = currentContext
        self.preparedContext = preparedContext
        self.prepareGate = prepareGate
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
        observedHTTPModes.append(HTTPExecutionMode.current)
        prepareCalls.append(
            .init(
                requiresFreshLocation: requiresFreshLocation,
                showsAuthorizationPrompt: showsAuthorizationPrompt,
                uploadSource: uploadSource,
                uploadReason: uploadReason
            )
        )
        if let prepareGate {
            await prepareGate.wait()
        }
        return preparedContext
    }

    func currentPreparedContext() async -> LocationContext? {
        observedHTTPModes.append(HTTPExecutionMode.current)
        return currentContext
    }

    func prepareScheduledBackgroundLocationContext(
        uploadSource: LocationUploadSource?,
        uploadReason: LocationUploadReason?,
        authorizationTimeout: Double,
        locationTimeout: Double,
        maximumAcceptedLocationAge: TimeInterval,
        placemarkTimeout: Double
    ) async -> LocationContext? {
        scheduledPrepareCallCount += 1
        return await prepareCurrentLocationContext(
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

private actor FakeWeatherClient: HomeWeatherQuerying {
    private let result: HomeWeatherRefreshResult
    private let gate: AsyncGate?
    private var calls: [CLLocation] = []

    init(weather: SummaryWeather? = nil, gate: AsyncGate? = nil) {
        self.result = .success(weather)
        self.gate = gate
    }

    init(result: HomeWeatherRefreshResult, gate: AsyncGate? = nil) {
        self.result = result
        self.gate = gate
    }

    func currentWeather(for location: CLLocation) async -> HomeWeatherRefreshResult {
        calls.append(location)
        if let gate { await gate.wait() }
        if Task.isCancelled { return .failure }
        return result
    }

    func callCount() -> Int {
        calls.count
    }
}

private struct FailingHomeSnapshotReader: HomeSnapshotReading {
    var gate: AsyncGate? = nil

    func loadSnapshot(
        for context: LocationContext?,
        weather: SummaryWeather?,
        freshness: HomeFreshnessState,
        refreshMesos: Bool,
        readsConvectiveRisk: Bool
    ) async throws -> HomeSnapshot {
        await gate?.wait()
        throw TestFailure.failedRead
    }
}

private actor FakeSpcProvider: SpcSyncing, SpcRiskQuerying, SpcOutlookQuerying, ArcusMesoQuerying {
    private let activeMesos: [MdDTO]
    private let outlookValues: [ConvectiveOutlookDTO]
    private let locationReadError: Error?
    private let outlookReadError: Error?
    private let syncMesoscaleGate: AsyncGate?
    private let mesoSyncOutcome: SpcMesoSyncOutcome
    private let mapSyncGate: AsyncGate?
    private let convectiveOutlookGate: AsyncGate?
    private let marksBackgroundDeadlineDuringMesoSync: Bool
    private var mapSyncOutcome: SpcMapSyncOutcome
    private var outlookSyncOutcome: SpcOutlookSyncOutcome
    private var hasAcceptedOutlookCollection: Bool
    private var stormRiskValue: StormRiskLevel
    private var severeRiskValue: SevereWeatherThreat
    private var fireRiskValue: FireRiskLevel

    private var syncMapProductsCalls = 0
    private(set) var mapRevalidationCalls = 0
    private var syncConvectiveOutlooksCalls = 0
    private var syncMesoscaleCalls = 0
    private var observedHTTPModeValues: [HTTPExecutionMode] = []
    private var cancelledSyncCalls = 0
    private var stormRiskQueries = 0
    private var severeRiskQueries = 0
    private var fireRiskQueries = 0
    private var activeMesosQueries = 0
    private var signalMesoQueries = 0
    private var outlookQueries = 0

    init(
        activeMesos: [MdDTO] = [MD.sampleDiscussionDTOs[0]],
        outlooks: [ConvectiveOutlookDTO] = [],
        locationReadError: Error? = nil,
        outlookReadError: Error? = nil,
        syncMesoscaleGate: AsyncGate? = nil,
        mesoSyncOutcome: SpcMesoSyncOutcome = .accepted,
        mapSyncGate: AsyncGate? = nil,
        convectiveOutlookGate: AsyncGate? = nil,
        marksBackgroundDeadlineDuringMesoSync: Bool = false,
        mapSyncOutcome: SpcMapSyncOutcome = .accepted,
        outlookSyncOutcome: SpcOutlookSyncOutcome = .accepted,
        stormRiskValue: StormRiskLevel = .enhanced,
        severeRiskValue: SevereWeatherThreat = .hail(probability: 0.30),
        fireRiskValue: FireRiskLevel = .elevated
    ) {
        self.activeMesos = activeMesos
        self.outlookValues = outlooks
        self.locationReadError = locationReadError
        self.outlookReadError = outlookReadError
        self.syncMesoscaleGate = syncMesoscaleGate
        self.mesoSyncOutcome = mesoSyncOutcome
        self.mapSyncGate = mapSyncGate
        self.convectiveOutlookGate = convectiveOutlookGate
        self.marksBackgroundDeadlineDuringMesoSync = marksBackgroundDeadlineDuringMesoSync
        self.mapSyncOutcome = mapSyncOutcome
        self.outlookSyncOutcome = outlookSyncOutcome
        self.hasAcceptedOutlookCollection = outlooks.isEmpty == false
        self.stormRiskValue = stormRiskValue
        self.severeRiskValue = severeRiskValue
        self.fireRiskValue = fireRiskValue
    }

    func signalMesoQueryCount() -> Int { signalMesoQueries }

    func getActiveMesos(h3Cell: Int64?) async throws -> ArcusMesoQueryResponse<[MesoscaleDiscussionPayload]> {
        signalMesoQueries += 1
        if let locationReadError { throw locationReadError }
        guard mesoSyncOutcome.authorizesLocationScopedAcceptance else { throw ArcusError.parsingError }
        return try await StubHomeMesoQuery(mesos: activeMesos).getActiveMesos(h3Cell: h3Cell)
    }

    func getMeso(productID: String) async throws -> ArcusMesoQueryResponse<MesoscaleDiscussionPayload>? { nil }

    func sync() async {}

    func syncMapProducts() async {
        syncMapProductsCalls += 1
    }

    func syncMapProductsOutcome() async -> SpcMapSyncOutcome {
        syncMapProductsCalls += 1
        observedHTTPModeValues.append(HTTPExecutionMode.current)
        if let mapSyncGate {
            await mapSyncGate.wait()
        }
        if Task.isCancelled {
            cancelledSyncCalls += 1
        }
        return mapSyncOutcome
    }

    func revalidateMapProductsForFireProjection() async -> SpcMapSyncOutcome {
        mapRevalidationCalls += 1
        return await syncMapProductsOutcome()
    }

    func configureMapSync(
        outcome: SpcMapSyncOutcome,
        stormRisk: StormRiskLevel,
        severeRisk: SevereWeatherThreat,
        fireRisk: FireRiskLevel
    ) {
        mapSyncOutcome = outcome
        stormRiskValue = stormRisk
        severeRiskValue = severeRisk
        fireRiskValue = fireRisk
    }

    func configureOutlookSync(outcome: SpcOutlookSyncOutcome) {
        outlookSyncOutcome = outcome
    }

    func syncTextProducts() async {}

    func syncConvectiveOutlooks() async -> SpcOutlookSyncOutcome {
        syncConvectiveOutlooksCalls += 1
        observedHTTPModeValues.append(HTTPExecutionMode.current)
        if let convectiveOutlookGate {
            await convectiveOutlookGate.wait()
        }
        if Task.isCancelled { return .cancelled }
        if outlookSyncOutcome.isCanonicalAcceptance { hasAcceptedOutlookCollection = true }
        return outlookSyncOutcome
    }

    func syncMesoscaleDiscussions() async -> SpcMesoSyncOutcome {
        syncMesoscaleCalls += 1
        observedHTTPModeValues.append(HTTPExecutionMode.current)
        if let syncMesoscaleGate {
            await syncMesoscaleGate.wait()
        }
        if marksBackgroundDeadlineDuringMesoSync {
            await BackgroundRefreshExecutionContext.current?.deadlineState.markExceeded()
        }
        if Task.isCancelled {
            cancelledSyncCalls += 1
            return .cancelled
        }
        return mesoSyncOutcome
    }

    func getStormRisk(for point: CLLocationCoordinate2D) async throws -> StormRiskLevel {
        stormRiskQueries += 1
        if let locationReadError {
            throw locationReadError
        }
        return stormRiskValue
    }

    func getSevereRisk(for point: CLLocationCoordinate2D) async throws -> SevereWeatherThreat {
        severeRiskQueries += 1
        if let locationReadError {
            throw locationReadError
        }
        return severeRiskValue
    }

    func getActiveMesos(at time: Date, for point: CLLocationCoordinate2D) async throws -> [MdDTO] {
        activeMesosQueries += 1
        if let locationReadError {
            throw locationReadError
        }
        return activeMesos
    }

    func getFireRisk(for point: CLLocationCoordinate2D) async throws -> FireRiskLevel {
        fireRiskQueries += 1
        if let locationReadError {
            throw locationReadError
        }
        return fireRiskValue
    }

    func getLatestConvectiveOutlook() async throws -> ConvectiveOutlookDTO? {
        outlookQueries += 1
        if let outlookReadError {
            throw outlookReadError
        }
        return outlookValues.max(by: { $0.published < $1.published })
    }

    func getConvectiveOutlooks() async throws -> [ConvectiveOutlookDTO] {
        outlookQueries += 1
        if let outlookReadError {
            throw outlookReadError
        }
        return outlookValues
    }

    func getConvectiveOutlookSnapshot() async throws -> ConvectiveOutlookCollectionSnapshot {
        let outlooks = try await getConvectiveOutlooks()
        return hasAcceptedOutlookCollection ? .accepted(outlooks) : .unavailable
    }

    func syncMapProductsCount() -> Int { syncMapProductsCalls }
    func syncConvectiveOutlooksCount() -> Int { syncConvectiveOutlooksCalls }
    func syncMesoscaleDiscussionsCount() -> Int { syncMesoscaleCalls }
    func stormRiskQueryCount() -> Int { stormRiskQueries }
    func severeRiskQueryCount() -> Int { severeRiskQueries }
    func fireRiskQueryCount() -> Int { fireRiskQueries }
    func activeMesosQueryCount() -> Int { activeMesosQueries }
    func outlookQueryCount() -> Int { outlookQueries }
    func observedHTTPModes() -> [HTTPExecutionMode] { observedHTTPModeValues }
    func cancelledSyncCount() -> Int { cancelledSyncCalls }
}

private final class RecordingWidgetSnapshotRefresher: @unchecked Sendable, WidgetSnapshotRefreshing {
    private let lock = NSLock()
    private var calls = 0
    private var inputs: [WidgetSnapshotRefreshInput] = []

    func refresh(scope: WidgetSnapshotChangeScope, input: WidgetSnapshotRefreshInput) throws {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        inputs.append(input)
    }

    func refreshCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func lastInput() -> WidgetSnapshotRefreshInput? {
        lock.lock()
        defer { lock.unlock() }
        return inputs.last
    }
}

private actor FakeAlertProvider: ArcusAlertSyncing, ArcusAlertQuerying {
    private let activeAlerts: [AlertDTO]
    private let syncGate: AsyncGate?
    private let marksBackgroundDeadlineDuringSync: Bool
    private var locationSyncOutcome: ArcusLocationSyncOutcome
    private var syncCalls = 0
    private var queryCalls = 0
    private var observedHTTPModeValues: [HTTPExecutionMode] = []
    private var cancelledSyncCalls = 0

    init(
        activeAlerts: [AlertDTO] = [Watch.sampleWatchRows[0]],
        syncGate: AsyncGate? = nil,
        locationSyncOutcome: ArcusLocationSyncOutcome = .accepted,
        marksBackgroundDeadlineDuringSync: Bool = false
    ) {
        self.activeAlerts = activeAlerts
        self.syncGate = syncGate
        self.locationSyncOutcome = locationSyncOutcome
        self.marksBackgroundDeadlineDuringSync = marksBackgroundDeadlineDuringSync
    }

    func sync(context: LocationContext) async -> ArcusLocationSyncOutcome {
        syncCalls += 1
        observedHTTPModeValues.append(HTTPExecutionMode.current)
        if let syncGate {
            await syncGate.wait()
        }
        if marksBackgroundDeadlineDuringSync {
            await BackgroundRefreshExecutionContext.current?.deadlineState.markExceeded()
        }
        if Task.isCancelled {
            cancelledSyncCalls += 1
            return .cancelled
        }
        return locationSyncOutcome
    }

    func syncRemoteAlert(id: String, revisionSent: Date?) async -> ArcusRemoteAlertSyncOutcome {
        syncCalls += 1
        observedHTTPModeValues.append(HTTPExecutionMode.current)
        return .accepted
    }

    func getActiveAlerts(context: LocationContext) async throws -> [AlertDTO] {
        queryCalls += 1
        return activeAlerts
    }

    func getActiveWarningGeometries(on date: Date) async throws -> [ActiveWarningGeometry] {
        []
    }

    func getAlert(id: String) async throws -> AlertDTO? {
        activeAlerts.first(where: { $0.id == id })
    }

    func syncCount() -> Int { syncCalls }
    func queryCount() -> Int { queryCalls }
    func observedHTTPModes() -> [HTTPExecutionMode] { observedHTTPModeValues }
    func cancelledSyncCount() -> Int { cancelledSyncCalls }
    func setLocationSyncOutcome(_ outcome: ArcusLocationSyncOutcome) {
        locationSyncOutcome = outcome
    }
}

private func testMapSource(revision: TimeInterval) -> SpcMapSourceIdentity {
    .forecast(
        issued: Date(timeIntervalSince1970: revision * 100),
        valid: Date(timeIntervalSince1970: revision * 100 + 10),
        expires: Date(timeIntervalSince1970: revision * 100 + 90)
    )
}

private func acceptedMapSyncOutcome(revision: TimeInterval) -> SpcMapSyncOutcome {
    let source = testMapSource(revision: revision)
    return .init(
        convective: .accepted,
        fire: .accepted,
        convectiveSource: source,
        fireSource: source
    )
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(1),
    condition: @escaping @MainActor () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

struct StubHomeMesoQuery: ArcusMesoQuerying {
    var mesos: [MdDTO] = []
    var source: HTTPResponse.Source = .live
    var fails = false
    var expectedH3Cell: Int64?
    var expectedMode: HTTPExecutionMode?

    func getActiveMesos(h3Cell: Int64?) async throws -> ArcusMesoQueryResponse<[MesoscaleDiscussionPayload]> {
        if let expectedH3Cell { #expect(h3Cell == expectedH3Cell) }
        if let expectedMode { #expect(HTTPExecutionMode.current == expectedMode) }
        if fails { throw ArcusError.parsingError }
        return .init(value: mesos.map { meso in
            MesoscaleDiscussionPayload(
                number: meso.number, title: meso.title, sourceURL: meso.link,
                issued: meso.issued, validStart: meso.validStart, validEnd: meso.validEnd,
                areasAffected: meso.areasAffected, summary: meso.summary, concerning: meso.concerning,
                watchProbability: meso.watchProbability, watchProbabilityText: meso.watchProbabilityText,
                threats: meso.threats.map {
                    MesoscaleDiscussionThreats(peakWindMPH: $0.peakWindMPH, hailRangeInches: $0.hailRangeInches,
                                              tornadoStrength: $0.tornadoStrength)
                },
                coordinates: meso.coordinates.map {
                    MesoscaleDiscussionCoordinate(latitude: $0.latitude, longitude: $0.longitude)
                }
            )
        }, source: source)
    }

    func getMeso(productID: String) async throws -> ArcusMesoQueryResponse<MesoscaleDiscussionPayload>? { nil }
}

@Suite("Signal Alert Hero")
@MainActor
struct SignalAlertHeroTests {
    private let fixtureTime = Date.now

    @Test("accepted Signal warning survives a forecast read failure", arguments: [false, true])
    func signalWarningSurvivesForecastReadFailure(hasForecastCache: Bool) async throws {
        let container = try TestStore.container(for: [Watch.self, HomeProjection.self])
        let repo = AlertRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let helpers = HomeRefreshPipelineTests()
        let context = helpers.makeContext()
        let location = FakeLocationSession(currentContext: context, preparedContext: context)
        let cachedOutlooks = hasForecastCache ? helpers.sampleOutlooks() : []
        let pipeline = HomeRefreshPipeline()

        func refresh(_ payload: Data, spc: FakeSpcProvider) async {
            let coordinator = helpers.makeCoordinator(
                spc: spc, alerts: ArcusAlertProvider(alertRepo: repo, client: HeroSignalClient(payload: payload)),
                weather: FakeWeatherClient(result: .failure), locationSession: location, homeProjectionStore: store
            )
            await pipeline.forceRefreshCurrentContext(showsLoading: true, environment: .init(
                logger: Logger(subsystem: "SkyAwareTests", category: "SignalAlertHeroTests"),
                sync: spc, outlooks: spc, coordinator: coordinator, locationSession: location
            ))
        }

        if hasForecastCache {
            await refresh(try signalAlert("Winter Storm Watch"), spc: FakeSpcProvider(outlooks: cachedOutlooks))
            #expect(pipeline.outlookRefreshStatus == .success(hasContent: true))
            #expect(pipeline.stormRisk == .enhanced)
        }
        let prior = try await store.projection(for: context)
        let failingSpc = FakeSpcProvider(outlookReadError: TestFailure.failedRead, stormRiskValue: .high)
        await refresh(try signalAlert("Winter Storm Warning", revisionOffset: 1, messageType: "Update"), spc: failingSpc)

        #expect(await failingSpc.outlookQueryCount() == 1)
        let canonical = try await repo.active(
            countyCode: "COC005", fireZone: "COZ214", forecastZone: "COZ038", cell: context.h3Cell
        )
        #expect(canonical.map(\.title) == ["Winter Storm Warning"])
        #expect(pipeline.didManualRefreshFail)
        #expect(!pipeline.didManualAlertRefreshFail)
        #expect(pipeline.alertSnapshotRefreshKey == context.refreshKey)
        #expect(pipeline.alerts.map(\.title) == ["Winter Storm Warning"])
        #expect(pipeline.outlooks == cachedOutlooks)
        #expect(pipeline.outlookRefreshStatus == (hasForecastCache ? .stale : .failed))
        #expect(!pipeline.hasAcceptedEmptyOutlookSnapshot)
        #expect(pipeline.stormRisk == prior?.stormRisk)
        let projection = try #require(await store.projection(for: context))
        #expect(projection.lastHotAlertsLoadAt != nil)
        #expect(projection.lastWeatherLoadAt == prior?.lastWeatherLoadAt)
        #expect(projection.lastSlowProductsLoadAt == prior?.lastSlowProductsLoadAt)
        #expect(projection.stormRisk == prior?.stormRisk)
        #expect(projection.severeRisk == prior?.severeRisk)
        #expect(projection.fireRisk == prior?.fireRisk)
        let revision = try #require(HomeVisibleRevision.derive(
            previous: nil, observed: projection, projectionKey: projection.projectionKey
        ))
        let hero = alertHero(homeAlerts(from: revision, context: context))
        #expect(hero.title == "Winter Storm Warning")
        #expect(hero.destination == .alerts)
    }

    @Test("Signal watch and warning events reach Primary Awareness without forecast acceptance", arguments: [
        "Blizzard Warning", "Snow Squall Warning", "Winter Storm Warning", "Winter Storm Watch",
        "Ice Storm Warning", "Lake Effect Snow Warning", "Tornado Warning", "Severe Thunderstorm Warning",
        "Tornado Watch", "Severe Thunderstorm Watch", "Flash Flood Warning", "Flood Warning",
        "Flash Flood Watch", "Flood Watch", "Extreme Wind Warning", "High Wind Warning", "High Wind Watch",
        "Fire Warning", "Red Flag Warning", "Fire Weather Watch", "Blowing Dust Warning", "Dust Storm Warning",
        "Ashfall Warning", "Earthquake Warning", "Volcano Warning", "Nuclear Power Plant Warning",
        "Future Hazard Watch"
    ])
    func signalAlertOwnsHero(event: String) async throws {
        let fixture = try makeSignalHeroFixture()
        let geometry = event == "Snow Squall Warning"
        let onset: TimeInterval? = event == "Winter Storm Watch" ? 1_800 : nil
        let published = try await fixture.refresh(signalAlert(event, onset: onset, polygon: geometry), nil)
        let alert = try #require(published.alerts.first)
        #expect(published.alerts.count == 1)
        #expect(alert.title == event)
        #expect((alert.geometry != nil) == geometry)
        let projection = try #require(await fixture.store.projection(for: fixture.context))
        #expect(projection.lastWeatherLoadAt == nil)
        #expect(projection.lastSlowProductsLoadAt == nil)
        let revision = try #require(HomeVisibleRevision.derive(
            previous: nil, observed: projection, projectionKey: projection.projectionKey
        ))
        let alerts = homeAlerts(from: revision, context: fixture.context)
        #expect(alerts == [alert])
        #expect(published.hasAcceptedCoreSnapshot == false)
        let hero = alertHero(alerts)
        #expect(hero.title == event)
        #expect(hero.destination == .alerts)
        #expect(hero.accessibilityContract.value.contains("Follow instructions from your local officials."))
        let timing = event.hasSuffix("Watch") ? "In effect until " : "Until "
        #expect(hero.accessibilityContract.value.contains(timing))
    }

    @Test("accepted winter revisions, matching, expiration and cancellation govern hero eligibility")
    func signalWinterAlertLifecycle() async throws {
        let fixture = try makeSignalHeroFixture()
        let first = try await fixture.refresh(signalAlert("Winter Storm Watch", onset: 1_800), nil)
        let watch = try #require(first.alerts.first)
        _ = try await fixture.store.commitCore(.init(
            slowProducts: (nil, nil, .critical), updatesConvectiveRisk: false, updatesFireRisk: true,
            fireSource: .acceptedAllClear(at: fixtureTime)
        ), for: fixture.context)
        let baseline = try #require(await fixture.store.projection(for: fixture.context))
        #expect(baseline.fireRisk == .critical)
        #expect(baseline.lastSlowProductsLoadAt == nil)
        #expect(HomeVisibleRevision.derive(
            previous: nil, observed: baseline, projectionKey: baseline.projectionKey,
            allowsAlertOnlyPresentation: false
        ) == nil)
        let visible = try #require(HomeVisibleRevision.derive(
            previous: nil, observed: baseline, projectionKey: baseline.projectionKey
        ))

        #expect(visible.fireRisk == nil)
        #expect(alertHero(visible.activeAlerts).title == "Winter Storm Watch")
        #expect(HomeVisibleRevision.derive(
            previous: visible, observed: baseline, projectionKey: baseline.projectionKey,
            acceptedPointH3Cell: 654_321
        ) == nil)
        let fallback = try await fixture.refresh(Data("invalid response".utf8), nil)
        #expect(alertHero(fallback.alerts).title == "Winter Storm Watch")
        let unrelated = try await fixture.repo.active(
            countyCode: "COC001", fireZone: "COZ001", forecastZone: "COZ002", cell: 654_321
        )
        #expect(unrelated.isEmpty)
        #expect(HomeVisibleRevision.derive(
            previous: nil, observed: baseline, projectionKey: baseline.projectionKey, now: watch.expires
        ) == nil)
        // Geometry requires H3 even when the destination shares the same UGC codes.
        let warningPayload = try signalAlert(
            "Winter Storm Warning", revisionOffset: 1, messageType: "Update", polygon: true
        )
        let updated = try await fixture.refresh(warningPayload, nil)
        let warning = try #require(updated.alerts.first)
        let watchRevision = try #require(watch.currentRevisionSent)
        #expect(warning.currentRevisionSent == watchRevision + 1)
        #expect(warning.id == watch.id)
        #expect(alertHero(updated.alerts).title == "Winter Storm Warning")
        let movedContext = HomeRefreshPipelineTests().makeContext(h3Cell: 654_321)
        let moved = try await fixture.refresh(warningPayload, movedContext)
        #expect(moved.alerts.isEmpty)
        #expect(HomeVisibleRevision.derive(
            previous: visible, observed: nil, projectionKey: HomeProjection.projectionKey(for: movedContext)
        ) == nil)
        let expired = try await fixture.repo.active(
            countyCode: "COC005", fireZone: "COZ214", forecastZone: "COZ038",
            cell: fixture.context.h3Cell, on: watch.expires
        )
        #expect(expired.isEmpty)

        let cancelled = try await fixture.refresh(signalAlert(
            "Winter Storm Warning", revisionOffset: 2, messageType: "Cancel", state: "cancelled"
        ), nil)
        #expect(cancelled.alerts.isEmpty)
        let retired = try #require(await fixture.store.projection(for: fixture.context))
        #expect(HomeVisibleRevision.derive(
            previous: visible, observed: retired, projectionKey: retired.projectionKey
        ) == nil)
    }

    @Test("warning and watch precedence is independent of available forecast guidance")
    func signalHeroPrecedence() async throws {
        let fixture = try makeSignalHeroFixture()
        let events = ["Winter Storm Watch", "Winter Storm Warning", "Winter Weather Advisory",
                      "Special Weather Statement", "Snow Squall Warning", "High Wind Watch"]
        for (index, event) in events.enumerated() {
            _ = try await fixture.refresh(
                signalAlert(event, id: UUID().uuidString, duration: 3_600 - Double(index) * 60), nil
            )
        }
        let projection = try #require(await fixture.store.projection(for: fixture.context))
        let alerts = projection.activeAlerts
        #expect(Set(alerts.map(\.title)) == Set(events))
        let earliestWarningEnd = try #require(alerts.first { $0.title == "Snow Squall Warning" }?.ends)
        let warningEnd = try #require(alerts.first { $0.title == "Winter Storm Warning" }?.ends)
        let before = try #require(HomeVisibleRevision.derive(
            previous: nil, observed: projection, projectionKey: projection.projectionKey, now: earliestWarningEnd - 1
        ))
        #expect(alertHero(before.activeAlerts).title == "Snow Squall Warning")
        let after = try #require(HomeVisibleRevision.derive(
            previous: before, observed: projection, projectionKey: projection.projectionKey, now: earliestWarningEnd
        ))
        #expect(alertHero(after.activeAlerts).title == "Winter Storm Warning")
        #expect(Set(homeAlerts(from: after, context: fixture.context).map(\.title)) == Set(["Winter Storm Warning", "Winter Storm Watch",
                                                            "Winter Weather Advisory", "Special Weather Statement"]))
        let remaining = try #require(HomeVisibleRevision.derive(
            previous: after, observed: nil, projectionKey: projection.projectionKey, now: warningEnd
        ))
        #expect(alertHero(remaining.activeAlerts).title == "Winter Storm Watch")
        let forecast = try await fixture.store.commitCore(.init(weather: .some(nil)), for: fixture.context)
        let acceptedForecast = try #require(HomeVisibleRevision.derive(
            previous: remaining, observed: forecast.record, projectionKey: projection.projectionKey,
            now: warningEnd
        ))
        #expect(acceptedForecast.core.lastWeatherLoadAt != nil)
        #expect(alertHero(acceptedForecast.activeAlerts).title == "Winter Storm Watch")
        #expect(homeAlerts(from: acceptedForecast, context: fixture.context).map(\.title) == ["Winter Storm Watch"])
        let now = Date.now
        let location = try #require(WSSIAcceptedAssessment.Location(fixture.context.snapshot))
        let revision = WSSIAcceptedRevision(
            revision: UUID(), issuedAt: now - 1_800, validFrom: now - 60, validTo: now + 3_600,
            gisFileDate: nil, gisIngestDate: nil, retrievedAt: now, geometryPath: "/geometry"
        )
        let assessment = WSSIAcceptedAssessment(location: location, periods: [.init(assessment: .init(
            product: .overallImpact, day: 1, point: location.point, revision: revision,
            validity: .valid, sourceStatus: .available, pollHealth: .successful, impact: .match(.major)
        ), coverage: .unknown)], refreshStatus: .notAttempted)

        func resolve(_ alerts: [AlertDTO], winter: WinterImpactsPresentation) -> SummaryAwarenessPrimaryState {
            .resolve(
                stormRisk: .high, severeRisk: .tornado(probability: 0.10), fireRisk: .extreme,
                alerts: alerts, todayContentState: .cachedRefreshing, isStormRiskResolving: false,
                isSevereRiskResolving: false, isFireRiskResolving: false, isOffline: false, winter: winter
            )
        }
        let advisories = alerts.filter { $0.title.hasSuffix("Advisory") || $0.title.hasSuffix("Statement") }
        let watches = alerts.filter { $0.title.hasSuffix("Watch") }
        for (enabled, date) in [(true, now), (false, now), (true, now + 3_600)] {
            let winter = WinterImpactsPresentation(accepted: assessment, currentLocation: location, enabled: enabled, at: date)
            let expectedFallback: SummaryAwarenessSource = enabled && date == now ? .winterImpacts : .severeRisk
            #expect(resolve(advisories, winter: winter).source == expectedFallback)
            #expect(resolve(advisories + watches, winter: winter).title == "High Wind Watch")
            #expect(resolve(alerts, winter: winter).title == "Snow Squall Warning")
        }
    }

    private func homeAlerts(from revision: HomeVisibleRevision, context: LocationContext) -> [AlertDTO] {
        HomeView.HomePresentationSnapshot(
            visibleRevision: revision, newestStartupProjection: revision.core, currentContext: context,
            pipelineSnap: nil, pipelineStormRisk: nil, pipelineSevereRisk: nil, pipelineFireRisk: nil,
            pipelineWeather: nil, pipelineAirQuality: nil, pipelineMesos: [], pipelineAlerts: [],
            resolvedLocationScopedRefreshKey: context.refreshKey, alertSnapshotRefreshKey: context.refreshKey,
            pipelineStormSetup: nil, pipelineStormSetupCurrentResponse: nil, stormSetupRefreshKey: nil,
            isUITestStaticMode: false, now: fixtureTime
        ).alerts
    }

    private func alertHero(_ alerts: [AlertDTO]) -> SummaryAwarenessPrimaryState {
        .resolve(
            stormRisk: nil, severeRisk: nil, fireRisk: nil, alerts: alerts,
            todayContentState: .refreshFailedWithCache, isStormRiskResolving: true,
            isSevereRiskResolving: true, isFireRiskResolving: true, isOffline: false
        )
    }

    private func makeSignalHeroFixture() throws -> (
        context: LocationContext, repo: AlertRepo, store: HomeProjectionStore,
        refresh: (Data, LocationContext?) async throws -> HomeIngestionCorePublication
    ) {
        let container = try TestStore.container(for: [Watch.self, HomeProjection.self])
        let repo = AlertRepo(modelContainer: container)
        let store = HomeProjectionStore(modelContainer: container)
        let context = HomeRefreshPipelineTests().makeContext()
        return (context, repo, store, { payload, override in
            let current = override ?? context
            let coordinator = HomeRefreshPipelineTests().makeCoordinator(
                spc: FakeSpcProvider(activeMesos: [], mapSyncOutcome: .failed),
                alerts: ArcusAlertProvider(alertRepo: repo, client: HeroSignalClient(payload: payload)),
                weather: FakeWeatherClient(result: .failure),
                locationSession: FakeLocationSession(currentContext: current, preparedContext: current),
                homeProjectionStore: store
            )
            let publications = PipelinePublicationRecorder()
            _ = try await coordinator.enqueueAndWait(
                .init(trigger: .manualRefresh, locationContext: current), progress: nil
            ) { await publications.append($0) }
            return try #require(await publications.firstCore())
        })
    }

    private func signalAlert(
        _ event: String, onset: TimeInterval? = nil, revisionOffset: TimeInterval = 0,
        messageType: String = "Alert", state: String = "active", polygon: Bool = false,
        id: String = "123e4567-e89b-12d3-a456-426614174090", duration: TimeInterval = 3_600
    ) throws -> Data {
        func time(_ offset: TimeInterval) -> TimeInterval { fixtureTime.timeIntervalSinceReferenceDate + offset }
        var payload: [String: Any] = [
            "id": id, "event": event,
            "currentRevisionUrn": "urn:alert:hero-\(Int(revisionOffset))",
            "currentRevisionSent": time(-120 + revisionOffset), "messageType": messageType,
            "state": state, "created": time(-120), "updated": time(-120 + revisionOffset),
            "lastSeenActive": time(-120), "sent": time(-120), "effective": time(-120),
            "expires": time(duration), "ends": time(duration), "severity": "Severe",
            "urgency": "Expected", "certainty": "Likely", "areaDesc": "Arapahoe County",
            "senderName": "NWS Test", "headline": event, "description": "Official test alert.",
            "instructions": "Follow instructions from your local officials.",
            "response": "Monitor", "ugc": ["COC005"], "h3Cells": polygon ? [123_456] : []
        ]
        if let onset { payload["onset"] = time(onset) }
        if polygon {
            payload["geometry"] = [
                "type": "Polygon",
                "coordinates": [[[-105, 39], [-104, 39], [-104, 40], [-105, 39]]]
            ]
        }
        return try JSONSerialization.data(withJSONObject: [payload])
    }
}

private struct HeroSignalClient: ArcusClient {
    let payload: Data

    func fetchActiveAlerts(for county: String, and fire: String, and forecast: String, in cell: Int64?) async throws -> Data {
        payload
    }

    func fetchAlert(id: String, revisionSent: Date?) async throws -> Data {
        throw URLError(.notConnectedToInternet)
    }
}
