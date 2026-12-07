import ArcusCore
import CoreLocation
import Foundation
import Testing
import UserNotifications
@testable import SkyAware

@Suite("Alert notifications")
struct AlertNotificationTests {
    private let centralTime = TimeZone(secondsFromGMT: -6 * 3_600)!

    @Test("rule creates an event for the newest active alert")
    func ruleCreatesEventForNewestActiveAlert() throws {
        let now = makeDate(year: 2026, month: 1, day: 2, hour: 15, tz: centralTime)
        let olderAlert = makeAlert(
            id: "older",
            issued: now.addingTimeInterval(-7_200),
            ends: now.addingTimeInterval(7_200)
        )
        let newerAlert = makeAlert(
            id: "newer",
            issued: now.addingTimeInterval(-1_800),
            ends: now.addingTimeInterval(7_200)
        )

        let event = try #require(
            WatchRule().evaluate(
                WatchContext(
                    now: now,
                    localTZ: centralTime,
                    location: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
                    placeMark: "Oklahoma City, OK",
                    alerts: [olderAlert, newerAlert]
                )
            )
        )

        #expect(event.kind == .watchNotification)
        #expect(event.key == "watch:newer")
        #expect(event.payload["watchId"] as? String == "newer")
        #expect(event.payload["title"] as? String == newerAlert.title)
    }

    @Test("gate claims once, retries failure, and commits success")
    func gateClaimsOnceRetriesFailureAndCommitsSuccess() async {
        let store = InMemoryNotificationStore()
        let gate = WatchGate(store: store)
        let event = NotificationEvent(
            kind: .watchNotification,
            key: "watch:abc123",
            payload: ["watchId": "abc123"]
        )

        async let firstPass = gate.allow(event, now: .now)
        async let secondPass = gate.allow(event, now: .now)
        let claimCount = await [firstPass, secondPass].filter { $0 }.count

        #expect(claimCount == 1)
        await gate.finish(event, didSchedule: false)
        #expect(await gate.allow(event, now: .now))
        await gate.finish(event, didSchedule: true)
        #expect(await gate.allow(event, now: .now) == false)
        #expect(await WatchGate(store: store).allow(event, now: .now) == false)
    }

    @Test("gate reads the existing newline-separated watch stamps")
    func gateReadsExistingWatchStamps() async {
        let gate = WatchGate(store: InMemoryNotificationStore(stamp: "first\nsecond"))
        let firstEvent = NotificationEvent(
            kind: .watchNotification,
            key: "watch:first",
            payload: ["watchId": "first"]
        )
        let secondEvent = NotificationEvent(
            kind: .watchNotification,
            key: "watch:second",
            payload: ["watchId": "second"]
        )

        #expect(await gate.allow(firstEvent, now: .now) == false)
        #expect(await gate.allow(secondEvent, now: .now) == false)
    }

    @Test("gate remembers more than the most recent alert id")
    func gateRemembersMoreThanMostRecentAlertID() async {
        let store = InMemoryNotificationStore()
        let gate = WatchGate(store: store)
        let firstEvent = NotificationEvent(
            kind: .watchNotification,
            key: "watch:first",
            payload: ["watchId": "first"]
        )
        let secondEvent = NotificationEvent(
            kind: .watchNotification,
            key: "watch:second",
            payload: ["watchId": "second"]
        )

        #expect(await gate.allow(firstEvent, now: .now))
        await gate.finish(firstEvent, didSchedule: true)
        #expect(await gate.allow(secondEvent, now: .now))
        await gate.finish(secondEvent, didSchedule: true)
        #expect(await gate.allow(firstEvent, now: .now) == false)

        let reloadedGate = WatchGate(store: store)
        #expect(await reloadedGate.allow(firstEvent, now: .now) == false)
        #expect(await reloadedGate.allow(secondEvent, now: .now) == false)
    }

    @Test("engine sends a single notification for a new alert")
    func engineSendsNotificationForNewAlert() async {
        let sender = RecordingSender()
        let engine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: sender
        )

        let didSend = await engine.run(
            ctx: .init(
                now: .now,
                localTZ: centralTime,
                location: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
                placeMark: "Oklahoma City, OK"
            ),
            alerts: [makeAlert(id: "abc123", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))]
        )

        #expect(didSend)
        let sent = await sender.sent()
        #expect(sent.count == 1)
        #expect(sent[0].id == "watch:abc123")
    }

    @Test("Cancellation while claiming a watch releases the claim without sending")
    func cancelledWatchClaimIsNotSent() async throws {
        actor SuspendedWatchGate: NotificationGating {
            let entered = AsyncStream<Void>.makeStream()
            let released = AsyncStream<Void>.makeStream()
            var completion: Bool?
            func allow(_ event: NotificationEvent, now: Date) async -> Bool {
                entered.continuation.yield(())
                for await _ in released.stream { break }
                return true
            }
            func finish(_ event: NotificationEvent, didSchedule: Bool) async { completion = didSchedule }
        }
        let gate = SuspendedWatchGate()
        let sender = RecordingSender()
        let engine = WatchEngine(rule: WatchRule(), gate: gate, composer: WatchComposer(), sender: sender)
        let alert = makeAlert(id: "cancelled", issued: .now - 60, ends: .now + 60)
        let ctx = NotificationContext(now: .now, localTZ: centralTime,
            location: .init(latitude: 35.4676, longitude: -97.5164), placeMark: "Oklahoma City, OK")
        let task = Task { await engine.run(ctx: ctx, alerts: [alert]) }
        defer { task.cancel(); gate.entered.continuation.finish(); gate.released.continuation.finish() }
        let started = try await withTimeout(timeout: 3) {
            var iterator = gate.entered.stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        #expect(started)
        task.cancel()
        #expect(await task.value == false)
        #expect(await gate.completion == false)
        #expect(await sender.sent().isEmpty)
    }

    @Test("scheduled watch revalidates the canonical fix after claiming",
          arguments: ["current", "superseded", "permission", "settingsRead", "permissionPrompt"])
    @MainActor
    func scheduledWatchRevalidatesAfterClaim(transition: String) async throws {
        struct Geocoder: LocationGeocoding {
            func reverseGeocode(_ coord: CLLocationCoordinate2D) async throws -> String { "Test point" }
        }
        struct NoUpload: LocationSnapshotUploading {
            func upload(_ payload: LocationSnapshotPushPayload) async throws {
                Issue.record("Watch evaluation must not start a presence upload")
            }
        }
        actor Gate: NotificationGating {
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            var scheduled: Bool?
            func allow(_ event: NotificationEvent, now: Date) async -> Bool {
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return true
            }
            func finish(_ event: NotificationEvent, didSchedule: Bool) async { scheduled = didSchedule }
        }
        struct BoundarySender: NotificationSending {
            let recording: RecordingSender
            let pausesAtPrompt: Bool
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()

            func send(title: String, body: String, subtitle: String, id: String) async -> Bool {
                Issue.record("Scheduled watch did not forward its eligibility check")
                return false
            }

            func send(title: String, body: String, subtitle: String, id: String,
                      allowsDelivery: @escaping @Sendable () async -> Bool) async -> Bool {
                await NotificationManager.shared.submitIfAuthorized(
                    authorizationStatus: {
                        if pausesAtPrompt { return .notDetermined }
                        await holdOSAuthorization()
                        return .authorized
                    },
                    requestPermission: { await holdOSAuthorization(); return true },
                    allowsDelivery: allowsDelivery,
                    submit: { _ = await recording.send(title: title, body: body, subtitle: subtitle, id: id) }
                )
            }

            private func holdOSAuthorization() async {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        let provider = LocationProvider(geocoder: Geocoder())
        let core = LocationManagerTests.StubAuthorizationManager(status: .authorizedAlways)
        let runtime = LocationPresenceRuntime(provider: provider,
            nwsClient: LocationContextResolverTests.PointGateClient(payload: Data()),
            pusher: LocationSnapshotPusher(locationUploader: NoUpload(), preferenceUploader: NoOpDevicePreferenceSyncUploader()),
            manager: core)
        let now = Date.now
        let update = LocationUpdate(coordinates: .init(latitude: 35.4676, longitude: -97.5164),
                                    timestamp: now - 2, accuracy: 15)
        #expect(await provider.send(update: update) == .accepted)
        let homeSnapshot = try #require(await provider.snapshot())
        let execution = BackgroundRefreshExecutionContext(budget: .standard(start: .now))
        execution.recordScheduledFix(update)
        try #require(execution.matchesScheduledFix(homeSnapshot))

        let gate = Gate()
        let sender = RecordingSender()
        let boundary = BoundarySender(recording: sender, pausesAtPrompt: transition == "permissionPrompt")
        let pausesInSender = transition == "settingsRead" || transition == "permissionPrompt"
        let engine = WatchEngine(rule: WatchRule(), gate: gate, composer: WatchComposer(),
                                 sender: pausesInSender ? boundary : sender)
        let alert = makeAlert(id: "scheduled-fix-a", issued: now - 60, ends: now + 120)
        let evaluation = Task {
            await BackgroundRefreshExecutionContext.$current.withValue(execution) {
                await runtime.evaluateScheduledWatch(using: engine, snapshot: homeSnapshot, alerts: [alert])
            }
        }
        defer {
            evaluation.cancel()
            gate.entered.continuation.finish()
            gate.release.continuation.finish()
            boundary.entered.continuation.finish()
            boundary.release.continuation.finish()
        }
        let claimed = try await withTimeout(timeout: 3) {
            var iterator = gate.entered.stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        try #require(claimed)

        if pausesInSender {
            gate.release.continuation.yield(())
            let enteredSender = try await withTimeout(timeout: 3) {
                var iterator = boundary.entered.stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            try #require(enteredSender)
        }

        if transition == "superseded" || pausesInSender {
            #expect(await provider.send(update: .init(
                coordinates: .init(latitude: update.coordinates.latitude + 0.00001, longitude: update.coordinates.longitude),
                timestamp: now - 1, accuracy: 15, forceAcceptance: true)) == .accepted)
            let latest = try #require(await provider.snapshot())
            #expect(latest.h3Cell == homeSnapshot.h3Cell)
            #expect(!latest.hasSameObservation(as: homeSnapshot))
            #expect(execution.matchesScheduledFix(homeSnapshot))
        } else if transition == "permission" {
            core.stubStatus = .authorizedWhenInUse
        }

        if pausesInSender { boundary.release.continuation.yield(()) }
        else { gate.release.continuation.yield(()) }
        let eligible = transition == "current"
        #expect(await evaluation.value == eligible)
        #expect(await gate.scheduled == eligible)
        #expect(await sender.sent().map(\.id) == (eligible ? ["watch:scheduled-fix-a"] : []))
    }

    @Test("watch engine retries scheduling failure and suppresses the successful occurrence")
    func watchEngineRetriesSchedulingFailure() async {
        let sender = SequencedWatchSender(results: [false, true])
        let engine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: sender
        )

        let context = NotificationContext(
            now: .now,
            localTZ: centralTime,
            location: CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164),
            placeMark: "Oklahoma City, OK"
        )
        let alerts = [
            makeAlert(id: "failed", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))
        ]

        #expect(await engine.run(ctx: context, alerts: alerts) == false)
        #expect(await engine.run(ctx: context, alerts: alerts))
        #expect(await engine.run(ctx: context, alerts: alerts) == false)
        #expect(await sender.attemptCount() == 2)
    }

    @Test("composer uses server-aligned wording for known alert event types")
    func composerUsesServerAlignedWordingForAlertType() {
        let event = NotificationEvent(
            kind: .watchNotification,
            key: "watch:abc123",
            payload: [
                "watchId": "abc123",
                "title": "Tornado Watch",
                "headline": "Severe storms are possible",
                "placeMark": "Oklahoma City, OK",
                "localDay": "2026-01-02"
            ]
        )

        let message = WatchComposer().compose(event)
        #expect(message.title == "Tornado Watch")
        #expect(message.body == "Conditions are favorable for tornadoes in your area.")
        #expect(message.subtitle == "For your area")
    }

    @Test("composer falls back to generic server-aligned weather alert wording")
    func composerFallsBackToGenericServerAlignedWording() {
        let event = NotificationEvent(
            kind: .watchNotification,
            key: "watch:missing",
            payload: [:]
        )

        let message = WatchComposer().compose(event)
        #expect(message.title == "Weather Alert")
        #expect(message.body == "Weather conditions indicated for your area.")
        #expect(message.subtitle == "For your area")
    }

    @Test("background location change waits for ingestion and respects cancellation", arguments: [false, true])
    func backgroundLocationChange_waitsForUnifiedIngestionBeforeSendingNotification(cancel: Bool) async {
        let sender = RecordingSender()
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: sender
        )
        let context = Self.makeContext()
        let gate = AsyncGate()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                alerts: [makeAlert(id: "watch-1", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))]
            ),
            runGate: gate
        )
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: watchEngine,
            riskChangeEngine: makeRiskChangeEngine(sender: NoopSender()),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: false
                )
            )
        )

        let handleLocationChange = Task { await handler.handleLocationChange() }

        let requestStarted = await waitUntil(timeout: .seconds(5)) {
            await coordinator.requestCount() == 1
        }
        #expect(requestStarted)
        #expect((await sender.sent()).isEmpty)

        let requests = await coordinator.requests()
        #expect(requests.count == 1)
        #expect(requests.first?.trigger == .backgroundLocationChange)

        if cancel { handleLocationChange.cancel() }
        await gate.open()
        await handleLocationChange.value

        #expect((await sender.sent()).count == (cancel ? 0 : 1))
    }

    @Test("background location change skips ingestion when persistent storage is unavailable")
    func backgroundLocationChange_transientPersistenceSkipsIngestion() async {
        let watchSender = RecordingSender()
        let riskSender = RecordingSender()
        let coordinator = RecordingHomeIngestionCoordinator()
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: WatchEngine(
                rule: WatchRule(),
                gate: WatchGate(store: InMemoryNotificationStore()),
                composer: WatchComposer(),
                sender: watchSender
            ),
            riskChangeEngine: makeRiskChangeEngine(sender: riskSender),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: true
                )
            ),
            allowsBackgroundIngestion: { false }
        )

        await handler.handleLocationChange()

        #expect(await coordinator.requestCount() == 0)
        #expect((await watchSender.sent()).isEmpty)
        #expect((await riskSender.sent()).isEmpty)
    }

    @Test("duplicate background location changes do not re-notify the same alert")
    func duplicateBackgroundLocationChangesDoNotRenotifySameAlert() async {
        let sender = RecordingSender()
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: sender
        )
        let context = Self.makeContext()
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: HomeSnapshot(
                locationSnapshot: context.snapshot,
                refreshKey: context.refreshKey,
                alerts: [makeAlert(id: "watch-1", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))]
            )
        )
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: watchEngine,
            riskChangeEngine: makeRiskChangeEngine(sender: NoopSender()),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: false
                )
            )
        )

        await handler.handleLocationChange()
        await handler.handleLocationChange()

        #expect((await sender.sent()).count == 1)
        #expect(await coordinator.requestCount() == 2)
    }

    @Test("background location change sends risk notifications when enabled")
    func backgroundLocationChange_sendsRiskNotificationsWhenEnabled() async throws {
        let watchSender = RecordingSender()
        let riskSender = RecordingSender()
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: watchSender
        )
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: Self.makeLocationChangeSnapshot(
                alerts: [makeAlert(id: "watch-1", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))],
                riskProfileChange: Self.makeRiskChange(
                    previous: Self.makeRiskProfile(storm: .marginal, severe: .allClear, fire: .clear),
                    current: Self.makeRiskProfile(storm: .enhanced, severe: .allClear, fire: .clear)
                )
            )
        )
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: watchEngine,
            riskChangeEngine: makeRiskChangeEngine(sender: riskSender),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: true
                )
            )
        )

        await handler.handleLocationChange()

        #expect((await watchSender.sent()).count == 1)
        #expect((await riskSender.sent()).count == 1)
    }

    @Test("background location change keeps watch evaluation when risk notifications are disabled")
    func backgroundLocationChange_keepsWatchEvaluationWhenRiskNotificationsAreDisabled() async throws {
        let watchSender = RecordingSender()
        let riskSender = RecordingSender()
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: watchSender
        )
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: Self.makeLocationChangeSnapshot(
                alerts: [makeAlert(id: "watch-1", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))],
                riskProfileChange: Self.makeRiskChange(
                    previous: Self.makeRiskProfile(storm: .marginal, severe: .allClear, fire: .clear),
                    current: Self.makeRiskProfile(storm: .enhanced, severe: .allClear, fire: .clear)
                )
            )
        )
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: watchEngine,
            riskChangeEngine: makeRiskChangeEngine(sender: riskSender),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: false
                )
            )
        )

        await handler.handleLocationChange()

        #expect((await watchSender.sent()).count == 1)
        #expect((await riskSender.sent()).isEmpty)
    }

    @Test("background location change suppresses duplicate risk notifications")
    func backgroundLocationChange_suppressesDuplicateRiskNotifications() async {
        let watchSender = RecordingSender()
        let riskSender = RecordingSender()
        let riskStore = InMemoryNotificationStore()
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: InMemoryNotificationStore()),
            composer: WatchComposer(),
            sender: watchSender
        )
        let coordinator = RecordingHomeIngestionCoordinator(
            snapshot: Self.makeLocationChangeSnapshot(
                alerts: [makeAlert(id: "watch-1", issued: .now.addingTimeInterval(-300), ends: .now.addingTimeInterval(3_600))],
                riskProfileChange: Self.makeRiskChange(
                    previous: Self.makeRiskProfile(storm: .marginal, severe: .allClear, fire: .clear),
                    current: Self.makeRiskProfile(storm: .enhanced, severe: .allClear, fire: .clear)
                )
            )
        )
        let handler = BackgroundLocationChangeHandler(
            coordinator: coordinator,
            watchEngine: watchEngine,
            riskChangeEngine: makeRiskChangeEngine(sender: riskSender, store: riskStore),
            notificationSettingsProvider: StaticSettingsProvider(
                settings: .init(
                    morningSummariesEnabled: false,
                    mesoNotificationsEnabled: false,
                    riskChangeNotificationsEnabled: true
                )
            )
        )

        await handler.handleLocationChange()
        await handler.handleLocationChange()

        #expect((await watchSender.sent()).count == 1)
        #expect((await riskSender.sent()).count == 1)
        #expect(await coordinator.requestCount() == 2)
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int = 0, tz: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        let components = DateComponents(
            calendar: calendar,
            timeZone: tz,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return calendar.date(from: components)!
    }

    private func makeAlert(
        id: String,
        issued: Date,
        ends: Date,
        title: String = "Tornado Watch",
        headline: String = "Severe storms are possible"
    ) -> AlertDTO {
        AlertDTO(
            id: id,
            messageId: id,
            title: title,
            headline: headline,
            issued: issued,
            expires: ends,
            ends: ends,
            messageType: "Alert",
            sender: "NWS Norman",
            severity: "Severe",
            urgency: "Immediate",
            certainty: "Observed",
            description: "",
            instruction: nil,
            response: nil,
            areaSummary: "Oklahoma",
            tornadoDetection: nil,
            tornadoDamageThreat: nil,
            maxWindGust: nil,
            maxHailSize: nil,
            windThreat: nil,
            hailThreat: nil,
            thunderstormDamageThreat: nil,
            flashFloodDetection: nil,
            flashFloodDamageThreat : nil
        )
    }

    private static func makeContext() -> LocationContext {
        let coordinates = CLLocationCoordinate2D(latitude: 35.4676, longitude: -97.5164)
        let snapshot = LocationSnapshot(
            coordinates: coordinates,
            timestamp: .now,
            accuracy: 50,
            placemarkSummary: "Oklahoma City, OK",
            h3Cell: 123_456
        )
        let grid = GridPointSnapshot(
            nwsId: "OUN/10,20",
            latitude: coordinates.latitude,
            longitude: coordinates.longitude,
            gridId: "OUN",
            gridX: 10,
            gridY: 20,
            forecastURL: nil,
            forecastHourlyURL: nil,
            forecastGridDataURL: nil,
            observationStationsURL: nil,
            city: "Oklahoma City",
            state: "OK",
            timeZoneId: "America/Chicago",
            radarStationId: nil,
            forecastZone: "OKZ025",
            countyCode: "OKC109",
            fireZone: "OKZ025",
            countyLabel: "Oklahoma",
            fireZoneLabel: "Central Oklahoma"
        )
        return LocationContext(snapshot: snapshot, h3Cell: 123_456, grid: grid)
    }

    private static func makeLocationChangeSnapshot(
        alerts: [AlertDTO] = [],
        riskProfileChange: RiskProfileChange? = nil
    ) -> HomeSnapshot {
        let context = Self.makeContext()
        return HomeSnapshot(
            locationSnapshot: context.snapshot,
            refreshKey: context.refreshKey,
            stormRisk: .enhanced,
            severeRisk: .allClear,
            fireRisk: .clear,
            riskProfileChange: riskProfileChange,
            alerts: alerts
        )
    }

    private static func makeRiskChange(
        projectionKey: String = "projection:alpha",
        previous: RiskProfile,
        current: RiskProfile,
        locationSummary: String = "Oklahoma City, OK"
    ) -> RiskProfileChange {
        RiskProfileChange(
            previous: previous,
            current: current,
            projectionKey: projectionKey,
            locationSummary: locationSummary
        )!
    }

    private static func makeRiskProfile(
        storm: StormRiskLevel,
        severe: SevereWeatherThreat,
        fire: FireRiskLevel
    ) -> RiskProfile {
        RiskProfile(stormRisk: storm, severeRisk: severe, fireRisk: fire)
    }
}

private struct StaticSettingsProvider: NotificationSettingsProviding {
    let settings: NotificationSettings

    func current() async -> NotificationSettings {
        settings
    }
}

private struct NoopSender: NotificationSending {
    func send(title: String, body: String, subtitle: String, id: String) async -> Bool { true }
}

private actor SequencedWatchSender: NotificationSending {
    private var results: [Bool]
    private var attempts = 0

    init(results: [Bool]) {
        self.results = results
    }

    func send(title: String, body: String, subtitle: String, id: String) async -> Bool {
        attempts += 1
        return results.removeFirst()
    }

    func attemptCount() -> Int { attempts }
}

private func makeRiskChangeEngine<Sender: NotificationSending>(
    sender: Sender,
    store: any NotificationStateStoring = InMemoryNotificationStore()
) -> RiskChangeEngine {
    RiskChangeEngine(
        rule: RiskChangeRule(),
        gate: RiskChangeGate(store: store),
        composer: RiskChangeComposer(),
        sender: sender
    )
}

actor InMemoryNotificationStore: NotificationStateStoring {
    private var stamp: String?

    init(stamp: String? = nil) {
        self.stamp = stamp
    }

    func lastStamp() async -> String? { stamp }
    func setLastStamp(_ stamp: String) async { self.stamp = stamp }
}

actor RecordingSender: NotificationSending {
    struct SentNotification: Sendable {
        let title: String
        let body: String
        let subtitle: String
        let id: String
    }

    private var notifications: [SentNotification] = []

    func send(title: String, body: String, subtitle: String, id: String) async -> Bool {
        notifications.append(.init(title: title, body: body, subtitle: subtitle, id: id))
        return true
    }

    func sent() -> [SentNotification] {
        notifications
    }
}

private actor RecordingHomeIngestionCoordinator: HomeIngestionCoordinating {
    private let snapshot: HomeSnapshot
    private let runGate: AsyncGate?
    private var submittedRequests: [HomeIngestionRequest] = []

    init(
        snapshot: HomeSnapshot = .empty,
        runGate: AsyncGate? = nil
    ) {
        self.snapshot = snapshot
        self.runGate = runGate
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

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot {
        _ = progress
        _ = publication
        submittedRequests.append(request)
        if let runGate {
            await runGate.wait()
        }
        return snapshot
    }

    func requests() -> [HomeIngestionRequest] {
        submittedRequests
    }

    func requestCount() -> Int {
        submittedRequests.count
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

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

private func waitUntil(
    timeout: Duration = .seconds(1),
    interval: Duration = .milliseconds(20),
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}
