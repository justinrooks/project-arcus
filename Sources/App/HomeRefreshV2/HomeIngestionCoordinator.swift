//
//  HomeIngestionCoordinator.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import Foundation
import OSLog

protocol HomeIngestionCoordinating: Actor, Sendable {
    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot
}

protocol HomeStormSetupManualRefreshing: Actor, Sendable {
    func refreshStormSetupManually(
        context: LocationContext,
        snapshot: HomeSnapshot
    ) async -> HomeStormSetupIngestion.RefreshDecision
}

extension HomeIngestionCoordinating {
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
            ),
            progress: nil,
            publication: nil
        )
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
}

actor HomeIngestionCoordinator: HomeIngestionCoordinating, HomeStormSetupManualRefreshing {
    private struct Waiter {
        let id: UUID
        let requestedPlan: HomeIngestionPlan
        let progress: HomeIngestionProgressHandler?
        let publication: HomeIngestionPublicationHandler?
        let remoteAcceptance: (@Sendable (AlertDTO?) async -> Void)?
        let continuation: CheckedContinuation<HomeSnapshot, Error>
        var earliestRunNumber = 0

        var cancelsUnownedRun: Bool {
            requestedPlan.lanes.isEmpty || requestedPlan.provenance == .background
                || requestedPlan.provenance == [.background, .remoteHotAlertReceived]
        }
    }

    private struct PendingRun {
        let plan: HomeIngestionPlan
        let executionContext: BackgroundRefreshExecutionContext?
        let hasFireAndForgetOwner: Bool
    }

    private let executor: any HomeIngestionExecuting
    private let logger = Logger.appHomeRefresh

    private var activePlan: HomeIngestionPlan?
    private var activeTask: Task<HomeSnapshot, Error>?
    private struct RemoteAcceptance { let alert: AlertDTO? }
    private var activeRemoteAcceptance: RemoteAcceptance?
    private var activeExecutionContext: BackgroundRefreshExecutionContext?
    private var activeRunNumber = 0
    private var activeProgress: HomeIngestionProgress?
    private var activeRunStartedAt: Date?
    private var activeRunCanAbsorbRemoteHotAlert = false
    private var activeRunHasFireAndForgetOwner = false
    private var pendingRun: PendingRun?
    // Foreground point-only work has its own lifetime within the same serial executor.
    private var pendingForegroundFire: PendingRun?
    private var waiters: [UUID: Waiter] = [:]

    #if DEBUG
    // Debug-test observation only. Issue #332 needs a storage acknowledgement to order cancellation tests without
    // polling or changing waiter ownership; Release builds do not include this seam.
    private var waiterCountContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var waiterAtMostCountContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    #endif

    init(executor: any HomeIngestionExecuting) {
        self.executor = executor
    }

    func enqueue(
        _ trigger: HomeRefreshTrigger,
        locationContext: LocationContext? = nil,
        remoteAlertContext: HomeRemoteAlertContext? = nil
    ) {
        let request = HomeIngestionRequest(
            trigger: trigger,
            locationContext: locationContext,
            remoteAlertContext: remoteAlertContext
        )
        submit(request.plan, waiter: nil)
    }

    func enqueue(_ request: HomeIngestionRequest) {
        submit(request.plan, waiter: nil)
    }

    func enqueueAndWait(
        _ request: HomeIngestionRequest,
        progress: HomeIngestionProgressHandler?,
        publication: HomeIngestionPublicationHandler?
    ) async throws -> HomeSnapshot {
        let requestedPlan = request.plan
        if request.trigger == .remoteHotAlertReceived { try Task.checkCancellation() }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(
                    id: waiterID,
                    requestedPlan: requestedPlan,
                    progress: progress,
                    publication: publication,
                    remoteAcceptance: RemoteAlertAcceptance.observer,
                    continuation: continuation
                )
                submit(requestedPlan, waiter: waiter)
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(withID: waiterID)
            }
        }
    }

    func refreshStormSetupManually(
        context: LocationContext,
        snapshot: HomeSnapshot
    ) async -> HomeStormSetupIngestion.RefreshDecision {
        guard let executor = executor as? any HomeStormSetupManualExecuting else {
            return .init(result: .skipped, currentResponse: nil, stormSetup: nil)
        }
        return await executor.refreshStormSetupManually(context: context, snapshot: snapshot)
    }

    private func submit(_ requestedPlan: HomeIngestionPlan, waiter: Waiter?) {
        let submittedExecutionContext = BackgroundRefreshExecutionContext.current
        let hasFireAndForgetOwner = waiter == nil
        if let activePlan, activeTask?.isCancelled == false,
           activePlan.satisfies(requestedPlan),
           activePlanCanSatisfy(requestedPlan),
           !(activeExecutionContext != nil && (requestedPlan.executionClass == .foreground
                || activeExecutionContext?.budget.workDeadline != submittedExecutionContext?.budget.workDeadline)) {
            logger.debug(
                "Home ingestion request joined active run requested={\(requestedPlan.logDescription)} active={\(activePlan.logDescription)}"
            )
            if hasFireAndForgetOwner {
                activeRunHasFireAndForgetOwner = true
            }
            store(waiter, earliestRunNumber: activeRunNumber)
            return
        }

        if activeTask != nil {
            queueFollowUp(requestedPlan, waiter: waiter, submittedContext: submittedExecutionContext)
            return
        }

        store(waiter, earliestRunNumber: activeRunNumber + 1)
        startRun(
            with: requestedPlan,
            executionContext: executionContext(for: requestedPlan, submitted: submittedExecutionContext),
            hasFireAndForgetOwner: hasFireAndForgetOwner
        )
    }

    private func queueFollowUp(
        _ requestedPlan: HomeIngestionPlan, waiter: Waiter?, submittedContext: BackgroundRefreshExecutionContext?
    ) {
        let isForegroundFire = requestedPlan.isForegroundFireObservationOnly
        let existing = isForegroundFire ? pendingForegroundFire : pendingRun
        let plan = existing?.plan.merged(with: requestedPlan) ?? requestedPlan
        let context: BackgroundRefreshExecutionContext?
        if let existing {
            let hasReceiptBudget = (existing.plan.provenance.contains(.remoteHotAlertReceived)
                && existing.executionContext != nil)
                || (requestedPlan.provenance.contains(.remoteHotAlertReceived) && submittedContext != nil)
            context = mergedExecutionContext(
                pending: existing.executionContext, submitted: submittedContext,
                executionClass: plan.executionClass, hasReceiptBudget: hasReceiptBudget
            )
        } else {
            context = executionContext(for: plan, submitted: submittedContext)
        }
        let followUp = PendingRun(
            plan: plan, executionContext: context,
            hasFireAndForgetOwner: (existing?.hasFireAndForgetOwner ?? false) || waiter == nil
        )
        if isForegroundFire {
            pendingForegroundFire = followUp
        } else {
            pendingRun = followUp
        }
        logger.debug(
            "Home ingestion request queued follow-up requested={\(requestedPlan.logDescription)} pending={\(plan.logDescription)}"
        )

        // Supersede only waiters owned by this pending slot.
        let supersededWaiterIDs = waiters.values.compactMap { queued in
            queued.earliestRunNumber > activeRunNumber
                && queued.requestedPlan.isForegroundFireObservationOnly == isForegroundFire
                && !plan.satisfies(queued.requestedPlan) ? queued.id : nil
        }
        if plan.satisfies(requestedPlan) {
            store(waiter, earliestRunNumber: activeRunNumber + 1)
        } else {
            waiter?.continuation.resume(throwing: CancellationError())
        }
        for waiterID in supersededWaiterIDs {
            cancelWaiter(withID: waiterID)
        }
    }

    private func mergedExecutionContext(
        pending: BackgroundRefreshExecutionContext?,
        submitted: BackgroundRefreshExecutionContext?,
        executionClass: HomeIngestionExecutionClass,
        hasReceiptBudget: Bool
    ) -> BackgroundRefreshExecutionContext? {
        guard executionClass == .background else { return nil }
        if hasReceiptBudget, pending?.budget.workDeadline != submitted?.budget.workDeadline {
            // Preserve the existing lifetime of an unbudgeted shared owner.
            guard let pending, let submitted else { return nil }
            // Each receipt keeps its own watchdog. Budgeted owners can share the latest bounded window.
            return pending.budget.workDeadline >= submitted.budget.workDeadline ? pending : submitted
        }
        return .merged(pending, submitted)
    }

    private func executionContext(
        for plan: HomeIngestionPlan,
        submitted: BackgroundRefreshExecutionContext?
    ) -> BackgroundRefreshExecutionContext? {
        plan.executionClass == .background ? submitted : nil
    }

    private func store(_ waiter: Waiter?, earliestRunNumber: Int) {
        guard var waiter else { return }
        waiter.earliestRunNumber = earliestRunNumber
        waiters[waiter.id] = waiter
        if earliestRunNumber == activeRunNumber, let acceptance = activeRemoteAcceptance,
           let observer = waiter.remoteAcceptance {
            Task { await observer(acceptance.alert) }
        }

        if earliestRunNumber == activeRunNumber, waiter.progress != nil {
            let waiterID = waiter.id
            Task { await replayProgress(to: waiterID) }
        }

        #if DEBUG
        notifyWaiterCountObservers()
        #endif
    }

    private func replayProgress(to waiterID: UUID) async {
        guard let waiter = waiters[waiterID], waiter.earliestRunNumber == activeRunNumber,
              let observer = waiter.progress, let progress = activeProgress, progress.revision > 0
        else { return }
        // A newer progress update can arrive while this callback crosses actors.
        await observer(progress.replay)
    }

    private func cancelWaiter(withID waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if waiter.earliestRunNumber == activeRunNumber,
           waiter.cancelsUnownedRun,
           activeRunHasNoOwners {
            activeTask?.cancel()
        }
        // Receipt and point-only waiters can retire their own orphaned follow-up.
        let isForegroundFire = waiter.requestedPlan.isForegroundFireObservationOnly
        if let pending = isForegroundFire ? pendingForegroundFire : pendingRun,
           !pending.hasFireAndForgetOwner,
           waiter.requestedPlan.provenance == [.background, .remoteHotAlertReceived] || pending.plan.lanes.isEmpty,
           !waiters.values.contains(where: {
               $0.earliestRunNumber > activeRunNumber && $0.requestedPlan.isForegroundFireObservationOnly == isForegroundFire
           }) {
            if isForegroundFire {
                pendingForegroundFire = nil
            } else {
                pendingRun = nil
            }
        }
        #if DEBUG
        notifyWaiterCountObservers()
        #endif
    }

    private var activeRunHasNoOwners: Bool {
        guard activeRunHasFireAndForgetOwner == false else { return false }
        return waiters.values.contains { $0.earliestRunNumber == activeRunNumber } == false
    }

    #if DEBUG
    func waitForTestWaiterCount(atLeast count: Int) async {
        guard waiters.count < count else { return }
        await withCheckedContinuation { continuation in
            waiterCountContinuations[count, default: []].append(continuation)
        }
    }

    func waitForTestWaiterCount(atMost count: Int) async {
        guard waiters.count > count else { return }
        await withCheckedContinuation { continuation in
            waiterAtMostCountContinuations[count, default: []].append(continuation)
        }
    }

    private func notifyWaiterCountObservers() {
        let satisfiedAtLeastCounts = waiterCountContinuations.keys.filter { $0 <= waiters.count }
        for count in satisfiedAtLeastCounts {
            let continuations = waiterCountContinuations.removeValue(forKey: count) ?? []
            continuations.forEach { $0.resume() }
        }

        let satisfiedAtMostCounts = waiterAtMostCountContinuations.keys.filter { waiters.count <= $0 }
        for count in satisfiedAtMostCounts {
            let continuations = waiterAtMostCountContinuations.removeValue(forKey: count) ?? []
            continuations.forEach { $0.resume() }
        }
    }

    func testPendingPlanForWaiterCharacterization() -> HomeIngestionPlan? {
        pendingRun?.plan
    }

    func testWaiterCountForWaiterCharacterization() -> Int {
        waiters.count
    }
    #endif

    private func startRun(
        with plan: HomeIngestionPlan,
        executionContext: BackgroundRefreshExecutionContext?,
        hasFireAndForgetOwner: Bool
    ) {
        let runID = UUID()
        activeRunNumber += 1
        let runNumber = activeRunNumber
        activePlan = plan
        activeProgress = HomeIngestionProgress(runID: runID)
        activeExecutionContext = executionContext
        activeRemoteAcceptance = nil
        activeRunStartedAt = Date()
        activeRunCanAbsorbRemoteHotAlert = plan.forcedLanes.contains(.hotAlerts)
        activeRunHasFireAndForgetOwner = hasFireAndForgetOwner
        logger.info("Home ingestion run started plan={\(plan.logDescription)}")

        let task = Task {
            try await BackgroundRefreshExecutionContext.$current.withValue(executionContext) {
                try await RemoteAlertAcceptance.$observer.withValue({ alert in
                    await self.reportRemoteAcceptance(alert, for: plan)
                }) {
                    try await executor.run(
                        plan: plan,
                        progress: HomeIngestionRunProgress(
                            runID: runID,
                            markHotAlertsCompleted: {
                                await self.markHotAlertsCompleted(for: plan)
                            },
                            report: { event in
                                await self.reportProgress(event, for: plan, runID: runID)
                            },
                            publish: { publication in
                                await self.publish(publication, for: plan, runID: runID)
                            }
                        )
                    )
                }
            }
        }
        activeTask = task

        Task {
            do {
                let snapshot = try await task.value
                finishRun(plan: plan, runNumber: runNumber, result: .success(snapshot))
            } catch {
                finishRun(plan: plan, runNumber: runNumber, result: .failure(error))
            }
        }
    }

    private func finishRun(plan: HomeIngestionPlan, runNumber: Int, result: Result<HomeSnapshot, Error>) {
        let durationMs = activeRunStartedAt.map { startedAt in
            Int(Date().timeIntervalSince(startedAt) * 1000)
        } ?? 0
        activePlan = nil
        activeProgress = nil
        activeTask = nil
        activeExecutionContext = nil
        activeRemoteAcceptance = nil
        activeRunStartedAt = nil
        activeRunCanAbsorbRemoteHotAlert = false
        activeRunHasFireAndForgetOwner = false

        let satisfiedWaiterIDs = waiters.compactMap { id, waiter in
            waiter.earliestRunNumber <= runNumber && plan.satisfies(waiter.requestedPlan) ? id : nil
        }

        for waiterID in satisfiedWaiterIDs {
            guard let waiter = waiters.removeValue(forKey: waiterID) else { continue }
            switch result {
            case .success(let snapshot):
                waiter.continuation.resume(returning: snapshot)
            case .failure(let error):
                waiter.continuation.resume(throwing: error)
            }
        }

        #if DEBUG
        notifyWaiterCountObservers()
        #endif

        let hasFollowUp = pendingRun != nil || pendingForegroundFire != nil
        switch result {
        case .success(let snapshot):
            logger.info(
                "Home ingestion run finished plan={\(plan.logDescription)} result=success durationMs=\(durationMs, privacy: .public) waitsSatisfied=\(satisfiedWaiterIDs.count, privacy: .public) alerts=\(snapshot.alerts.count, privacy: .public) mesos=\(snapshot.mesos.count, privacy: .public) outlooks=\(snapshot.outlooks.count, privacy: .public) weather=\((snapshot.weather != nil), privacy: .public) pendingFollowUp=\(hasFollowUp, privacy: .public)"
            )
        case .failure(let error):
            logger.error(
                "Home ingestion run finished plan={\(plan.logDescription)} result=failure durationMs=\(durationMs, privacy: .public) waitsSatisfied=\(satisfiedWaiterIDs.count, privacy: .public) pendingFollowUp=\(hasFollowUp, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }

        // Ordinary work keeps priority. Waiters for the other slot remain queued while this run executes.
        guard let followUp = pendingRun ?? pendingForegroundFire else { return }
        if pendingRun != nil {
            pendingRun = nil
            if pendingForegroundFire != nil {
                let foregroundIDs = waiters.values.compactMap { waiter in
                    waiter.earliestRunNumber > runNumber && waiter.requestedPlan.isForegroundFireObservationOnly
                        ? waiter.id : nil
                }
                for id in foregroundIDs {
                    waiters[id]?.earliestRunNumber = runNumber + 2
                }
            }
        } else {
            pendingForegroundFire = nil
        }
        logger.info("Starting queued follow-up home ingestion plan={\(followUp.plan.logDescription)}")
        startRun(
            with: followUp.plan,
            executionContext: followUp.executionContext,
            hasFireAndForgetOwner: followUp.hasFireAndForgetOwner
        )
    }

    private func activePlanCanSatisfy(_ requestedPlan: HomeIngestionPlan) -> Bool {
        guard requestedPlan.remoteAlertContext != nil else {
            return true
        }

        guard activePlan?.remoteAlertContext != nil else {
            return false
        }

        return activeRunCanAbsorbRemoteHotAlert
    }

    private func markHotAlertsCompleted(for plan: HomeIngestionPlan) {
        guard activePlan == plan else { return }
        activeRunCanAbsorbRemoteHotAlert = false
    }

    private func reportRemoteAcceptance(_ alert: AlertDTO?, for plan: HomeIngestionPlan) async {
        guard activePlan == plan else { return }
        activeRemoteAcceptance = RemoteAcceptance(alert: alert)
        let observers = waiters.values.compactMap { waiter in
            waiter.earliestRunNumber <= activeRunNumber && plan.satisfies(waiter.requestedPlan)
                ? waiter.remoteAcceptance : nil
        }
        for observer in observers { await observer(alert) }
    }

    private func reportProgress(_ event: HomeIngestionProgressEvent, for plan: HomeIngestionPlan, runID: UUID) async {
        guard var progress = activeProgress, progress.runID == runID else { return }
        progress.record(event)
        activeProgress = progress

        if case .completed(.lane(.hotAlerts, _)) = event {
            markHotAlertsCompleted(for: plan)
        }

        await notifyProgress(progress, for: plan)
    }

    private func notifyProgress(_ progress: HomeIngestionProgress, for plan: HomeIngestionPlan) async {
        let handlers = waiters.values.compactMap { waiter in
            waiter.earliestRunNumber <= activeRunNumber && plan.satisfies(waiter.requestedPlan) ? waiter.progress : nil
        }
        for handler in handlers {
            await handler(progress)
        }
    }

    private func publish(
        _ publication: HomeIngestionPublication,
        for plan: HomeIngestionPlan,
        runID: UUID
    ) async {
        guard publication.runID == runID, activePlan == plan else { return }
        let handlers = waiters.values.compactMap { waiter in
            waiter.earliestRunNumber <= activeRunNumber && plan.satisfies(waiter.requestedPlan) ? waiter.publication : nil
        }
        if var progress = activeProgress, progress.runID == runID {
            let didChange: Bool
            switch publication.stage {
            case .stormSetupStarted(let key):
                didChange = progress.recordStormSetupActivity(key)
            case .stormSetupFinished:
                didChange = progress.recordStormSetupActivity(nil)
            default:
                didChange = false
            }
            if didChange {
                activeProgress = progress
                await notifyProgress(progress, for: plan)
            }
        }
        for handler in handlers {
            await handler(publication)
        }
    }
}

private extension HomeIngestionRequest {
    var plan: HomeIngestionPlan {
        HomeIngestionPlan(request: self)
    }
}
