//
//  SpcProvider+Syncing.swift
//  SkyAware
//
//  Created by Justin Rooks on 11/1/25.
//

import Foundation
import OSLog

// MARK: SpcSyncing
extension SpcProvider: SpcSyncing {
    private static let mapSyncMaxConcurrentProducts = 3
    private static let mapProducts: [GeoJSONProduct] = [.categorical, .hail, .wind, .tornado, .fireRH]

    func sync() async {
        let runInterval = signposter.beginInterval("Spc Sync")

        async let textSync: Void = syncTextProducts()
        async let mapSync: Void = syncMapProducts()
        _ = await (textSync, mapSync)

        signposter.endInterval("Background Run", runInterval)
    }
    
    func syncMapProducts() async {
        _ = await syncMapProductsOutcome()
    }

    func syncMapProductsOutcome() async -> SpcMapSyncOutcome {
        await syncMapProductsOutcome(now: Date.init)
    }

    func revalidateMapProductsForFireProjection() async -> SpcMapSyncOutcome {
        await syncMapProductsOutcome(now: Date.init, revalidatingFire: true)
    }

    func syncMapProductsOutcome(
        now: @escaping @Sendable () -> Date,
        revalidatingFire: Bool = false
    ) async -> SpcMapSyncOutcome {
        if revalidatingFire && Task.isCancelled { return .failed }
        if let inFlight = mapSyncTask {
            logger.debug("SPC map sync already in-flight; joining existing task")
            let outcome = await inFlight.value
            if revalidatingFire,
               outcome.fire == .skipped || (outcome.fire == .accepted && outcome.fireTransportSource == .localCache) {
                return await syncMapProductsOutcome(now: now, revalidatingFire: true)
            }
            return outcome
        }

        logger.info("SPC map sync started")
        let task = Task { [self] in
            await runMapProductsSync(now: now, revalidatingFire: revalidatingFire)
        }
        mapSyncTask = task
        return await task.value
    }

    private func runMapProductsSync(
        now: @Sendable () -> Date,
        revalidatingFire: Bool
    ) async -> SpcMapSyncOutcome {
        let runInterval = signposter.beginInterval("Spc Sync Map Products")
        var mapSyncOutcome: SpcMapSyncOutcome = .failed
        defer {
            signposter.endInterval("Spc Sync Map Products", runInterval)
            mapSyncTask = nil
            if !Task.isCancelled && mapSyncOutcome.isFullyAccepted {
                lastMapSyncFinishedAt = now()
            } else if revalidatingFire {
                lastMapSyncFinishedAt = nil
            }
            logger.info(
                "SPC map sync finished outcome=\(Self.mapSyncOutcomeLogName(mapSyncOutcome), privacy: .public)"
            )
        }

        if Task.isCancelled { return .failed }
        if !revalidatingFire && shouldSkipMapSync(now: now()) {
            mapSyncOutcome = .skipped
        } else {
            let attemptedAt = now()
            await record(failure: .cancelled, feedID: "spc.map.convective", now: attemptedAt)
            await record(failure: .cancelled, feedID: "spc.map.fire", now: attemptedAt)
            let stagedBatch = await stageMapProducts(now: now, revalidatingFire: revalidatingFire)
            mapSyncOutcome = await persistStagedMapProducts(stagedBatch, now: now, revalidatingFire: revalidatingFire)
        }
        // Retry each failed future day without fetching or republishing accepted current domains.
        _ = await syncFutureCategoricalForecast(for: .day2)
        _ = await syncFutureCategoricalForecast(for: .day3)
        await syncFutureHazardForecast()
        return mapSyncOutcome
    }

    private func syncFutureHazardForecast() async {
        if let acceptedAt = futureHazardsAcceptedAt,
           Date().timeIntervalSince(acceptedAt) < mapSyncCooldownSeconds { return }
        let feedID = "spc.map.hazards.day2"
        var source: HTTPResponse.Source?
        do {
            try Task.checkCancellation()
            var responses: [GeoJSONProduct: HTTPResponse] = [:]
            for product in [GeoJSONProduct.tornado, .hail, .wind] {
                try Task.checkCancellation()
                let response = try await client.fetchGeoJsonResponse(for: product, day: .day2)
                source = response.source
                guard response.source == .live || response.source == .cacheRevalidated304,
                      response.data != nil else { throw SpcError.missingData }
                responses[product] = response
            }
            try await spcMapBatchPersistenceRepo.acceptHazardForecast(responses, day: .day2, now: Date())
            futureHazardsAcceptedAt = Date()
            await recordMapDomain(outcome: .accepted, source: source, feedID: feedID)
        } catch {
            await recordMapDomain(outcome: .rejected, source: source, feedID: feedID)
        }
    }
    
    private func syncFutureCategoricalForecast(for day: SPCForecastDay) async -> Bool {
        if let acceptedAt = futureCategoricalAcceptedAt[day],
           Date().timeIntervalSince(acceptedAt) < mapSyncCooldownSeconds { return true }
        let feedID = "spc.map.categorical.day\(day.rawValue)"
        var source: HTTPResponse.Source?
        do {
            try Task.checkCancellation()
            let response = try await client.fetchGeoJsonResponse(for: .categorical, day: day)
            source = response.source
            guard let data = response.data else { throw SpcError.missingData }
            try await spcMapBatchPersistenceRepo.acceptCategoricalForecast(
                data, day: day, source: response.source, now: Date()
            )
            futureCategoricalAcceptedAt[day] = Date()
            await recordMapDomain(outcome: .accepted, source: source, feedID: feedID)
            return true
        } catch {
            await recordMapDomain(outcome: .rejected, source: source, feedID: feedID)
            return false
        }
    }

    func syncTextProducts() async {
        let runInterval = signposter.beginInterval("Spc Sync Text")
        async let convectiveSync = syncConvectiveOutlooks()
        _ = await convectiveSync
        signposter.endInterval("Background Run", runInterval)
    }

    func syncConvectiveOutlooks() async -> SpcOutlookSyncOutcome {
        let waiterID = UUID()
        let executionMode = HTTPExecutionMode.current
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                addOutlookSyncWaiter(
                    withID: waiterID,
                    continuation: continuation,
                    executionMode: executionMode
                )
            }
        } onCancel: {
            Task {
                await self.cancelOutlookSyncWaiter(withID: waiterID)
            }
        }
    }

    private func addOutlookSyncWaiter(
        withID waiterID: UUID,
        continuation: CheckedContinuation<SpcOutlookSyncOutcome, Never>,
        executionMode: HTTPExecutionMode
    ) {
        let waiter = OutlookSyncWaiter(continuation: continuation, executionMode: executionMode)

        if outlookSyncTask != nil, outlookSyncWaiters.isEmpty {
            pendingOutlookSyncWaiters[waiterID] = waiter
            pendingOutlookSyncWaiterOrder.append(waiterID)
            #if DEBUG
            notifyPendingOutlookSyncWaiterCountObservers()
            #endif
            logger.debug("SPC convective outlook sync is cancelling; queueing a new request")
            return
        }

        outlookSyncWaiters[waiterID] = waiter
        #if DEBUG
        notifyOutlookSyncWaiterCountObservers()
        #endif

        if outlookSyncTask != nil {
            logger.debug("SPC convective outlook sync already in-flight; joining existing task")
            return
        }

        logger.info("SPC convective outlook sync started")
        let runID = UUID()
        let task = Task { [self] () -> SpcOutlookSyncOutcome in
            await HTTPExecutionMode.$current.withValue(executionMode) {
                await runConvectiveOutlookSync(runID: runID)
            }
        }
        outlookSyncTask = task
        outlookSyncRunID = runID

        Task { [self] in
            let outcome = await task.value
            finishOutlookSync(outcome, runID: runID)
        }
    }

    private func cancelOutlookSyncWaiter(withID waiterID: UUID) {
        if let waiter = pendingOutlookSyncWaiters.removeValue(forKey: waiterID) {
            pendingOutlookSyncWaiterOrder.removeAll { $0 == waiterID }
            waiter.continuation.resume(returning: .cancelled)
            #if DEBUG
            notifyPendingOutlookSyncWaiterCountObservers()
            #endif
            return
        }

        guard let waiter = outlookSyncWaiters[waiterID] else { return }
        let isFinalWaiter = outlookSyncWaiters.count == 1
        if isFinalWaiter, outlookSyncCommitRunID == outlookSyncRunID {
            logger.debug("SPC convective outlook sync cancellation arrived after commit reservation")
            return
        }

        if isFinalWaiter {
            outlookSyncTask?.cancel()
        }
        outlookSyncWaiters.removeValue(forKey: waiterID)
        waiter.continuation.resume(returning: .cancelled)
        #if DEBUG
        notifyOutlookSyncWaiterCountObservers()
        #endif

    }

    private func finishOutlookSync(_ outcome: SpcOutlookSyncOutcome, runID: UUID) {
        guard outlookSyncRunID == runID else { return }

        let waiters = outlookSyncWaiters.values
        outlookSyncWaiters.removeAll()
        outlookSyncTask = nil
        outlookSyncRunID = nil
        outlookSyncCommitRunID = nil
        waiters.forEach { $0.continuation.resume(returning: outcome) }
        #if DEBUG
        notifyOutlookSyncWaiterCountObservers()
        #endif

        startPendingOutlookSyncIfNeeded()
    }

    private func startPendingOutlookSyncIfNeeded() {
        guard pendingOutlookSyncWaiters.isEmpty == false else { return }

        let waiters = pendingOutlookSyncWaiters
        let waiterOrder = pendingOutlookSyncWaiterOrder
        pendingOutlookSyncWaiters.removeAll()
        pendingOutlookSyncWaiterOrder.removeAll()
        #if DEBUG
        notifyPendingOutlookSyncWaiterCountObservers()
        #endif

        for waiterID in waiterOrder {
            guard let waiter = waiters[waiterID] else { continue }
            addOutlookSyncWaiter(
                withID: waiterID,
                continuation: waiter.continuation,
                executionMode: waiter.executionMode
            )
        }
    }

    #if DEBUG
    func waitForOutlookSyncWaiterCount(atLeast count: Int) async {
        guard outlookSyncWaiters.count < count else { return }
        await withCheckedContinuation { continuation in
            outlookSyncWaiterCountContinuations[count, default: []].append(continuation)
        }
    }

    private func notifyOutlookSyncWaiterCountObservers() {
        let satisfiedCounts = outlookSyncWaiterCountContinuations.keys.filter { $0 <= outlookSyncWaiters.count }
        for count in satisfiedCounts {
            let continuations = outlookSyncWaiterCountContinuations.removeValue(forKey: count) ?? []
            continuations.forEach { $0.resume() }
        }
    }

    func waitForPendingOutlookSyncWaiterCount(atLeast count: Int) async {
        guard pendingOutlookSyncWaiters.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingOutlookSyncWaiterCountContinuations[count, default: []].append(continuation)
        }
    }

    private func notifyPendingOutlookSyncWaiterCountObservers() {
        let satisfiedCounts = pendingOutlookSyncWaiterCountContinuations.keys.filter {
            $0 <= pendingOutlookSyncWaiters.count
        }
        for count in satisfiedCounts {
            let continuations = pendingOutlookSyncWaiterCountContinuations.removeValue(forKey: count) ?? []
            continuations.forEach { $0.resume() }
        }
    }
    #endif

    private func runConvectiveOutlookSync(runID: UUID) async -> SpcOutlookSyncOutcome {
        let runInterval = signposter.beginInterval("Spc Sync Convective Outlooks")
        defer {
            signposter.endInterval("Background Run", runInterval)
        }

        await record(failure: .cancelled, feedID: "spc.outlook")

        let transport = SpcTextTransportTracker()
        let trackingClient = SourceTrackingSpcClient(client: client, transport: transport)

        do {
            await beforeOutlookCommit()
            let source = try await outlookRepo.refreshConvectiveOutlooks(using: trackingClient) { [self] in
                await reserveOutlookSyncCommit(for: runID)
            }
            await record(
                source: source,
                canonicalAccepted: source == .live || source == .cacheRevalidated304,
                feedID: "spc.outlook"
            )
            try Task.checkCancellation()
            let outcome = Self.outlookOutcome(for: source)
            guard outcome.isCanonicalAcceptance else {
                logger.info("SPC convective outlook sync finished result=\(String(describing: outcome), privacy: .public) persistedPublished=false")
                return outcome
            }

            do {
                let publicationDate: Date?
                if let outlookPublicationDateProvider {
                    publicationDate = try await outlookPublicationDateProvider()
                } else {
                    publicationDate = try await latestIssue(for: .convective)
                }
                if let publicationDate {
                    await beforeOutlookPublication()
                    try Task.checkCancellation()
                    logger.info(
                        "SPC convective outlook sync finished result=\(String(describing: outcome), privacy: .public) latestPersistedPublished=\(publicationDate, privacy: .public)"
                    )
                    publishConvectiveIssue(publicationDate)
                } else {
                    logger.info("SPC convective outlook sync finished result=\(String(describing: outcome), privacy: .public) latestPersistedPublished=none")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("Convective outlook sync persisted but publication lookup failed: \(error.localizedDescription, privacy: .public)")
            }
            return outcome
        } catch is CancellationError {
            logger.notice("Convective outlook sync cancelled")
            await record(source: await transport.source, failure: .cancelled, feedID: "spc.outlook")
            return .cancelled
        } catch SpcError.parsingError {
            logger.error("Convective outlook sync rejected")
            await record(source: await transport.source, failure: .rejected, feedID: "spc.outlook")
            return .rejected
        } catch {
            logger.error("Error syncing convective outlook text products: \(error.localizedDescription, privacy: .public)")
            let source = await transport.source
            await record(
                source: source,
                failure: source == nil ? .transport : .persistence,
                feedID: "spc.outlook"
            )
            return .failed
        }
    }

    private func reserveOutlookSyncCommit(for runID: UUID) -> Bool {
        guard outlookSyncRunID == runID, outlookSyncWaiters.isEmpty == false else { return false }
        outlookSyncCommitRunID = runID
        return true
    }

    private static func outlookOutcome(for source: HTTPResponse.Source) -> SpcOutlookSyncOutcome {
        switch source {
        case .live:
            .live
        case .cacheRevalidated304:
            .revalidated
        case .localCache:
            .localCache
        case .cacheFallback:
            .errorFallback
        }
    }

    private func record(
        source: HTTPResponse.Source? = nil,
        canonicalAccepted: Bool = false,
        failure: FeedStateFailureClassification? = nil,
        feedID: String,
        now: Date = .now,
        deferredUntil: Date? = nil
    ) async {
        guard let feedStateStore else { return }
        let networkSucceeded = source == .live || source == .cacheRevalidated304
        do {
            _ = try await feedStateStore.update(
                .init(
                    feedID: feedID,
                    attemptedAt: now,
                    networkSucceededAt: networkSucceeded ? now : nil,
                    canonicalAcceptedAt: canonicalAccepted ? now : nil,
                    validAt: canonicalAccepted ? now : nil,
                    transportSource: source.map(Self.feedStateTransportSource(for:)),
                    failure: failure ?? (source == .cacheFallback ? .transport : nil),
                    deferredUntil: deferredUntil
                )
            )
        } catch {
            logger.error("Unable to record SPC feed state feed=\(feedID, privacy: .public) error=\(String(describing: error), privacy: .public)")
        }
    }

    private func recordMapDomain(
        outcome: SpcMapSyncDomainOutcome,
        source: HTTPResponse.Source?,
        feedID: String,
        now: Date = .now
    ) async {
        switch outcome {
        case .accepted:
            await record(
                source: source,
                canonicalAccepted: source == .live || source == .cacheRevalidated304,
                feedID: feedID,
                now: now
            )
        case .deferred(let valid):
            await record(source: source, feedID: feedID, now: now, deferredUntil: valid)
        case .rejected:
            await record(
                source: source,
                failure: source == nil || source == .cacheFallback ? .transport : .rejected,
                feedID: feedID,
                now: now
            )
        case .failed:
            await record(
                source: source,
                failure: source == nil ? .transport : .persistence,
                feedID: feedID,
                now: now
            )
        case .skipped:
            break
        }
    }

    private static func feedStateTransportSource(for source: HTTPResponse.Source) -> FeedStateTransportSource {
        switch source {
        case .live:
            .live
        case .cacheRevalidated304:
            .revalidated
        case .localCache:
            .localCache
        case .cacheFallback:
            .errorFallback
        }
    }
    
    // MARK: Private methods
    private func publishConvectiveIssue(_ date: Date) {
        latestConvective = date
        for c in convectiveContinuations.values { c.yield(date) }
    }

    private static func runMapProductSync(
        named name: String,
        logger: Logger,
        operation: @Sendable () async throws -> Void
    ) async -> SpcMapSyncDomainOutcome {
        do {
            try await operation()
            return .accepted
        } catch let rejection as SpcDay1SourceRejection {
            logger.notice("SPC map product sync rejected for \(name, privacy: .public) reason=\(rejection.rawValue, privacy: .public)")
            return .rejected
        } catch is CancellationError {
            logger.notice("SPC map product sync cancelled for \(name, privacy: .public)")
            return .failed
        } catch {
            logger.error("Error loading SPC map feed product=\(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    private static func mapSyncOutcomeLogName(_ outcome: SpcMapSyncOutcome) -> String {
        "convective=\(mapSyncDomainOutcomeLogName(outcome.convective)),fire=\(mapSyncDomainOutcomeLogName(outcome.fire))"
    }

    private static func mapSyncDomainOutcomeLogName(_ outcome: SpcMapSyncDomainOutcome) -> String {
        switch outcome {
        case .accepted:
            return "accepted"
        case .rejected:
            return "rejected"
        case .deferred:
            return "deferred"
        case .skipped:
            return "skipped"
        case .failed:
            return "failed"
        }
    }

    private func stageMapProducts(now: @Sendable () -> Date, revalidatingFire: Bool) async -> StagedSpcMapProductBatch {
        let logger = self.logger
        let client = self.client
        let fireEvaluationTime = now()

        let stagedProducts = await withTaskGroup(
            of: (GeoJSONProduct, StagedSpcMapProduct).self,
            returning: [GeoJSONProduct: StagedSpcMapProduct].self
        ) { group in
            var pending = Self.mapProducts[...]
            var active = 0
            var results: [GeoJSONProduct: StagedSpcMapProduct] = [:]

            func enqueueNext() {
                guard let product = pending.popFirst() else { return }
                active += 1
                group.addTask {
                    let staged = await self.fetchStagedMapProduct(
                        product: product, client: client, fireEvaluationTime: fireEvaluationTime,
                        requiresRevalidation: revalidatingFire && product == .fireRH
                    )
                    return (product, staged)
                }
            }

            for _ in 0..<min(Self.mapSyncMaxConcurrentProducts, Self.mapProducts.count) {
                enqueueNext()
            }

            while active > 0 {
                guard let (product, staged) = await group.next() else { break }
                active -= 1
                results[product] = staged

                if Task.isCancelled {
                    group.cancelAll()
                    break
                }

                enqueueNext()
            }

            return results
        }

        // Check Day 1 as a complete batch, including requests that cross VALID in flight.
        let evaluatedAt = now()
        let validation = StagedSpcMapBatchValidation(
            convective: validateConvectiveDomain(stagedProducts, now: evaluatedAt),
            fire: validateFireDomain(stagedProducts[.fireRH], now: fireEvaluationTime)
        )
        logStagedMapBatchProducts(stagedProducts)
        switch validation.convective {
        case .accepted(let anchorIssued, let anchorValid, let anchorExpires):
            logger.info(
                "spc_map_convective_validation result=accepted reason=none productCount=\(stagedProducts.count, privacy: .public) anchorIssued=\(Self.isoTimestamp(anchorIssued), privacy: .public) anchorValid=\(Self.isoTimestamp(anchorValid), privacy: .public) anchorExpires=\(Self.isoTimestamp(anchorExpires), privacy: .public)"
            )
        case .acceptedAllClear(let syncTime):
            logger.info(
                "spc_map_convective_validation result=accepted_all_clear reason=none productCount=\(stagedProducts.count, privacy: .public) syncTime=\(Self.isoTimestamp(syncTime), privacy: .public)"
            )
        case .deferred(let window):
            logger.info(
                "spc_map_convective_validation result=deferred reason=future_validity anchorIssued=\(Self.isoTimestamp(window.issued), privacy: .public) anchorValid=\(Self.isoTimestamp(window.valid), privacy: .public) anchorExpires=\(Self.isoTimestamp(window.expires), privacy: .public)"
            )
        case .rejected(let reason):
            logger.warning(
                "spc_map_convective_validation result=rejected reason=\(reason, privacy: .public) productCount=\(stagedProducts.count, privacy: .public)"
            )
        }
        switch validation.fire {
        case .accepted(let anchorIssued, let anchorValid, let anchorExpires):
            logger.info(
                "spc_map_fire_validation result=accepted reason=none anchorIssued=\(Self.isoTimestamp(anchorIssued), privacy: .public) anchorValid=\(Self.isoTimestamp(anchorValid), privacy: .public) anchorExpires=\(Self.isoTimestamp(anchorExpires), privacy: .public)"
            )
        case .acceptedAllClear(let syncTime):
            logger.info(
                "spc_map_fire_validation result=accepted_all_clear reason=none syncTime=\(Self.isoTimestamp(syncTime), privacy: .public)"
            )
        case .deferred:
            break
        case .rejected(let reason):
            logger.warning(
                "spc_map_fire_validation result=rejected reason=\(reason, privacy: .public)"
            )
        }
        return StagedSpcMapProductBatch(products: stagedProducts, validation: validation, evaluatedAt: evaluatedAt)
    }

    private func persistStagedMapProducts(
        _ batch: StagedSpcMapProductBatch,
        now: @Sendable () -> Date,
        revalidatingFire: Bool
    ) async -> SpcMapSyncOutcome {
        let convectiveTransport = Self.transportSource(
            in: batch.products,
            for: [.categorical, .hail, .wind, .tornado]
        )
        let fireTransport = Self.transportSource(in: batch.products, for: [.fireRH])

        let convectiveOutcome: SpcMapSyncDomainOutcome
        let convectiveSource: SpcMapSourceIdentity?
        if convectiveTransport == .cacheFallback {
            logger.notice("spc_map_convective_persistence result=skipped reason=transport_fallback committed=false")
            convectiveOutcome = .rejected
            convectiveSource = nil
        } else {
            switch batch.validation.convective {
        case .accepted(let anchorIssued, let anchorValid, let anchorExpires):
            let stagedClient = StagedMapSyncClient(stagedProducts: batch.products)
            convectiveOutcome = await Self.runMapProductSync(
                named: "accepted_convective_batch_transaction",
                logger: logger,
                operation: { [spcMapBatchPersistenceRepo] in
                    try await spcMapBatchPersistenceRepo.commitAcceptedConvectiveBatch(
                        using: stagedClient,
                        anchorIssued: anchorIssued,
                        anchorValid: anchorValid,
                        anchorExpires: anchorExpires,
                        acceptedAt: batch.evaluatedAt,
                        failureInjection: mapBatchPersistenceFailureInjection
                    )
                }
            )
            let succeeded = convectiveOutcome == .accepted
            logger.info(
                "spc_map_convective_persistence result=\(succeeded ? "committed" : Self.mapSyncDomainOutcomeLogName(convectiveOutcome), privacy: .public) committed=\(succeeded, privacy: .public) anchorIssued=\(Self.isoTimestamp(anchorIssued), privacy: .public) anchorValid=\(Self.isoTimestamp(anchorValid), privacy: .public) anchorExpires=\(Self.isoTimestamp(anchorExpires), privacy: .public)"
            )
            convectiveSource = succeeded
                ? .forecast(issued: anchorIssued, valid: anchorValid, expires: anchorExpires)
                : nil
        case .acceptedAllClear(let syncTime):
            let window = batch.products[.categorical]?.windowMetadata
            convectiveOutcome = await Self.runMapProductSync(
                named: "accepted_all_clear_convective_batch_transaction",
                logger: logger,
                operation: { [spcMapBatchPersistenceRepo] in
                    try await spcMapBatchPersistenceRepo.commitAcceptedAllClearConvectiveBatch(
                        syncTime: syncTime,
                        window: window.map { ($0.issued, $0.valid, $0.expires) },
                        failureInjection: mapBatchPersistenceFailureInjection
                    )
                }
            )
            let succeeded = convectiveOutcome == .accepted
            logger.info(
                "spc_map_convective_persistence result=\(succeeded ? "committed_all_clear" : Self.mapSyncDomainOutcomeLogName(convectiveOutcome), privacy: .public) committed=\(succeeded, privacy: .public) syncTime=\(Self.isoTimestamp(syncTime), privacy: .public)"
            )
            convectiveSource = succeeded ? .acceptedAllClear(at: syncTime) : nil
        case .deferred(let window):
            convectiveOutcome = .deferred(until: window.valid)
            convectiveSource = nil
        case .rejected(let reason):
            logger.info(
                "spc_map_convective_persistence result=skipped reason=\(reason, privacy: .public) committed=false"
            )
            convectiveOutcome = .rejected
            convectiveSource = nil
            }
        }
        await recordMapDomain(
            outcome: convectiveOutcome,
            source: convectiveTransport,
            feedID: "spc.map.convective",
            now: now()
        )

        let fireOutcome: SpcMapSyncDomainOutcome
        let fireSource: SpcMapSourceIdentity?
        if fireTransport == .cacheFallback {
            logger.notice("spc_map_fire_persistence result=skipped reason=transport_fallback committed=false")
            fireOutcome = .rejected
            fireSource = nil
        } else if revalidatingFire && fireTransport?.isNetworkBacked != true {
            logger.notice("spc_map_fire_persistence result=skipped reason=revalidation_required committed=false")
            fireOutcome = .rejected
            fireSource = nil
        } else {
            switch batch.validation.fire {
        case .accepted(let anchorIssued, let anchorValid, let anchorExpires):
            let stagedClient = StagedMapSyncClient(stagedProducts: batch.products)
            fireOutcome = await Self.runMapProductSync(
                named: "accepted_fire_batch_transaction",
                logger: logger,
                operation: { [spcMapBatchPersistenceRepo] in
                    try await spcMapBatchPersistenceRepo.commitAcceptedFireBatch(
                        using: stagedClient,
                        anchorIssued: anchorIssued,
                        anchorValid: anchorValid,
                        anchorExpires: anchorExpires
                    )
                }
            )
            let succeeded = fireOutcome == .accepted
            logger.info(
                "spc_map_fire_persistence result=\(succeeded ? "committed" : "failed", privacy: .public) committed=\(succeeded, privacy: .public) anchorIssued=\(Self.isoTimestamp(anchorIssued), privacy: .public) anchorValid=\(Self.isoTimestamp(anchorValid), privacy: .public) anchorExpires=\(Self.isoTimestamp(anchorExpires), privacy: .public)"
            )
            fireSource = succeeded
                ? .forecast(issued: anchorIssued, valid: anchorValid, expires: anchorExpires)
                : nil
        case .acceptedAllClear(let syncTime):
            fireOutcome = await Self.runMapProductSync(
                named: "accepted_all_clear_fire_batch_transaction",
                logger: logger,
                operation: { [spcMapBatchPersistenceRepo] in
                    try await spcMapBatchPersistenceRepo.commitAcceptedAllClearFireBatch(syncTime: syncTime)
                }
            )
            let succeeded = fireOutcome == .accepted
            logger.info(
                "spc_map_fire_persistence result=\(succeeded ? "committed_all_clear" : "failed", privacy: .public) committed=\(succeeded, privacy: .public) syncTime=\(Self.isoTimestamp(syncTime), privacy: .public)"
            )
            fireSource = succeeded ? .acceptedAllClear(at: syncTime) : nil
        case .deferred:
            fireOutcome = .rejected
            fireSource = nil
        case .rejected(let reason):
            logger.info(
                "spc_map_fire_persistence result=skipped reason=\(reason, privacy: .public) committed=false"
            )
            fireOutcome = .rejected
            fireSource = nil
            }
        }
        await recordMapDomain(
            outcome: fireOutcome,
            source: fireTransport,
            feedID: "spc.map.fire",
            now: now()
        )

        return SpcMapSyncOutcome(
            convective: convectiveOutcome,
            fire: fireOutcome,
            convectiveSource: convectiveSource,
            fireSource: fireSource,
            convectiveTransportSource: convectiveTransport.map(Self.mapTransportSource(for:)),
            fireTransportSource: fireTransport.map(Self.mapTransportSource(for:))
        )
    }

    private func fetchStagedMapProduct(
        product: GeoJSONProduct,
        client: any SpcClient,
        fireEvaluationTime: Date,
        requiresRevalidation: Bool
    ) async -> StagedSpcMapProduct {
        do {
            let response = if requiresRevalidation {
                try await client.fetchRevalidatedFireResponse()
            } else {
                try await client.fetchGeoJsonResponse(for: product)
            }
            guard let data = response.data else { throw SpcError.missingData }
            guard let decoded: GeoJSONFeatureCollection = JsonParser.decode(from: data) else {
                return StagedSpcMapProduct(
                    product: product,
                    decoded: .empty,
                    featureCount: 0,
                    materialPolygonCount: 0,
                    issued: nil,
                    valid: nil,
                    expires: nil,
                    data: nil,
                    transportSource: response.source,
                    status: .rejected(reason: "decode_failed"),
                    windowMetadata: nil
                )
            }

            let firstProperties = decoded.features.first?.properties
            let issued = firstProperties?.ISSUE.asUTCDate()
            let valid = firstProperties?.VALID.asUTCDate()
            let expires = firstProperties?.EXPIRE.asUTCDate()
            let metadata: StagedProductWindowMetadata?
            let status: StagedSpcMapProductValidation
            do {
                metadata = try await preflightMetadata(
                    for: product, decoded: decoded, fireEvaluationTime: fireEvaluationTime
                )
                status = .accepted
            } catch {
                let reason = (error as? StagedProductPreflightError)?.reason ?? "\(product.rawValue)_preflight_failed"
                return StagedSpcMapProduct(
                    product: product,
                    decoded: decoded,
                    featureCount: decoded.features.count,
                    materialPolygonCount: decoded.materialPolygonCount,
                    issued: issued,
                    valid: valid,
                    expires: expires,
                    data: data,
                    transportSource: response.source,
                    status: .rejected(reason: reason),
                    windowMetadata: nil
                )
            }
            let materialPolygonCount = decoded.materialPolygonCount
            return StagedSpcMapProduct(
                product: product,
                decoded: decoded,
                featureCount: decoded.features.count,
                materialPolygonCount: materialPolygonCount,
                issued: issued,
                valid: valid,
                expires: expires,
                data: materialPolygonCount == 0 ? Self.emptyFeatureCollectionData() : data,
                transportSource: response.source,
                status: status,
                windowMetadata: metadata
            )
        } catch is CancellationError {
            return StagedSpcMapProduct(
                product: product,
                decoded: .empty,
                featureCount: 0,
                materialPolygonCount: 0,
                issued: nil,
                valid: nil,
                expires: nil,
                data: nil,
                transportSource: nil,
                status: .rejected(reason: "cancelled"),
                windowMetadata: nil
            )
        } catch {
            return StagedSpcMapProduct(
                product: product,
                decoded: .empty,
                featureCount: 0,
                materialPolygonCount: 0,
                issued: nil,
                valid: nil,
                expires: nil,
                data: nil,
                transportSource: nil,
                status: .rejected(reason: "fetch_failed"),
                windowMetadata: nil
            )
        }
    }

    private static func emptyFeatureCollectionData() -> Data? {
        try? JSONEncoder().encode(GeoJSONFeatureCollection.empty)
    }

    private static func transportSource(
        in stagedProducts: [GeoJSONProduct: StagedSpcMapProduct],
        for products: [GeoJSONProduct]
    ) -> HTTPResponse.Source? {
        let sources = products.compactMap { stagedProducts[$0]?.transportSource }
        guard sources.count == products.count else { return nil }
        if sources.contains(.cacheFallback) { return .cacheFallback }
        if sources.contains(.localCache) { return .localCache }
        if sources.contains(.cacheRevalidated304) { return .cacheRevalidated304 }
        return .live
    }

    private static func mapTransportSource(for source: HTTPResponse.Source) -> SpcMapTransportSource {
        switch source {
        case .live:
            .live
        case .cacheRevalidated304:
            .revalidated
        case .localCache:
            .localCache
        case .cacheFallback:
            .errorFallback
        }
    }

    private func validateConvectiveDomain(
        _ stagedProducts: [GeoJSONProduct: StagedSpcMapProduct],
        now: Date
    ) -> StagedSpcMapDomainValidation {
        let products: [GeoJSONProduct] = [.categorical, .hail, .wind, .tornado]

        guard let categorical = stagedProducts[.categorical] else {
            return .rejected(reason: "categorical_missing")
        }
        let categoricalWindow = categorical.windowMetadata
        var hasMaterialGeometry = false
        for product in products {
            guard let staged = stagedProducts[product] else {
                return .rejected(reason: "\(product.rawValue)_missing")
            }
            if case .rejected(let reason) = staged.status {
                return .rejected(reason: reason)
            }
            if let window = staged.windowMetadata, window != categoricalWindow {
                return .rejected(reason: categoricalWindow == nil
                    ? "\(product.rawValue)_unanchored_window"
                    : "\(product.rawValue)_mixed_window")
            }
            hasMaterialGeometry = hasMaterialGeometry || staged.materialPolygonCount > 0
        }
        guard !hasMaterialGeometry || categorical.materialPolygonCount > 0 else {
            return .rejected(reason: "categorical_empty_with_non_empty_non_categorical")
        }
        guard let categoricalWindow else {
            return .acceptedAllClear(syncTime: now)
        }
        guard categoricalWindow.issued <= now else {
            return .rejected(reason: "categorical_future_issuance")
        }
        guard categoricalWindow.expires > now else {
            return .rejected(reason: "categorical_expired")
        }
        if categoricalWindow.valid > now {
            guard categoricalWindow.valid < categoricalWindow.expires else {
                return .rejected(reason: "categorical_window_invalid")
            }
            let source = Self.transportSource(in: stagedProducts, for: products)
            guard source == .live || source == .cacheRevalidated304 else {
                return .rejected(reason: "future_validity_unverified_transport")
            }
            return .deferred(categoricalWindow)
        }
        guard hasMaterialGeometry else {
            return .acceptedAllClear(syncTime: now)
        }
        return .accepted(
            anchorIssued: categoricalWindow.issued,
            anchorValid: categoricalWindow.valid,
            anchorExpires: categoricalWindow.expires
        )
    }

    private func validateFireDomain(
        _ staged: StagedSpcMapProduct?,
        now: Date
    ) -> StagedSpcMapDomainValidation {
        guard let staged else {
            return .rejected(reason: "windrh_missing")
        }
        guard case .accepted = staged.status else {
            return .rejected(reason: "windrh_rejected")
        }

        if staged.featureCount == 0 {
            return .acceptedAllClear(syncTime: now)
        }

        guard let window = staged.windowMetadata else {
            return .rejected(reason: "windrh_metadata_invalid")
        }
        return .accepted(
            anchorIssued: window.issued,
            anchorValid: window.valid,
            anchorExpires: window.expires
        )
    }

    private func preflightMetadata(
        for product: GeoJSONProduct,
        decoded: GeoJSONFeatureCollection,
        fireEvaluationTime: Date
    ) async throws -> StagedProductWindowMetadata? {
        if product != .fireRH {
            guard decoded.type == "FeatureCollection", decoded.features.allSatisfy({ feature in
                guard feature.type == "Feature" else { return false }
                let geometry = feature.geometry
                switch geometry.type {
                case "MultiPolygon":
                    return !geometry.coordinates.isEmpty && feature.materialPolygonCount == geometry.coordinates.count
                case "GeometryCollection":
                    return geometry.geometries.isEmpty && geometry.coordinates.isEmpty
                default:
                    return false
                }
            }) else {
                throw StagedProductPreflightError(reason: "\(product.rawValue)_geometry_invalid")
            }
        }

        guard decoded.features.isEmpty == false else {
            return nil
        }

        let featureWindows: [StagedProductWindowMetadata] = try decoded.features.map { feature in
            let properties = feature.properties
            guard
                let issued = properties.ISSUE.asUTCDate(),
                let valid = properties.VALID.asUTCDate(),
                let expires = properties.EXPIRE.asUTCDate()
            else {
                throw StagedProductPreflightError(reason: "\(product.rawValue)_metadata_invalid")
            }
            guard issued <= expires, valid <= expires else {
                throw StagedProductPreflightError(reason: "\(product.rawValue)_window_invalid")
            }
            if product == .fireRH && expires <= fireEvaluationTime {
                throw StagedProductPreflightError(reason: "\(product.rawValue)_expired")
            }
            if product == .fireRH && valid > fireEvaluationTime {
                throw StagedProductPreflightError(reason: "\(product.rawValue)_future_only")
            }
            return StagedProductWindowMetadata(issued: issued, valid: valid, expires: expires)
        }

        guard let anchor = featureWindows.first else {
            return nil
        }
        guard featureWindows.dropFirst().allSatisfy({ $0 == anchor }) else {
            throw StagedProductPreflightError(reason: "\(product.rawValue)_mixed_window")
        }

        try await preflightParseRows(for: product, decoded: decoded)
        return anchor
    }

    private func preflightParseRows(for product: GeoJSONProduct, decoded: GeoJSONFeatureCollection) async throws {
        let data = try JSONEncoder().encode(decoded)
        switch product {
        case .categorical:
            try await stormRiskRepo.validateCategoricalPayload(data)
        case .hail:
            try await severeRiskRepo.validateSeverePayload(data, threat: .hail)
        case .wind:
            try await severeRiskRepo.validateSeverePayload(data, threat: .wind)
        case .tornado:
            try await severeRiskRepo.validateSeverePayload(data, threat: .tornado)
        case .fireRH:
            try await fireRiskRepo.validateFirePayload(data)
        }
    }

    private func logStagedMapBatchProducts(_ stagedProducts: [GeoJSONProduct: StagedSpcMapProduct]) {
        for product in Self.mapProducts {
            guard let staged = stagedProducts[product] else {
                logger.warning("spc_map_product_stage product=\(product.rawValue, privacy: .public) result=missing")
                continue
            }
            switch staged.status {
            case .accepted:
                logger.info(
                    "spc_map_product_stage product=\(product.rawValue, privacy: .public) result=validated reason=none featureCount=\(staged.featureCount, privacy: .public) materialPolygonCount=\(staged.materialPolygonCount, privacy: .public) issue=\(Self.isoTimestamp(staged.issued), privacy: .public) valid=\(Self.isoTimestamp(staged.valid), privacy: .public) expire=\(Self.isoTimestamp(staged.expires), privacy: .public)"
                )
            case .rejected(let reason):
                logger.warning(
                    "spc_map_product_stage product=\(product.rawValue, privacy: .public) result=rejected reason=\(reason, privacy: .public) featureCount=\(staged.featureCount, privacy: .public) materialPolygonCount=\(staged.materialPolygonCount, privacy: .public) issue=\(Self.isoTimestamp(staged.issued), privacy: .public) valid=\(Self.isoTimestamp(staged.valid), privacy: .public) expire=\(Self.isoTimestamp(staged.expires), privacy: .public)"
                )
            }
        }
    }

    private static func isoTimestamp(_ date: Date?) -> String {
        guard let date else { return "none" }
        return date.ISO8601Format()
    }
}

private actor SpcTextTransportTracker {
    private(set) var source: HTTPResponse.Source?

    func record(_ source: HTTPResponse.Source) {
        self.source = source
    }
}

private struct SourceTrackingSpcClient: SpcClient {
    let client: any SpcClient
    let transport: SpcTextTransportTracker

    func fetchCurrentOutlookResponse(for day: SPCForecastDay) async throws -> HTTPResponse {
        let response = try await client.fetchCurrentOutlookResponse(for: day)
        await transport.record(response.source)
        return response
    }

    func fetchRssData(for product: RssProduct) async throws -> Data {
        try await client.fetchRssData(for: product)
    }

    func fetchRssResponse(for product: RssProduct) async throws -> HTTPResponse {
        let response = try await client.fetchRssResponse(for: product)
        await transport.record(response.source)
        return response
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        try await client.fetchGeoJsonData(for: product)
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct) async throws -> HTTPResponse {
        try await client.fetchGeoJsonResponse(for: product)
    }
}

private struct StagedSpcMapProductBatch: Sendable {
    let products: [GeoJSONProduct: StagedSpcMapProduct]
    let validation: StagedSpcMapBatchValidation
    let evaluatedAt: Date
}

private struct StagedSpcMapProduct: Sendable {
    let product: GeoJSONProduct
    let decoded: GeoJSONFeatureCollection
    let featureCount: Int
    let materialPolygonCount: Int
    let issued: Date?
    let valid: Date?
    let expires: Date?
    let data: Data?
    let transportSource: HTTPResponse.Source?
    let status: StagedSpcMapProductValidation
    let windowMetadata: StagedProductWindowMetadata?
}

private enum StagedSpcMapProductValidation: Sendable {
    case accepted
    case rejected(reason: String)
}

private struct StagedSpcMapBatchValidation: Sendable {
    let convective: StagedSpcMapDomainValidation
    let fire: StagedSpcMapDomainValidation
}

private enum StagedSpcMapDomainValidation: Sendable {
    case accepted(anchorIssued: Date, anchorValid: Date, anchorExpires: Date)
    case acceptedAllClear(syncTime: Date)
    case deferred(StagedProductWindowMetadata)
    case rejected(reason: String)
}

private struct StagedProductWindowMetadata: Sendable, Equatable {
    let issued: Date
    let valid: Date
    let expires: Date
}

private struct StagedProductPreflightError: Error {
    let reason: String
}

private struct StagedMapSyncClient: SpcClient {
    let stagedProducts: [GeoJSONProduct: StagedSpcMapProduct]

    func fetchRssData(for product: RssProduct) async throws -> Data {
        throw SpcError.missingRssData
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        guard let staged = stagedProducts[product], let data = staged.data else {
            throw SpcError.missingGeoJsonData
        }
        return data
    }
}
