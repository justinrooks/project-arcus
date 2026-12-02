import Foundation
import Testing
import UIKit
import ArcusCore
@testable import SkyAware

@Suite("Remote hot-alert handler")
struct RemoteHotAlertHandlerTests {
    @Test("shared APNs payload canonical key decodes into remote alert context")
    func sharedPayloadCanonicalKeyDecodeIntoRemoteAlertContext() {
        let userInfo: [AnyHashable: Any] = [
            "arcusAlertId": "99999999-8888-7777-6666-555555555555",
            "revisionSent": "2026-05-20T12:34:56Z"
        ]

        let context = HomeRemoteAlertContext(userInfo: userInfo)

        #expect(context?.alertID == "99999999-8888-7777-6666-555555555555")
        #expect(context?.revisionSent == ISO8601DateFormatter().date(from: "2026-05-20T12:34:56Z"))
    }

    @Test("shared APNs payload keys decode into remote alert context")
    func sharedPayloadKeysDecodeIntoRemoteAlertContext() {
        let userInfo: [AnyHashable: Any] = [
            "arcusAlertId": "99999999-8888-7777-6666-555555555555",
            "alertID": "11111111-2222-3333-4444-555555555555",
            "seriesId": "11111111-2222-3333-4444-555555555555",
            "revisionSent": "2026-05-20T12:34:56Z"
        ]

        let context = HomeRemoteAlertContext(userInfo: userInfo)

        #expect(context?.alertID == "99999999-8888-7777-6666-555555555555")
        #expect(context?.revisionSent == ISO8601DateFormatter().date(from: "2026-05-20T12:34:56Z"))
    }

    @Test("canonical alert id falls back when shared payload decode fails")
    func canonicalAlertIDFallsBackWhenSharedPayloadDecodeFails() {
        let userInfo: [AnyHashable: Any] = [
            "arcusAlertId": "99999999-8888-7777-6666-555555555555",
            "revisionSent": "not-an-iso-date"
        ]

        let context = HomeRemoteAlertContext(userInfo: userInfo)

        #expect(context?.alertID == "99999999-8888-7777-6666-555555555555")
        #expect(context?.revisionSent == nil)
    }

    @Test("numeric APNs revision date decodes from Swift reference date seconds")
    func numericAPNsRevisionDateDecodesFromSwiftReferenceDateSeconds() {
        let userInfo: [AnyHashable: Any] = [
            "aps": [
                "alert": [
                    "title": "Tornado Warning",
                    "subtitle": "Includes your location",
                    "body": "Tornado danger in your area."
                ]
            ],
            "arcusAlertId": "99999999-8888-7777-6666-555555555555",
            "revisionSent": NSNumber(value: 802_204_200)
        ]

        let context = HomeRemoteAlertContext(userInfo: userInfo)

        #expect(context?.alertID == "99999999-8888-7777-6666-555555555555")
        #expect(context?.revisionSent == Date(timeIntervalSinceReferenceDate: 802_204_200))
    }

    @Test("numeric APNs revision date decodes from standard epoch seconds")
    func numericAPNsRevisionDateDecodesFromStandardEpochSeconds() {
        let userInfo: [AnyHashable: Any] = [
            "aps": [
                "alert": [
                    "title": "Tornado Warning",
                    "subtitle": "Includes your location",
                    "body": "Tornado danger in your area."
                ]
            ],
            "arcusAlertId": "99999999-8888-7777-6666-555555555555",
            "revisionSent": NSNumber(value: 1_711_282_900)
        ]

        let context = HomeRemoteAlertContext(userInfo: userInfo)

        #expect(context?.alertID == "99999999-8888-7777-6666-555555555555")
        #expect(context?.revisionSent == Date(timeIntervalSince1970: 1_711_282_900))
    }

    @Test("background receipt maps to newData when the targeted alert becomes locally available")
    func backgroundReceipt_returnsNewData() async throws {
        let revisionSent = Date(timeIntervalSince1970: 1_776_438_000)
        let alertID = "123e4567-e89b-12d3-a456-426614174001"
        let alert = makeAlert(id: alertID.uppercased(), revisionSent: revisionSent)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [nil, alert])
        let widgetDriver = RecordingWidgetSnapshotRefreshDriver()
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            widgetSnapshotRefreshDriver: widgetDriver
        )

        let result = await handler.handleRemoteNotification(
            .init(alertID: alertID, revisionSent: revisionSent)
        )

        #expect(result == .newData)
        let request = try #require(await coordinator.requests().first)
        #expect(request.trigger == .remoteHotAlertReceived)
        #expect(request.remoteAlertContext == .init(alertID: alertID, revisionSent: revisionSent))
        #expect(await widgetDriver.refreshCallCount() == 1)
    }

    @Test("background receipt maps to noData when the local alert already matches the pushed revision")
    func backgroundReceipt_returnsNoData() async {
        let revisionSent = Date(timeIntervalSince1970: 1_776_438_000)
        let alert = makeAlert(id: "alert-123", revisionSent: revisionSent)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [alert, alert])
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState
        )

        let result = await handler.handleRemoteNotification(
            .init(alertID: "alert-123", revisionSent: revisionSent)
        )

        #expect(result == .noData)
    }

    @Test("background receipt maps to failed when the targeted alert is still unavailable after ingestion")
    func backgroundReceipt_returnsFailed() async {
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [nil, nil])
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState
        )

        let result = await handler.handleRemoteNotification(
            .init(
                alertID: "alert-123",
                revisionSent: ISO8601DateFormatter().date(from: "2026-04-17T15:00:00Z")
            )
        )

        #expect(result == .failed)
    }

    @Test("background receipt skips ingestion while persistence is transient")
    func backgroundReceipt_transientPersistenceSkipsIngestion() async {
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [])
        let widgetDriver = RecordingWidgetSnapshotRefreshDriver()
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            widgetSnapshotRefreshDriver: widgetDriver,
            allowsBackgroundIngestion: { false }
        )

        let result = await handler.handleRemoteNotification(
            .init(alertID: "alert-123", revisionSent: nil)
        )

        #expect(result == .failed)
        #expect(await coordinator.requests().isEmpty)
        #expect(await widgetDriver.refreshCallCount() == 0)
    }

    @Test("background receipt rechecks protected data after an unlocked launch")
    func backgroundReceipt_lockedAfterLaunchSkipsIngestion() async {
        let permission = MutableBackgroundIngestionPermission(isAllowed: true)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [])
        let widgetDriver = RecordingWidgetSnapshotRefreshDriver()
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            widgetSnapshotRefreshDriver: widgetDriver,
            allowsBackgroundIngestion: { await permission.isAllowed() }
        )
        await permission.setAllowed(false)

        let result = await handler.handleRemoteNotification(
            .init(alertID: "alert-123", revisionSent: nil)
        )

        #expect(result == .failed)
        #expect(await coordinator.requests().isEmpty)
        #expect(await widgetDriver.refreshCallCount() == 0)
    }

    @Test("notification open publishes focus without Home ingestion or widget work")
    func notificationOpen_publishesFocusRequest() async throws {
        let revisionSent = Date(timeIntervalSince1970: 1_776_438_000)
        let alert = makeAlert(id: "alert-open", revisionSent: revisionSent)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [alert])
        let widgetDriver = RecordingWidgetSnapshotRefreshDriver()
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            widgetSnapshotRefreshDriver: widgetDriver
        )

        await handler.handleNotificationOpen(
            .init(alertID: "alert-open", revisionSent: revisionSent)
        )

        #expect(await coordinator.requests().isEmpty)

        await MainActor.run {
            #expect(presentationState.focusRequest?.alertID == "alert-open")
            #expect(presentationState.focusRequest?.alert == alert)
        }
        #expect(await widgetDriver.refreshCallCount() == 0)
    }

    @Test("foreground notification open remains functional while persistence is transient")
    func notificationOpen_transientPersistenceStillHandlesForegroundIntent() async throws {
        let revisionSent = Date(timeIntervalSince1970: 1_776_438_000)
        let alert = makeAlert(id: "alert-open", revisionSent: revisionSent)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [alert])
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            allowsBackgroundIngestion: { false }
        )

        await handler.handleNotificationOpen(
            .init(alertID: "alert-open", revisionSent: revisionSent)
        )

        #expect(await coordinator.requests().isEmpty)
        await MainActor.run {
            #expect(presentationState.focusRequest?.alertID == "alert-open")
            #expect(presentationState.focusRequest?.alert == alert)
        }
    }

    @Test("Typed NWS resource identity and freshness decode without legacy keys")
    func typedNWSOpenDecoding() {
        let context = HomeRemoteAlertContext(userInfo: [
            "productKind": "nwsAlert", "resourceID": "123e4567-e89b-12d3-a456-426614174000",
            "revisionSent": "2026-05-20T12:34:56Z"
        ])
        #expect(context?.alertID == "123e4567-e89b-12d3-a456-426614174000")
        #expect(context?.revisionSent == ISO8601DateFormatter().date(from: "2026-05-20T12:34:56Z"))
    }

    @Test("Typed non-NWS, unknown, and conflicting payloads cannot enter NWS routing", arguments: ["mesoscaleDiscussion", "unknown", "nwsAlert"])
    func typedPayloadRejectsInvalidRouting(kind: String) {
        let context = HomeRemoteAlertContext(userInfo: [
            "productKind": kind, "resourceID": "resource-one",
            "arcusAlertId": kind == "nwsAlert" ? "resource-two" : "resource-one"
        ])
        #expect(context == nil)
    }

    @Test("Unavailable resolution still publishes a consumable focus outcome")
    func notificationOpenUnavailable() async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let coordinator = RecordingHomeIngestionCoordinator()
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator, arcusAlerts: StubArcusAlertStore(alerts: [nil]), presentationState: state
        )
        await handler.handleNotificationOpen(.init(alertID: "missing"))
        await MainActor.run {
            #expect(state.focusRequest?.alertID == "missing")
            #expect(state.focusRequest?.alert == nil)
        }
        #expect(await coordinator.requests().isEmpty)
    }

    @Test("A slow earlier open cannot replace a newer notification focus")
    func notificationOpenLatestIntentWins() async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let store = GatedNotificationResolver()
        let handler = RemoteHotAlertHandler(
            coordinator: RecordingHomeIngestionCoordinator(), arcusAlerts: store, presentationState: state
        )
        let first = Task { await handler.handleNotificationOpen(.init(alertID: "first")) }
        await store.waitUntilFirstStarted()
        await handler.handleNotificationOpen(.init(alertID: "second"))
        await store.releaseFirst()
        await first.value
        await MainActor.run { #expect(state.focusRequest?.alertID == "second") }
    }

    @Test("Cancelled notification opens do not publish focus")
    func cancelledOpenDoesNotPublish() async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let store = GatedNotificationResolver()
        let handler = RemoteHotAlertHandler(
            coordinator: RecordingHomeIngestionCoordinator(), arcusAlerts: store, presentationState: state
        )
        let open = Task { await handler.handleNotificationOpen(.init(alertID: "first")) }
        await store.waitUntilFirstStarted()
        open.cancel()
        await store.releaseFirst()
        await open.value
        await MainActor.run { #expect(state.focusRequest == nil) }
    }

    @Test("presentation state clears the matching focus request after it is consumed")
    @MainActor
    func presentationStateClearsMatchingFocusRequest() {
        let state = RemoteAlertPresentationState()
        let alert = makeAlert(id: "alert-open", revisionSent: Date(timeIntervalSince1970: 1_776_438_000))
        state.present(alertID: "alert-open", alert: alert)
        let requestID = state.focusRequest?.id

        state.clearFocusRequest(id: requestID)

        #expect(state.focusRequest == nil)
    }

    @Test("presentation state keeps newer focus request when an older request is consumed")
    @MainActor
    func presentationStateKeepsNewerFocusRequest() throws {
        let state = RemoteAlertPresentationState()
        let firstAlert = makeAlert(id: "first-alert", revisionSent: Date(timeIntervalSince1970: 1_776_438_000))
        let secondAlert = makeAlert(id: "second-alert", revisionSent: Date(timeIntervalSince1970: 1_776_438_100))
        state.present(alertID: "first-alert", alert: firstAlert)
        let firstRequestID = try #require(state.focusRequest?.id)
        state.present(alertID: "second-alert", alert: secondAlert)

        state.clearFocusRequest(id: firstRequestID)

        #expect(state.focusRequest?.alertID == "second-alert")
        #expect(state.focusRequest?.alert == secondAlert)
    }

    @Test("remote notification returns newData when widget snapshot refresh fails")
    func backgroundReceipt_refreshFailureDoesNotChangeApnsResult() async {
        let revisionSent = Date(timeIntervalSince1970: 1_776_438_000)
        let alertID = "123e4567-e89b-12d3-a456-426614174001"
        let alert = makeAlert(id: alertID, revisionSent: revisionSent)
        let coordinator = RecordingHomeIngestionCoordinator()
        let alertStore = StubArcusAlertStore(alerts: [nil, alert])
        let widgetDriver = RecordingWidgetSnapshotRefreshDriver(error: TestError.refreshFailed)
        let presentationState = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator,
            arcusAlerts: alertStore,
            presentationState: presentationState,
            widgetSnapshotRefreshDriver: widgetDriver
        )

        let result = await handler.handleRemoteNotification(.init(alertID: alertID, revisionSent: revisionSent))

        #expect(result == .newData)
        #expect(await widgetDriver.refreshCallCount() == 1)
    }

    @Test("typed meso routing preserves identity and rejects conflicting or incomplete payloads")
    func typedMesoRouting() {
        #expect(RemoteNotificationContext(userInfo: ["productKind": "mesoscaleDiscussion", "resourceID": "SPC-MD-2035-1234"])
            == .mesoscaleDiscussion(productID: "SPC-MD-2035-1234"))
        #expect(RemoteNotificationContext(userInfo: ["productKind": "mesoscaleDiscussion", "resourceID": "SPC-MD-2035-1234", "arcusAlertId": "legacy"]) == nil)
        #expect(RemoteNotificationContext(userInfo: ["productKind": "mesoscaleDiscussion"]) == nil)
        #expect(RemoteNotificationContext(userInfo: ["productKind": "unknown", "resourceID": "target"]) == nil)
        #expect(RemoteNotificationContext(userInfo: ["productKind": "nwsAlert", "resourceID": "alert"])
            == .nwsAlert(.init(alertID: "alert")))
        #expect(RemoteNotificationContext(userInfo: ["arcusAlertId": "legacy"])
            == .nwsAlert(.init(alertID: "legacy")))
    }

    @Test("meso focus publishes resolved or unavailable detail without unrelated work", arguments: [true, false])
    func mesoOpenDoesNotWaitForHome(available: Bool) async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let coordinator = RecordingHomeIngestionCoordinator()
        let widgets = RecordingWidgetSnapshotRefreshDriver()
        let resolver = StubRemoteMesoResolver(available: available)
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator, arcusAlerts: StubArcusAlertStore(alerts: []),
            presentationState: state, arcusMesos: resolver, widgetSnapshotRefreshDriver: widgets
        )
        await handler.handleNotificationOpen(.mesoscaleDiscussion(productID: "SPC-MD-2035-1234"))
        await MainActor.run {
            #expect(state.focusRequest?.alertID == "SPC-MD-2035-1234")
            #expect(state.focusRequest?.isMeso == true)
            #expect((state.focusRequest?.meso != nil) == available)
        }
        #expect(await coordinator.requests().isEmpty)
        #expect(await widgets.refreshCallCount() == 0)
    }

    @Test("meso background receipt accepts target then reconciles complete Home before widgets")
    func mesoReceiptAndReplay() async throws {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let coordinator = RecordingHomeIngestionCoordinator(gated: true)
        let widgets = RecordingWidgetSnapshotRefreshDriver()
        let resolver = StubRemoteMesoResolver()
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator, arcusAlerts: StubArcusAlertStore(alerts: []),
            presentationState: state, arcusMesos: resolver, widgetSnapshotRefreshDriver: widgets
        )
        let context = RemoteNotificationContext.mesoscaleDiscussion(productID: "SPC-MD-2035-1234")
        let receipt = Task { await handler.handleRemoteNotification(context) }
        await coordinator.waitUntilStarted()
        #expect(await resolver.acceptedNotificationMeso(productID: "SPC-MD-2035-1234") != nil)
        #expect(await widgets.refreshCallCount() == 0)
        await coordinator.release()
        #expect(await receipt.value == .newData)
        #expect(await handler.handleRemoteNotification(context) == .noData)
        let requests = await coordinator.requests()
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.trigger == .remoteHotAlertReceived && $0.remoteAlertContext == nil })
        #expect(await widgets.refreshCallCount() == 2)
        await MainActor.run { #expect(state.focusRequest == nil) }
    }

    @Test("meso background receipt respects storage gate and unavailable targets", arguments: [true, false])
    func mesoReceiptFailure(isAllowed: Bool) async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let coordinator = RecordingHomeIngestionCoordinator()
        let widgets = RecordingWidgetSnapshotRefreshDriver()
        let resolver = StubRemoteMesoResolver(available: false)
        let handler = RemoteHotAlertHandler(
            coordinator: coordinator, arcusAlerts: StubArcusAlertStore(alerts: []),
            presentationState: state, arcusMesos: resolver, widgetSnapshotRefreshDriver: widgets,
            allowsBackgroundIngestion: { isAllowed }
        )
        #expect(await handler.handleRemoteNotification(.mesoscaleDiscussion(productID: "missing")) == .failed)
        #expect(await resolver.resolveCount == (isAllowed ? 1 : 0))
        #expect(await coordinator.requests().isEmpty)
        #expect(await widgets.refreshCallCount() == 0)
    }

    @Test("latest open wins across meso and NWS kinds", arguments: [true, false])
    func mesoAndNWSOpenOrdering(mesoFirst: Bool) async {
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let mesos = StubRemoteMesoResolver(gated: mesoFirst)
        let alerts = GatedNotificationResolver()
        let handler = RemoteHotAlertHandler(
            coordinator: RecordingHomeIngestionCoordinator(), arcusAlerts: alerts,
            presentationState: state, arcusMesos: mesos
        )
        let first = Task {
            if mesoFirst { await handler.handleNotificationOpen(.mesoscaleDiscussion(productID: "meso")) }
            else { await handler.handleNotificationOpen(.init(alertID: "first")) }
        }
        if mesoFirst {
            await mesos.waitUntilStarted()
            await handler.handleNotificationOpen(.init(alertID: "second"))
            await mesos.release()
        } else {
            await alerts.waitUntilFirstStarted()
            await handler.handleNotificationOpen(.mesoscaleDiscussion(productID: "meso"))
            await alerts.releaseFirst()
        }
        await first.value
        await MainActor.run {
            #expect(state.focusRequest?.alertID == (mesoFirst ? "second" : "meso"))
            #expect(state.focusRequest?.isMeso == !mesoFirst)
        }
    }

    @Test("deadline completes a stalled resolver and suppresses late receipt follow-up")
    func deadlineBoundsStalledMeso() async {
        let deadline = ReceiptTestGate()
        let receipt = RemoteNotificationReceipt(sleepUntil: { _ in await deadline.wait() })
        let resolver = StubRemoteMesoResolver(gated: true)
        let coordinator = RecordingHomeIngestionCoordinator()
        let widget = RecordingWidgetSnapshotRefreshDriver()
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(coordinator: coordinator,
            arcusAlerts: StubArcusAlertStore(alerts: []), presentationState: state,
            arcusMesos: resolver, widgetSnapshotRefreshDriver: widget)
        let task = Task { await handler.handleRemoteNotification(
            .mesoscaleDiscussion(productID: "SPC-MD-2035-1234"), receipt: receipt) }
        await resolver.waitUntilStarted()
        await deadline.open()
        #expect(await task.value == .failed)
        await resolver.release()
        await receipt.waitForWorkExitForTesting()
        #expect(await receipt.run { .newData } == .failed)
        #expect(await coordinator.requests().isEmpty)
        #expect(await widget.refreshCallCount() == 0)
    }

    @Test("expiry preserves an accepted meso while optional reconciliation is stalled")
    func expiryPreservesAcceptedMeso() async {
        let deadline = ReceiptTestGate()
        let receipt = RemoteNotificationReceipt(sleepUntil: { _ in await deadline.wait() })
        let coordinator = RecordingHomeIngestionCoordinator(gated: true)
        let widget = RecordingWidgetSnapshotRefreshDriver()
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(coordinator: coordinator,
            arcusAlerts: StubArcusAlertStore(alerts: []), presentationState: state,
            arcusMesos: StubRemoteMesoResolver(), widgetSnapshotRefreshDriver: widget)
        let task = Task { await handler.handleRemoteNotification(
            .mesoscaleDiscussion(productID: "SPC-MD-2035-1234"), receipt: receipt) }
        await coordinator.waitUntilStarted()
        await deadline.open()
        #expect(await task.value == .newData)
        await coordinator.release()
        await receipt.waitForWorkExitForTesting()
        #expect(await widget.refreshCallCount() == 0)
    }

    @Test("NWS acceptance is retained before later coordinator work expires")
    func expiryPreservesAcceptedNWS() async {
        let deadline = ReceiptTestGate()
        let receipt = RemoteNotificationReceipt(sleepUntil: { _ in await deadline.wait() })
        let revision = Date(timeIntervalSince1970: 1_776_438_000)
        let coordinator = RecordingHomeIngestionCoordinator(gated: true,
            acceptedNWS: makeAlert(id: "accepted", revisionSent: revision))
        let state = await MainActor.run { RemoteAlertPresentationState() }
        let handler = RemoteHotAlertHandler(coordinator: coordinator,
            arcusAlerts: StubArcusAlertStore(alerts: [nil, makeAlert(id: "accepted", revisionSent: revision)]),
            presentationState: state)
        let task = Task { await handler.handleRemoteNotification(
            .nwsAlert(.init(alertID: "accepted", revisionSent: revision)), receipt: receipt) }
        await coordinator.waitUntilStarted()
        await deadline.open()
        #expect(await task.value == .newData)
        await coordinator.release()
        await receipt.waitForWorkExitForTesting()
    }

    @Test("cancellation before registration wins without starting work")
    func cancelledBeforeRegistration() async {
        let gate = ReceiptTestGate()
        let receipt = RemoteNotificationReceipt()
        let task = Task {
            await gate.wait()
            return await receipt.run { Issue.record("Cancelled receipt started work"); return .newData }
        }
        task.cancel()
        await gate.open()
        #expect(await task.value == .failed)
    }

    @Test("completion and expiry arbitrate once", arguments: [true, false])
    func completionDeadlineArbitration(successFirst: Bool) async {
        let receipt = RemoteNotificationReceipt()
        if successFirst { await receipt.finish(.newData) }
        await receipt.finish()
        await receipt.finish(.noData)
        #expect(await receipt.run { .newData } == (successFirst ? .newData : .failed))
    }

    @Test("entry time is included and HTTP receives a reserved remaining budget")
    func receiptBudgetStartsAtEntry() async {
        let start = ContinuousClock.now
        let receipt = RemoteNotificationReceipt(start: start)
        let context = await receipt.executionContext
        #expect(context.budget.workDeadline == start + .seconds(23))
        #expect(context.budget.completionDeadline == start + .seconds(25))
        #expect(context.budget.admission(for: .seconds(120), at: start, isCancelled: false) == .insufficientTime)
        let expired = RemoteNotificationReceipt(start: start - .seconds(30))
        do { try await expired.checkActive(); Issue.record("Expired receipt admitted work") }
        catch { #expect(error is CancellationError) }
        let result = await receipt.run {
            #expect(BackgroundRefreshExecutionContext.current?.budget.workDeadline == context.budget.workDeadline)
            #expect(HTTPExecutionMode.current == .background)
            return .noData
        }
        #expect(result == .noData)
    }

    private func makeAlert(id: String, revisionSent: Date) -> AlertDTO {
        AlertDTO(
            id: id,
            messageId: "urn:\(id)",
            currentRevisionSent: revisionSent,
            title: "Tornado Warning",
            headline: "Immediate action required",
            issued: revisionSent,
            expires: revisionSent.addingTimeInterval(3_600),
            ends: revisionSent.addingTimeInterval(3_600),
            messageType: "Alert",
            sender: "NWS Denver",
            severity: "Extreme",
            urgency: "Immediate",
            certainty: "Observed",
            description: "Test warning",
            instruction: nil,
            response: nil,
            areaSummary: "Denver Metro",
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
}

private actor MutableBackgroundIngestionPermission {
    private var allowed: Bool

    init(isAllowed: Bool) {
        allowed = isAllowed
    }

    func isAllowed() -> Bool {
        allowed
    }

    func setAllowed(_ isAllowed: Bool) {
        allowed = isAllowed
    }
}

@Suite("Remote alert widget snapshot refresh driver")
struct RemoteAlertWidgetSnapshotRefreshDriverTests {
    @Test("uses latest projection fallback and active-alert targeted refresh scope")
    func refreshFromLatestProjection_usesFallbackAndTargetedScope() async throws {
        let generatedAt = Date(timeIntervalSince1970: 2_500)
        let projection = makeProjection(
            stormRisk: .enhanced,
            severeRisk: .tornado(probability: 0.2),
            fireRisk: .critical,
            alerts: [makeRemoteAlert(id: "alert-1", revisionSent: generatedAt)],
            mesos: [],
            updatedAt: Date(timeIntervalSince1970: 2_400),
            lastHotAlertsLoadAt: Date(timeIntervalSince1970: 2_100)
        )
        let projectionReader = StubLatestProjectionReader(latest: projection)
        let widgetRefresher = RecordingWidgetSnapshotRefresher()
        let driver = RemoteAlertWidgetSnapshotRefreshDriver(
            projectionStore: projectionReader,
            widgetSnapshotRefresher: widgetRefresher
        )

        try await driver.refreshFromLatestProjection(generatedAt: generatedAt)

        let call = try #require(widgetRefresher.lastCall())
        #expect(call.scope == .activeAlertProjection)
        #expect(call.input.generatedAt == generatedAt)
        #expect(call.input.snapshotTimestamp == projection.lastHotAlertsLoadAt)
        #expect(call.input.stormRisk == projection.stormRisk)
        #expect(call.input.severeRisk == projection.severeRisk)
        // A fallback regional projection has no committed Fire point or source window.
        #expect(call.input.fireRisk == nil)
        #expect(call.input.alerts == projection.activeAlerts)
        #expect(call.input.mesos == projection.activeMesos)
    }

    @Test("does not request widget refresh when latest projection fallback is unavailable")
    func refreshFromLatestProjection_noFallbackProjection_skipsRefresh() async throws {
        let projectionReader = StubLatestProjectionReader(latest: nil)
        let widgetRefresher = RecordingWidgetSnapshotRefresher()
        let driver = RemoteAlertWidgetSnapshotRefreshDriver(
            projectionStore: projectionReader,
            widgetSnapshotRefresher: widgetRefresher
        )

        try await driver.refreshFromLatestProjection(generatedAt: Date(timeIntervalSince1970: 2_600))

        #expect(widgetRefresher.refreshCallCount() == 0)
    }

    @Test("does not refresh widgets when the latest projection lacks an accepted hot timestamp")
    func refreshFromLatestProjection_withoutAcceptedHotTimestamp_skipsRefresh() async throws {
        let projection = makeProjection(
            stormRisk: .enhanced,
            severeRisk: .tornado(probability: 0.2),
            alerts: [makeRemoteAlert(id: "alert-1", revisionSent: Date(timeIntervalSince1970: 2_000))],
            mesos: [],
            lastHotAlertsLoadAt: nil
        )
        let widgetRefresher = RecordingWidgetSnapshotRefresher()
        let driver = RemoteAlertWidgetSnapshotRefreshDriver(
            projectionStore: StubLatestProjectionReader(latest: projection),
            widgetSnapshotRefresher: widgetRefresher
        )

        try await driver.refreshFromLatestProjection(generatedAt: Date(timeIntervalSince1970: 2_600))

        #expect(widgetRefresher.refreshCallCount() == 0)
    }

    private func makeProjection(
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel? = nil,
        alerts: [AlertDTO],
        mesos: [MdDTO],
        updatedAt: Date = Date(timeIntervalSince1970: 2_100),
        lastHotAlertsLoadAt: Date? = Date(timeIntervalSince1970: 2_100)
    ) -> HomeProjectionRecord {
        HomeProjectionRecord(
            id: UUID(),
            projectionKey: "key",
            latitude: 39.0,
            longitude: -104.0,
            h3Cell: 123,
            countyCode: "COC001",
            forecastZone: "COZ001",
            fireZone: "COZ201",
            placemarkSummary: "Denver, CO",
            timeZoneId: "America/Denver",
            locationTimestamp: Date(timeIntervalSince1970: 2_000),
            createdAt: Date(timeIntervalSince1970: 2_000),
            updatedAt: updatedAt,
            lastViewedAt: nil,
            weather: nil,
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            fireRisk: fireRisk,
            activeAlerts: alerts,
            activeMesos: mesos,
            lastHotAlertsLoadAt: lastHotAlertsLoadAt,
            lastSlowProductsLoadAt: Date(timeIntervalSince1970: 2_080),
            lastWeatherLoadAt: Date(timeIntervalSince1970: 2_050)
        )
    }
}

private func makeRemoteAlert(id: String, revisionSent: Date) -> AlertDTO {
    AlertDTO(
        id: id,
        messageId: "urn:\(id)",
        currentRevisionSent: revisionSent,
        title: "Tornado Warning",
        headline: "Immediate action required",
        issued: revisionSent,
        expires: revisionSent.addingTimeInterval(3_600),
        ends: revisionSent.addingTimeInterval(3_600),
        messageType: "Alert",
        sender: "NWS Denver",
        severity: "Extreme",
        urgency: "Immediate",
        certainty: "Observed",
        description: "Test warning",
        instruction: nil,
        response: nil,
        areaSummary: "Denver Metro",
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

private enum TestError: Error {
    case refreshFailed
}

private actor RecordingHomeIngestionCoordinator: HomeIngestionCoordinating {
    private var submittedRequests: [HomeIngestionRequest] = []
    private var gated: Bool
    private let acceptedNWS: AlertDTO?
    private var started = false
    private var gate: CheckedContinuation<Void, Never>?
    private var startedWaiter: CheckedContinuation<Void, Never>?

    init(gated: Bool = false, acceptedNWS: AlertDTO? = nil) {
        self.gated = gated; self.acceptedNWS = acceptedNWS
    }

    func waitUntilStarted() async {
        if !started { await withCheckedContinuation { startedWaiter = $0 } }
    }

    func release() { gated = false; gate?.resume(); gate = nil }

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
        if let acceptedNWS { await RemoteAlertAcceptance.observer?(acceptedNWS) }
        started = true
        startedWaiter?.resume(); startedWaiter = nil
        if gated { await withCheckedContinuation { gate = $0 } }
        return .empty
    }

    func requests() -> [HomeIngestionRequest] {
        submittedRequests
    }
}

private actor StubArcusAlertStore: RemoteAlertResolving {
    private var alerts: [AlertDTO?]

    init(alerts: [AlertDTO?]) {
        self.alerts = alerts
    }

    func getActiveAlerts(context: LocationContext) async throws -> [AlertDTO] {
        []
    }

    func getActiveWarningGeometries(on date: Date) async throws -> [ActiveWarningGeometry] {
        []
    }

    func resolveNotificationAlert(_ context: HomeRemoteAlertContext) async throws -> AlertDTO? {
        try await getAlert(id: context.alertID)
    }

    func getAlert(id: String) async throws -> AlertDTO? {
        guard alerts.isEmpty == false else { return nil }
        return alerts.removeFirst()
    }
}

private actor RecordingWidgetSnapshotRefreshDriver: RemoteHotAlertHandler.WidgetSnapshotRefreshDriving {
    private let error: Error?
    private var callCount = 0

    init(error: Error? = nil) {
        self.error = error
    }

    func refreshFromLatestProjection(generatedAt: Date) async throws {
        callCount += 1
        if let error {
            throw error
        }
    }

    func refreshCallCount() -> Int {
        callCount
    }
}

private actor StubLatestProjectionReader: LatestHomeProjectionReading {
    private let latest: HomeProjectionRecord?

    init(latest: HomeProjectionRecord?) {
        self.latest = latest
    }

    func latestProjectionForWidgetSnapshotRefresh() throws -> HomeProjectionRecord? {
        latest
    }
}

private final class RecordingWidgetSnapshotRefresher: WidgetSnapshotRefreshing, @unchecked Sendable {
    struct Call: Sendable {
        let scope: WidgetSnapshotChangeScope
        let input: WidgetSnapshotRefreshInput
    }

    private let lock = NSLock()
    private var calls: [Call] = []

    func refresh(scope: WidgetSnapshotChangeScope, input: WidgetSnapshotRefreshInput) throws {
        lock.lock()
        defer { lock.unlock() }
        calls.append(.init(scope: scope, input: input))
    }

    func refreshCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.count
    }

    func lastCall() -> Call? {
        lock.lock()
        defer { lock.unlock() }
        return calls.last
    }
}

private actor GatedNotificationResolver: RemoteAlertResolving {
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var started = false

    func resolveNotificationAlert(_ context: HomeRemoteAlertContext) async throws -> AlertDTO? {
        if context.alertID == "first" {
            started = true
            startedWaiter?.resume()
            startedWaiter = nil
            await withCheckedContinuation { firstWaiter = $0 }
        }
        return nil
    }

    func waitUntilFirstStarted() async {
        if !started { await withCheckedContinuation { startedWaiter = $0 } }
    }

    func releaseFirst() { firstWaiter?.resume(); firstWaiter = nil }
    func getAlert(id: String) async throws -> AlertDTO? { nil }
    func getActiveAlerts(context: LocationContext) async throws -> [AlertDTO] { [] }
    func getActiveWarningGeometries(on date: Date) async throws -> [ActiveWarningGeometry] { [] }
}


private actor StubRemoteMesoResolver: RemoteMesoResolving {
    let available: Bool
    let gated: Bool
    private var accepted: MesoscaleDiscussionPayload?
    private var gate: CheckedContinuation<Void, Never>?
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private(set) var resolveCount = 0

    init(available: Bool = true, gated: Bool = false) {
        self.available = available; self.gated = gated
    }
    func acceptedNotificationMeso(productID: String) -> MesoscaleDiscussionPayload? { accepted }
    func resolveNotificationMeso(productID: String) async throws -> MesoscaleDiscussionPayload? {
        resolveCount += 1
        startedWaiter?.resume(); startedWaiter = nil
        if gated { await withCheckedContinuation { gate = $0 } }
        guard available else { return nil }
        let date = Date(timeIntervalSince1970: 2_064_333_600)
        let meso = MesoscaleDiscussionPayload(
            number: 1234, title: "Discussion", sourceURL: URL(string: "https://www.spc.noaa.gov/products/md/md1234.html")!,
            issued: date, validStart: date, validEnd: date.addingTimeInterval(10_800),
            areasAffected: "Colorado", summary: "Storms possible", concerning: nil,
            watchProbability: nil, watchProbabilityText: "Unknown", threats: nil, coordinates: []
        )
        accepted = meso
        return meso
    }
    func waitUntilStarted() async {
        if resolveCount == 0 { await withCheckedContinuation { startedWaiter = $0 } }
    }
    func release() { gate?.resume(); gate = nil }
}

private actor ReceiptTestGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if !opened { await withCheckedContinuation { continuation = $0 } }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}
