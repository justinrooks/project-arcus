//
//  SpcProviderV1.swift
//  SkyAware
//
//  Created by Justin Rooks on 9/18/25.
//

import Foundation
import OSLog

actor SpcProvider {
    struct OutlookSyncWaiter {
        let continuation: CheckedContinuation<SpcOutlookSyncOutcome, Never>
        let executionMode: HTTPExecutionMode
    }

    let logger = Logger.providersSpc
    let signposter:OSSignposter
    let outlookRepo: ConvectiveOutlookRepo
    let mesoRepo: MesoRepo
    let alertRepo: AlertRepo
    let stormRiskRepo: StormRiskRepo
    let severeRiskRepo: SevereRiskRepo
    let fireRiskRepo: FireRiskRepo
    let spcMapBatchPersistenceRepo: SpcMapBatchPersistenceRepo
    let mapBatchPersistenceFailureInjection: SpcMapBatchPersistenceFailureInjection
    let client: SpcClient
    let feedStateStore: FeedStateStore?
    let onFireRevisionReplaced: @Sendable () async -> Void
    let beforeOutlookCommit: @Sendable () async -> Void
    let beforeOutlookPublication: @Sendable () async -> Void
    let outlookPublicationDateProvider: (@Sendable () async throws -> Date?)?
    
    // Convective freshness Stream
    var latestConvective: Date?
    var convectiveContinuations: [UUID: AsyncStream<Date>.Continuation] = [:]
    var mapSyncTask: Task<SpcMapSyncOutcome, Never>?
    var mapSyncIncludesFire = false
    var mesoSyncTask: Task<SpcMesoSyncOutcome, Never>?
    var outlookSyncTask: Task<SpcOutlookSyncOutcome, Never>?
    var outlookSyncRunID: UUID?
    var outlookSyncCommitRunID: UUID?
    var outlookSyncWaiters: [UUID: OutlookSyncWaiter] = [:]
    var pendingOutlookSyncWaiters: [UUID: OutlookSyncWaiter] = [:]
    var pendingOutlookSyncWaiterOrder: [UUID] = []

    #if DEBUG
    var outlookSyncWaiterCountContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    var pendingOutlookSyncWaiterCountContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]
    #endif
    var lastMapSyncFinishedAt: Date?
    var futureCategoricalAcceptedAt: [SPCForecastDay: Date] = [:]
    var futureHazardsAcceptedAt: Date?
    let mapSyncCooldownSeconds: TimeInterval = 20
    
    init(outlookRepo: ConvectiveOutlookRepo,
         mesoRepo: MesoRepo,
         alertRepo: AlertRepo,
         stormRiskRepo: StormRiskRepo,
         severeRiskRepo: SevereRiskRepo,
         fireRiskRepo: FireRiskRepo,
         spcMapBatchPersistenceRepo: SpcMapBatchPersistenceRepo,
         mapBatchPersistenceFailureInjection: SpcMapBatchPersistenceFailureInjection = .none,
         client: SpcClient,
         feedStateStore: FeedStateStore? = nil,
         onFireRevisionReplaced: @escaping @Sendable () async -> Void = {},
         beforeOutlookCommit: @escaping @Sendable () async -> Void = {},
         beforeOutlookPublication: @escaping @Sendable () async -> Void = {},
         outlookPublicationDateProvider: (@Sendable () async throws -> Date?)? = nil) {
        signposter = OSSignposter(logger: logger)
        self.outlookRepo = outlookRepo
        self.mesoRepo = mesoRepo
        self.alertRepo = alertRepo
        self.stormRiskRepo = stormRiskRepo
        self.severeRiskRepo = severeRiskRepo
        self.fireRiskRepo = fireRiskRepo
        self.spcMapBatchPersistenceRepo = spcMapBatchPersistenceRepo
        self.mapBatchPersistenceFailureInjection = mapBatchPersistenceFailureInjection
        self.client = client
        self.feedStateStore = feedStateStore
        self.onFireRevisionReplaced = onFireRevisionReplaced
        self.beforeOutlookCommit = beforeOutlookCommit
        self.beforeOutlookPublication = beforeOutlookPublication
        self.outlookPublicationDateProvider = outlookPublicationDateProvider
    }

    func convectiveIssueUpdates() async -> AsyncStream<Date> {
//        AsyncStream<Date>(bufferingPolicy: .bufferingNewest(1)) { continuation in
        AsyncStream<Date> { continuation in
            // Seed with cached value if we have one
            if let latestConvective { continuation.yield(latestConvective) }
            // Store continuation so we can yield future updates
            let id = UUID()
            convectiveContinuations[id] = continuation
            continuation.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.removeConvectiveContinuation(id: id)
                }
            }
        }
    }

    // MARK: Private methods
    private func removeConvectiveContinuation(id: UUID) {
        convectiveContinuations[id] = nil
    }

    func shouldSkipMapSync(now: Date = Date()) -> Bool {
        guard let lastMapSyncFinishedAt else { return false }
        return now.timeIntervalSince(lastMapSyncFinishedAt) < mapSyncCooldownSeconds
    }
}
