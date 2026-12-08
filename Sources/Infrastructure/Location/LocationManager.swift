//
//  LocationManager.swift
//  SkyAware
//
//  Created by Justin Rooks on 7/28/25.
//

import Foundation
import SwiftUI
import CoreLocation
import OSLog

// Location Reference
// latitude: 45.01890187118621,  longitude: -104.41476597508318)
// latitude: 39.75288661683443,  longitude: -104.44886203922174) // Bennett, CO
// latitude: 43.546155601038905, longitude: -96.73048523568963) // Sioux Falls, SD
// latitude: 39.141082435056475, longitude: -94.94050397438647)
// latitude: 40.59353588092804,  longitude: -74.63735052368774)
//           40.63805277084582,            -102.62175635050521 //Haxtun, CO
// 43.49080559901152, -97.38563534330301 // Dolton, SD
// latitude: 39.75288661683443,  longitude: -104.44886203922174) // Bennett, CO
// latitude: 43.546155601038905, longitude: -96.73048523568963) // Sioux Falls, SD
// latitude: 43.83334367563072,  longitude: -96.01419655189608) // NE SD somewhere
//38.037293, -84.896337  38.032732, -85.341293
@MainActor
final class LocationManager: NSObject, CLLocationManagerDelegate {
    enum Mode { case stopped, foreground, background }
    private var currentMode: Mode = .stopped
    private var lastPhase: ScenePhase = .inactive
    
    private let manager: CLLocationManager
    private let authorizationOverride: CLAuthorizationStatus?
    private let logger = Logger.locationManager
    private var activationTask: Task<Void, Never>?
    private var activationID: UUID?
    private var foregroundActivation: ForegroundLocationActivation?
    private let foregroundActivationNow: @MainActor @Sendable () -> Date
    private let foregroundEvidenceNotBefore: @Sendable () -> Date?
    private let onForegroundActivation: @MainActor @Sendable (
        @escaping @MainActor @Sendable () -> Bool
    ) async -> Void
    var onForegroundRecovery: (@MainActor @Sendable (@escaping @MainActor @Sendable () -> Bool) async -> Void)?
    var onForegroundRetirement: (@MainActor @Sendable () -> Void)?
    private(set) var foregroundWorkRevision: UInt64 = 0
    var runBackgroundPresence: @MainActor (
        @escaping @Sendable () async -> LocationAcceptance
    ) async -> LocationAcceptance = { await BackgroundPresenceDelivery.run(operation: $0) }
    var onBackgroundRecovery: (@MainActor @Sendable () async -> Void)?
    private var onUpdate: LocationSink
    private let onBackgroundUpdate: LocationSink
    private let drainBackgroundPresence: @Sendable () async -> Void
    private var onBackgroundLocationChange: (@Sendable () async -> Void)?
    var onOperationalAuthorizationChange: (@MainActor @Sendable (CLAuthorizationStatus, CLAccuracyAuthorization?) -> Void)?
    private var onAuthorizationChange: (@MainActor @Sendable (CLAuthorizationStatus, CLAccuracyAuthorization?) -> Void)?
    typealias ForegroundUpdates = @MainActor @Sendable (
        @escaping @MainActor @Sendable (CLLocation) async -> Void
    ) async throws -> Void
    static let liveForegroundUpdates: ForegroundUpdates = { receive in
        for try await update in CLLocationUpdate.liveUpdates(.otherNavigation) {
            try Task.checkCancellation()
            if let location = update.location { await receive(location) }
        }
    }
    private let foregroundUpdates: ForegroundUpdates
    private var streamID: UUID?
    private var streamTask: Task<Void, Never>?
    private struct RefreshLocationWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timeoutTask: Task<Void, Never>
        let scheduledExecution: BackgroundRefreshExecutionContext?
        var scheduledDelivery: Task<Void, Never>?
    }
    // The delegate does not distinguish a one-shot response from a significant change.
    // A late response to retired scheduled demand must not create a new UIKit grant.
    private var scheduledRequestInFlight = false
    // Waiters leave this set when delivery starts, but remain pending through acceptance.
    private var awaitingRefreshLocationIDs: Set<UUID> = []
    private var pendingRefreshLocationContinuations: [UUID: RefreshLocationWaiter] = [:]
    private let oneShotTimeoutSleep: @MainActor @Sendable (Duration) async throws -> Void
    private(set) var authStatus: CLAuthorizationStatus = .notDetermined
    private(set) var accuracyAuthorization: CLAccuracyAuthorization?
    
    init(
        manager: CLLocationManager = CLLocationManager(),
        onUpdate: @escaping LocationSink,
        onForegroundActivation: @escaping @MainActor @Sendable (
            @escaping @MainActor @Sendable () -> Bool
        ) async -> Void = { _ in },
        onBackgroundUpdate: LocationSink? = nil,
        drainBackgroundPresence: @escaping @Sendable () async -> Void = {},
        foregroundUpdates: @escaping ForegroundUpdates = LocationManager.liveForegroundUpdates,
        oneShotTimeoutSleep: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        foregroundActivationNow: @escaping @MainActor @Sendable () -> Date = { .now },
        foregroundEvidenceNotBefore: @escaping @Sendable () -> Date? = { nil }
    ) {
        self.foregroundUpdates = foregroundUpdates
        self.foregroundActivationNow = foregroundActivationNow
        self.foregroundEvidenceNotBefore = foregroundEvidenceNotBefore
        self.manager = manager
        self.authorizationOverride = Self.authorizationOverrideFromEnvironment()
        self.onForegroundActivation = onForegroundActivation
        self.onUpdate = onUpdate
        self.onBackgroundUpdate = onBackgroundUpdate ?? onUpdate
        self.drainBackgroundPresence = drainBackgroundPresence
        self.oneShotTimeoutSleep = oneShotTimeoutSleep
        
        super.init()
        manager.delegate = self
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        //        manager.showsBackgroundLocationIndicator = true
        manager.distanceFilter = 1650
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        authStatus = currentAuthorizationStatus()
        accuracyAuthorization = currentAccuracyAuthorization()
    }
    
    
    func checkLocationAuthorization(isActive: Bool) {
        publishAuthorization(currentAuthorizationStatus(), accuracy: currentAccuracyAuthorization())
        guard isActive else { return } // never prompt in background
        
        switch authStatus {
        case .notDetermined:
            guard authorizationOverride == nil else { return }
            logger.notice("Requesting when-in-use location authorization")
            manager.requestWhenInUseAuthorization()
        case .restricted:
            stopAll()
            logger.warning("Location Services are restricted. All services stopped")
        case .denied:
            stopAll()
            logger.critical("You've denied SkyAware access to your location. Please enable in settings. All services stopped")
        case .authorizedAlways:
            logger.debug("Location authorization available status=authorizedAlways")
        case .authorizedWhenInUse:
            logger.debug("Location authorization available status=authorizedWhenInUse")
        @unknown default:
            stopAll()
            logger.error("Unknown authorization status. All services stopped")
            break
        }
    }

    @discardableResult
    func requestAlwaysAuthorizationUpgradeIfNeeded() -> Bool {
        let status = currentAuthorizationStatus()
        let accuracy = currentAccuracyAuthorization()
        publishAuthorization(status, accuracy: accuracy)

        guard authorizationOverride == nil else {
            logger.debug("Skipping always-authorization upgrade due to UI test authorization override")
            return false
        }

        guard status == .authorizedWhenInUse else {
            logger.debug("Skipping always-authorization upgrade; current status=\(status.logName, privacy: .public)")
            return false
        }

        logger.notice(
            "Requesting location always authorization upgrade accuracy=\(accuracy.logName, privacy: .public)"
        )
        manager.requestAlwaysAuthorization()
        return true
    }
    
    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    func setAuthorizationChangeHandler(
        _ handler: (@MainActor @Sendable (CLAuthorizationStatus, CLAccuracyAuthorization?) -> Void)?
    ) {
        onAuthorizationChange = handler
    }

    func setForegroundLocationSink(_ sink: @escaping LocationSink) {
        onUpdate = sink
    }

    func setBackgroundLocationChangeHandler(
        _ handler: (@Sendable () async -> Void)?
    ) {
        onBackgroundLocationChange = handler
    }

    func refreshCurrentLocation(timeout: Double = 12) async -> Bool {
        let execution = BackgroundRefreshExecutionContext.current
        let isScheduled = execution != nil
        guard permitsPresenceRecovery(backgroundFix: isScheduled),
              execution.map({ ContinuousClock.now < $0.budget.workDeadline }) ?? true else {
            logger.notice("Skipping one-shot location refresh due to authorization or accuracy")
            return false
        }
        let success = await awaitFreshLocationRequest(timeout: timeout, scheduledExecution: execution)
        return success && !Task.isCancelled
    }

    // MARK: - Mode management
    func updateMode(for phase: ScenePhase) {
        let status = currentAuthorizationStatus()
        let accuracy = currentAccuracyAuthorization()
        if status != authStatus || accuracy != accuracyAuthorization {
            publishAuthorization(status, accuracy: accuracy)
        }
        if phase != .active || !permitsPresenceRecovery(backgroundFix: false) {
            retireForegroundWork()
        }
        lastPhase = phase
        
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            stopAll()
            return
        }
        if phase == .active, permitsPresenceRecovery(backgroundFix: false),
           activationTask == nil || activationID == nil {
            if foregroundActivation == nil {
                foregroundActivation = ForegroundLocationActivation(
                    startedAt: foregroundActivationNow(), evidenceNotBefore: foregroundEvidenceNotBefore()
                )
            }
            let id = UUID()
            activationID = id
            let previous = activationTask
            activationTask = Task { [weak self] in
                await previous?.value
                guard let self, self.activationID == id, self.lastPhase == .active else { return }
                let recover = self.onForegroundRecovery ?? self.onForegroundActivation
                await recover { [weak self] in
                    guard let self else { return false }
                    return self.activationID == id && self.lastPhase == .active &&
                        self.permitsPresenceRecovery(backgroundFix: false)
                }
                if self.activationID == id { self.activationTask = nil }
            }
        }
        if phase == .inactive {
            if currentMode == .foreground {
                stopForegroundStreaming()
                currentMode = .stopped
            }
            if currentMode == .background, status != .authorizedAlways { stopAll() }
            return
        }
        
        let desired: Mode = {
            switch (phase, status) {
            case (.active, .authorizedAlways), (.active, .authorizedWhenInUse): return .foreground
            case (.background, .authorizedAlways):                              return .background
            default:                                                            return .stopped
            }
        }()
        
        // A completed/failed stream can be retried by the next eligible mode update.
        // Never restart from task completion itself: immediate failures must not spin.
        guard desired != currentMode || (desired == .foreground && streamTask == nil) else { return }
        
        switch desired {
        case .foreground:
            logger.debug("Starting foreground location services")
            manager.stopMonitoringSignificantLocationChanges()
            startForegroundStreaming()
        case .background:
            logger.debug("Starting background significant location changes")
            stopForegroundStreaming()
            manager.startMonitoringSignificantLocationChanges()
        case .stopped:
            logger.debug("Stopping location services")
            stopAll()
        }
        logger.debug(
            "Updated location manager mode phase=\(phase.logName, privacy: .public) auth=\(status.logName, privacy: .public) mode=\(desired.logName, privacy: .public)"
        )
        currentMode = desired
    }
    
    private func retireForegroundWork() {
        activationID = nil
        foregroundActivation?.retire()
        foregroundActivation = nil
        activationTask?.cancel()
        foregroundWorkRevision &+= 1
        onForegroundRetirement?()
    }

    func stopAll() {
        retireForegroundWork()
        stopForegroundStreaming()
        manager.stopMonitoringSignificantLocationChanges()
        currentMode = .stopped
        logger.debug("Location services stopped")
    }
    
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // Explicitly ensure we remain on the MainActor even if Core Location calls off-main.
        Task { @MainActor in
            let effectiveStatus = currentAuthorizationStatus()
            let effectiveAccuracy = currentAccuracyAuthorization()
            logger.info(
                "Location authorization changed status=\(effectiveStatus.logName, privacy: .public) accuracy=\(effectiveAccuracy.logName, privacy: .public)"
            )
            publishAuthorization(effectiveStatus, accuracy: effectiveAccuracy)
            updateMode(for: lastPhase)
        }
    }

    private func publishAuthorization(_ status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization?) {
        if status != authStatus || accuracy != accuracyAuthorization { retireForegroundWork() }
        authStatus = status
        accuracyAuthorization = accuracy
        onOperationalAuthorizationChange?(status, accuracy)
        onAuthorizationChange?(status, accuracy)
    }

    /// Delegate location change path. Only intended for Significant Location Change, or legacy live updates
    /// - Parameters:
    ///   - manager: self
    ///   - locations: array of locations from the system
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor [weak self] in await self?.receiveLocation(location) }
    }

    func receiveLocation(_ loc: CLLocation) async {
        // Authorization can stop monitoring before a queued background callback runs.
        // The scene still owns the delivery's authorization requirements.
        let shouldHandleBackgroundLocationChange = self.lastPhase == .background || self.currentMode == .background
        // Snapshot ownership before acceptance suspends: later callers need a later delivery.
        let allWaiterIDs = Array(self.awaitingRefreshLocationIDs)
        self.awaitingRefreshLocationIDs.removeAll()
        let scheduled = scheduledRequestInFlight
        scheduledRequestInFlight = false
        let owners = allWaiterIDs.filter { pendingRefreshLocationContinuations[$0]?.scheduledExecution != nil }
        let joined = allWaiterIDs.filter { !owners.contains($0) }
        if scheduled, owners.isEmpty, shouldHandleBackgroundLocationChange || joined.isEmpty {
            resolvePendingRefreshLocationContinuations(ids: joined, with: false)
            return
        }
        let update = LocationUpdate(
            coordinates: loc.coordinate,
            timestamp: loc.timestamp,
            accuracy: loc.horizontalAccuracy,
            forceAcceptance: !allWaiterIDs.isEmpty
        )
        self.logger.debug("Presence stage=received source=delegate_callback")
        // Recheck authority at delivery, including callbacks queued before revocation.
        let status = self.currentAuthorizationStatus()
        guard (status == .authorizedAlways || status == .authorizedWhenInUse),
              self.currentAccuracyAuthorization() != .reducedAccuracy,
              !(shouldHandleBackgroundLocationChange || (!owners.isEmpty && joined.isEmpty))
                  || status == .authorizedAlways else {
            self.logger.debug("Presence stage=rejected reason=callback_authority_or_accuracy")
            self.resolvePendingRefreshLocationContinuations(ids: allWaiterIDs, with: false)
            return
        }
        if !shouldHandleBackgroundLocationChange, !owners.isEmpty, !joined.isEmpty {
            // A coalesced foreground caller has its own eligible delivery. Accept
            // this callback once without making its outcome depend on a scheduled waiter.
            let acceptance = await onUpdate(update)
            resolvePendingRefreshLocationContinuations(ids: joined, with: acceptance == .accepted)
            for id in owners {
                guard let execution = pendingRefreshLocationContinuations[id]?.scheduledExecution else { continue }
                let success = ContinuousClock.now < execution.budget.workDeadline
                    && permitsPresenceRecovery(backgroundFix: true) && acceptance != .rejected
                if success, acceptance == .accepted { execution.recordScheduledFix(update) }
                resolvePendingRefreshLocationContinuations(ids: [id], with: success)
            }
            return
        }
        if !owners.isEmpty, status == .authorizedAlways {
            deliverScheduledFix(update, owners: owners, joined: joined)
            return
        }
        resolvePendingRefreshLocationContinuations(ids: owners, with: false)
        let waiterIDs = joined
        let acceptance: LocationAcceptance
        if shouldHandleBackgroundLocationChange {
            guard status == .authorizedAlways else { return }
            acceptance = await self.runBackgroundPresence {
                guard !Task.isCancelled, await self.permitsPresenceRecovery(backgroundFix: true) else {
                    await self.resolvePendingRefreshLocationContinuations(ids: waiterIDs, with: false)
                    return .rejected
                }
                let acceptance = await self.onBackgroundUpdate(update)
                await self.resolvePendingRefreshLocationContinuations(ids: waiterIDs, with: acceptance == .accepted)
                guard !Task.isCancelled else { return acceptance }
                async let recovery: Void = self.recoverBackgroundPresence(acceptance: acceptance)
                if acceptance == .accepted { await self.onBackgroundLocationChange?() }
                await recovery
                return acceptance
            }
            self.resolvePendingRefreshLocationContinuations(ids: waiterIDs, with: false)
        } else {
            acceptance = await self.onUpdate(update)
        }

        if !shouldHandleBackgroundLocationChange {
            if update.forceAcceptance {
                self.resolvePendingRefreshLocationContinuations(ids: waiterIDs, with: acceptance == .accepted)
            }
        }

    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.logger.error("Presence stage=deferred reason=location_acquisition_failed source=delegate_callback")
            guard let self else { return }
            scheduledRequestInFlight = false
            resolvePendingRefreshLocationContinuations(ids: Array(awaitingRefreshLocationIDs), with: false)
        }
    }
    
    private func startForegroundStreaming() {
        guard streamTask == nil else { return }
        logger.debug("Starting CLLocation live update stream")
        let id = UUID()
        streamID = id
        streamTask = Task { [weak self, foregroundUpdates] in
            do {
                try await foregroundUpdates { [weak self] loc in
                    self?.logger.debug("Presence stage=received source=foreground_stream")
                    guard !Task.isCancelled, let self,
                          self.streamID == id, self.lastPhase == .active,
                          self.currentMode == .foreground,
                          self.currentAuthorizationStatus() == .authorizedAlways ||
                            self.currentAuthorizationStatus() == .authorizedWhenInUse,
                          self.currentAccuracyAuthorization() != .reducedAccuracy,
                          let activation = self.foregroundActivation else {
                        self?.logger.debug("Presence stage=suppressed reason=retired_or_ineligible_stream")
                        return
                    }
                    _ = await self.onUpdate(.init(
                        coordinates: loc.coordinate,
                        timestamp: loc.timestamp,
                        accuracy: loc.horizontalAccuracy,
                        foregroundActivation: activation
                    ))
                }
            } catch {
                if !Task.isCancelled, self?.streamID == id {
                    self?.logger.error("Presence stage=deferred reason=foreground_stream_failed source=foreground_stream")
                }
            }
            guard self?.streamID == id else { return }
            self?.streamID = nil
            self?.streamTask = nil
        }
    }
    
    private func stopForegroundStreaming() {
        streamID = nil
        if let task = streamTask {
            logger.debug("Stopping CLLocation live update stream")
            task.cancel()
            streamTask = nil
        }
    }

    private func deliverScheduledFix(_ update: LocationUpdate, owners: [UUID], joined: [UUID]) {
        for id in owners {
            guard let execution = pendingRefreshLocationContinuations[id]?.scheduledExecution else { continue }
            pendingRefreshLocationContinuations[id]?.scheduledDelivery = Task { [weak self] in
                guard let self else { return }
                let eligible: @MainActor @Sendable () -> Bool = { [weak self] in
                    !Task.isCancelled && ContinuousClock.now < execution.budget.workDeadline
                        && self?.pendingRefreshLocationContinuations[id] != nil
                        && self?.permitsPresenceRecovery(backgroundFix: true) == true
                }
                guard eligible() else {
                    self.resolvePendingRefreshLocationContinuations(ids: [id], with: false)
                    return
                }
                let acceptance = await BackgroundRefreshExecutionContext.$current.withValue(execution) {
                    await LocationSnapshotPusher.$executionIsEligible.withValue(eligible) {
                        await self.onBackgroundUpdate(update)
                    }
                }
                let success = eligible() && acceptance != .rejected
                if success {
                    if acceptance == .accepted { execution.recordScheduledFix(update) }
                    self.resolvePendingRefreshLocationContinuations(ids: joined, with: true)
                }
                self.resolvePendingRefreshLocationContinuations(ids: [id], with: success)
            }
        }
    }

    private func awaitFreshLocationRequest(timeout: Double, scheduledExecution: BackgroundRefreshExecutionContext?) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // onCancel can run before registration; do not leave a waiter behind in that case.
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                let shouldStartRequest = awaitingRefreshLocationIDs.isEmpty
                let timeoutTask = Task { [weak self, oneShotTimeoutSleep] in
                    do {
                        try await oneShotTimeoutSleep(.seconds(timeout))
                        self?.resolvePendingRefreshLocationContinuations(ids: [id], with: false)
                    } catch {
                        // Completion or cancellation retired this waiter's deadline.
                    }
                }
                pendingRefreshLocationContinuations[id] = RefreshLocationWaiter(
                    continuation: continuation,
                    timeoutTask: timeoutTask,
                    scheduledExecution: scheduledExecution
                )
                awaitingRefreshLocationIDs.insert(id)
                if shouldStartRequest { scheduledRequestInFlight = scheduledExecution != nil }
                else if scheduledExecution != nil { scheduledRequestInFlight = true }
                if shouldStartRequest {
                    logger.debug("Requesting one-shot current location")
                    manager.requestLocation()
                } else {
                    logger.debug("Joining in-flight one-shot location request")
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolvePendingRefreshLocationContinuations(ids: [id], with: false)
            }
        }
    }

    private func resolvePendingRefreshLocationContinuations(ids: [UUID], with success: Bool) {
        for id in ids {
            guard let waiter = pendingRefreshLocationContinuations.removeValue(forKey: id) else { continue }
            awaitingRefreshLocationIDs.remove(id)
            waiter.timeoutTask.cancel()
            waiter.scheduledDelivery?.cancel()
            waiter.continuation.resume(returning: success)
        }
    }

    private func recoverBackgroundPresence(acceptance: LocationAcceptance) async {
        if let onBackgroundRecovery {
            await onBackgroundRecovery()
        } else if acceptance == .accepted {
            await drainBackgroundPresence()
        }
    }

    func permitsForegroundWork(revision: UInt64) -> Bool {
        lastPhase == .active && foregroundWorkRevision == revision && permitsPresenceRecovery(backgroundFix: false)
    }

    func permitsPresenceRecovery(backgroundFix: Bool) -> Bool {
        let status = currentAuthorizationStatus()
        return currentAccuracyAuthorization() != .reducedAccuracy
            && (status == .authorizedAlways || (!backgroundFix && status == .authorizedWhenInUse))
    }

    private func currentAuthorizationStatus() -> CLAuthorizationStatus {
        authorizationOverride ?? manager.authorizationStatus
    }

    private func currentAccuracyAuthorization() -> CLAccuracyAuthorization? {
        authorizationOverride == nil ? manager.accuracyAuthorization : nil
    }

    private static func authorizationOverrideFromEnvironment() -> CLAuthorizationStatus? {
        switch ProcessInfo.processInfo.environment["UI_TESTS_LOCATION_AUTH_MODE"] {
        case "restricted":
            return .denied
        case "authorized":
            return .authorizedWhenInUse
        default:
            return nil
        }
    }
}

private extension LocationManager.Mode {
    var logName: String {
        switch self {
        case .stopped:
            return "stopped"
        case .foreground:
            return "foreground"
        case .background:
            return "background"
        }
    }
}

private extension ScenePhase {
    var logName: String {
        switch self {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
}

private extension CLAuthorizationStatus {
    var logName: String {
        switch self {
        case .notDetermined:
            return "notDetermined"
        case .restricted:
            return "restricted"
        case .denied:
            return "denied"
        case .authorizedAlways:
            return "authorizedAlways"
        case .authorizedWhenInUse:
            return "authorizedWhenInUse"
        @unknown default:
            return "unknown"
        }
    }
}

private extension CLAccuracyAuthorization {
    var logName: String {
        switch self {
        case .fullAccuracy:
            return "fullAccuracy"
        case .reducedAccuracy:
            return "reducedAccuracy"
        @unknown default:
            return "unknown"
        }
    }
}

private extension Optional where Wrapped == CLAccuracyAuthorization {
    var logName: String {
        switch self {
        case .some(let accuracy):
            return accuracy.logName
        case .none:
            return "unknown"
        }
    }
}
