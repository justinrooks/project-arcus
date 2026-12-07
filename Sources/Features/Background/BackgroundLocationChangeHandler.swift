//
//  BackgroundLocationChangeHandler.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import ArcusCore
import Foundation
import OSLog

actor BackgroundLocationChangeHandler {
    private let logger = Logger.backgroundOrchestrator
    private let coordinator: any HomeIngestionCoordinating
    private let watchEngine: WatchEngine
    private let riskChangeEngine: RiskChangeEngine
    private let notificationSettingsProvider: NotificationSettingsProviding
    private let acceptedFireObservation: @Sendable () async -> LocationSnapshot?
    private let allowsBackgroundIngestion: @Sendable () async -> Bool
    private var activeTask: Task<Void, Never>?

    init(
        coordinator: any HomeIngestionCoordinating,
        watchEngine: WatchEngine,
        riskChangeEngine: RiskChangeEngine,
        notificationSettingsProvider: NotificationSettingsProviding,
        allowsBackgroundIngestion: @escaping @Sendable () async -> Bool = { true },
        acceptedFireObservation: @escaping @Sendable () async -> LocationSnapshot? = { nil }
    ) {
        self.coordinator = coordinator
        self.watchEngine = watchEngine
        self.riskChangeEngine = riskChangeEngine
        self.notificationSettingsProvider = notificationSettingsProvider
        self.allowsBackgroundIngestion = allowsBackgroundIngestion
        self.acceptedFireObservation = acceptedFireObservation
    }

    nonisolated static func evaluateWatch(using engine: WatchEngine, snapshot: LocationSnapshot,
                                          alerts: [AlertDTO],
                                          allowsDelivery: @escaping @Sendable () async -> Bool = { true }) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await engine.run(ctx: .init(now: .now, localTZ: .current, location: snapshot.coordinates,
                                           placeMark: snapshot.placemarkSummary ?? "Unknown"),
                                alerts: alerts, allowsDelivery: allowsDelivery)
    }

    func handleLocationChange() async {
        guard !Task.isCancelled else { return }
        guard await allowsBackgroundIngestion() else {
            logger.error("Skipping background location-change ingestion because persistent storage is unavailable")
            return
        }

        if let activeTask {
            logger.debug("Background location-change sync already in flight; joining existing task")
            if let observation = await acceptedFireObservation(), !Task.isCancelled {
                _ = try? await coordinator.enqueueAndWait(
                    .init(trigger: .backgroundFireObservation, fireObservation: observation)
                )
            }
            await activeTask.value
            return
        }

        let coordinator = self.coordinator
        let watchEngine = self.watchEngine
        let riskChangeEngine = self.riskChangeEngine
        let notificationSettingsProvider = self.notificationSettingsProvider
        let logger = self.logger

        let task = Task {
            do {
                let snapshot = try await coordinator.enqueueAndWait(
                    .backgroundLocationChange,
                    locationContext: nil,
                    remoteAlertContext: nil
                )
                try Task.checkCancellation()
                guard let locationSnapshot = snapshot.locationSnapshot else {
                    logger.notice("Skipping background location-change watch evaluation because no location snapshot was returned")
                    return
                }

                _ = await Self.evaluateWatch(using: watchEngine, snapshot: locationSnapshot, alerts: snapshot.alerts)

                try Task.checkCancellation()
                let settings = await notificationSettingsProvider.current()
                try Task.checkCancellation()
                _ = await riskChangeEngine.run(
                    change: snapshot.riskProfileChange,
                    isEnabled: settings.riskChangeNotificationsEnabled,
                    activeLocationKey: snapshot.riskComparisonLocationKey
                )
            } catch is CancellationError {
                // Expiration stops discretionary notification work; presence is already retained.
            } catch {
                logger.error(
                    "Failed to execute background location-change ingestion: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        activeTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        activeTask = nil
    }
}
