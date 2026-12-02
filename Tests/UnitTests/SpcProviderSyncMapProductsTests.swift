import Testing
@testable import SkyAware
import SwiftData
import Foundation
import CoreLocation
import Synchronization

private final class FireFixtureBundleLocator {}

struct FireMockClient: SpcClient {
    let fireData: Data

    func fetchRssData(for product: RssProduct) async throws -> Data {
        throw SpcError.missingRssData
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        guard product == .fireRH else {
            throw SpcError.missingGeoJsonData
        }
        return fireData
    }
}

@Suite("SpcProvider.syncMapProducts", .serialized)
struct SpcProviderSyncMapProductsTests {
    @Test("Fire projection recovery bypasses the HTTP cache only for Fire", arguments: [false, true])
    func fireProjectionRecoveryUsesExplicitRevalidation(revalidationFails: Bool) async throws {
        let container = try await makeMapSyncContainer()
        let http = FireRecoveryHTTPClient(body: emptyGeoJSONData(), revalidationFails: revalidationFails)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: SpcHttpClient(http: http))

        let ordinary = await provider.syncMapProductsOutcome()
        try #require(ordinary.fireTransportSource == .localCache)
        let recovery = await provider.revalidateMapProductsForFireProjection()
        #expect(await http.explicitPaths == ["/products/fire_wx/day1fw_windrh.lyr.geojson"])
        #expect(await http.explicitCacheDirectives == ["no-cache"])
        if revalidationFails {
            #expect(recovery.fire == .rejected)
            #expect(recovery.fireSource == nil)
            #expect(recovery.fireTransportSource == nil)
        } else {
            #expect(recovery.fire == .accepted)
            #expect(recovery.fireTransportSource == .live)
            #expect(recovery.fireSource != nil)
            let nextOrdinary = await provider.syncMapProductsOutcome()
            #expect(nextOrdinary.fire == .skipped)
        }
    }

    @Test("convective-only sync leaves Fire transport and feed state untouched")
    func convectiveOnlyMapSyncDoesNotOfferFireAcquisition() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory)
        let http = FireRecoveryHTTPClient(body: emptyGeoJSONData(), revalidationFails: false)
        let provider = makeSpcProviderForMapSyncTests(
            container: container, client: SpcHttpClient(http: http), feedStateStore: feed
        )

        let retained = await provider.syncMapProductsWithoutFire()
        #expect(retained.convective == .accepted && retained.fire == .skipped)
        #expect(await http.ordinaryFireRequests == 0)
        #expect(await http.explicitPaths.isEmpty)
        #expect(try await feed.record(for: "spc.map.fire") == nil)

        let next = await provider.revalidateMapProductsForFireProjection()
        #expect(next.fire == .accepted && next.fireAcceptingRevision != nil)
        #expect(await http.explicitPaths == ["/products/fire_wx/day1fw_windrh.lyr.geojson"])
    }

    @Test("Fire projection recovery revalidates after joining a rejected local-cache attempt")
    func fireProjectionRecoveryJoiningRejectedLocalCache() async throws {
        let gate = OutlookSyncGate()
        let http = FireRecoveryHTTPClient(body: emptyGeoJSONData(), revalidationFails: false, ordinaryFireGate: gate)
        let provider = makeSpcProviderForMapSyncTests(
            container: try await makeMapSyncContainer(), client: SpcHttpClient(http: http)
        )
        let ordinary = Task { await provider.syncMapProductsOutcome() }
        await gate.waitForWaiter()

        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        func recover(on provider: isolated SpcProvider) async -> SpcMapSyncOutcome {
            // Signal from the provider actor immediately before joining its in-flight task.
            arrival.yield(())
            return await provider.revalidateMapProductsForFireProjection()
        }
        let recovery = Task { await recover(on: provider) }
        var iterator = arrivals.makeAsyncIterator()
        _ = await iterator.next()
        arrival.finish()
        await gate.open()

        #expect(await ordinary.value.fire == .rejected)
        #expect(await recovery.value.fire == .accepted)
        #expect(await http.explicitPaths == ["/products/fire_wx/day1fw_windrh.lyr.geojson"])
    }

    @Test("Fire is deferred before VALID, accepts a response crossing VALID, and rejects at EXPIRE")
    @MainActor
    func fireFetchCrossesValidityBoundary() async throws {
        let valid = try #require("202611240100".asUTCDate())
        let expires = try #require("202611241200".asUTCDate())
        let clock = Mutex(valid.addingTimeInterval(-1))
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feedState = FeedStateStore(directoryURL: directory)
        let fire = makeFireData(issue: "202611240055", valid: "202611240100", expire: "202611241200")
        let batch = makeCoherentBatch(categoricalFeatures: [], fireData: fire)
        func provider(gate: OutlookSyncGate? = nil, fireData: Data? = nil) -> SpcProvider {
            var products = batch
            products[.fireRH] = fireData ?? fire
            return makeSpcProviderForMapSyncTests(
                container: container, client: ScriptedMapSyncClient(geoJsonByProduct: products, fireGate: gate),
                feedStateStore: feedState
            )
        }
        let now: @Sendable () -> Date = { clock.withLock { $0 } }
        let early = await provider().syncMapProductsOutcome(now: now)
        #expect(early.convective == .accepted)
        #expect(early.fire == .deferred(until: valid))
        #expect(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)) == nil)
        #expect(try await feedState.record(for: "spc.map.fire")?.lastDeferredUntil == valid)

        let gate = OutlookSyncGate()
        let crossing = provider(gate: gate)
        let task = Task { await crossing.syncMapProductsOutcome(now: now) }
        await gate.waitForWaiter()
        clock.withLock { $0 = valid }
        await gate.open()
        #expect(await task.value.fire == .accepted)
        let marker = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        #expect(marker.acceptedAt == valid)
        #expect(marker.isEffective(at: valid))
        #expect(!marker.isEffective(at: expires))
        #expect(try await feedState.record(for: "spc.map.fire")?.lastDeferredUntil == nil)

        clock.withLock { $0 = expires.addingTimeInterval(-1) }
        let expiryGate = OutlookSyncGate()
        let expiring = provider(gate: expiryGate)
        let expiryTask = Task { await expiring.syncMapProductsOutcome(now: now) }
        await expiryGate.waitForWaiter()
        clock.withLock { $0 = expires }
        await expiryGate.open()
        let expired = await expiryTask.value
        #expect(expired.convective == .accepted)
        #expect(expired.fire == .rejected)
        #expect(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container))?.id == marker.id)

        let next = makeNoAreaData(issue: "202611241200", valid: "202611241200", expire: "202611251200")
        let nextOutcome = await provider(fireData: next).syncMapProductsOutcome(now: now)
        #expect(nextOutcome.fire == .accepted)
        let rolledOver = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        #expect(rolledOver.id != marker.id)
        #expect(rolledOver.valid == expires)
        #expect(rolledOver.isEffective(at: expires))
        #expect(rolledOver.geometryRowIDs.isEmpty)
    }

    @Test("Fire rejects malformed geometry, older sources and unqualified corrections")
    @MainActor
    func fireReplacementPreservesAcceptedEvidence() async throws {
        let now = try #require("202611240200".asUTCDate())
        let fire = makeFireData(issue: "202611240100", valid: "202611240100", expire: "202611241200")
        let corrected = makeFireData(
            issue: "202611240100", valid: "202611240100", expire: "202611241200", squareAt: (-107, 39)
        )
        let older = makeFireData(issue: "202611240055", valid: "202611240100", expire: "202611241200")
        let olderValidity = makeFireData(issue: "202611240105", valid: "202611240055", expire: "202611241200")
        let feature = try #require(JSONDecoder().decode(GeoJSONFeatureCollection.self, from: corrected).features.first)
        let invalidMember = GeoJSONGeometry(type: "MultiPolygon", coordinates: feature.geometry.coordinates + [[]])
        let malformed = try JSONEncoder().encode(makeFeatureCollection(features: [
            makeFeature(properties: feature.properties, geometry: invalidMember)
        ]))
        let noArea = makeNoAreaData(label2: "", issue: "202611240145", valid: "202611240145", expire: "202611241200")
        let incompleteEmpty = Data(String(decoding: noArea, as: UTF8.self)
            .replacingOccurrences(of: "\"geometries\":[]", with: "\"geometries\":null").utf8)
        try #require(incompleteEmpty != noArea)
        let container = try await makeMapSyncContainer()
        func sync(_ data: Data, transport: HTTPResponse.Source = .live) async -> SpcMapSyncOutcome {
            await makeSpcProviderForMapSyncTests(
                container: container, client: ScriptedMapSyncClient(
                    geoJsonByProduct: makeCoherentBatch(categoricalFeatures: [], fireData: data),
                    transportSource: transport
                )
            ).syncMapProductsOutcome(now: { now })
        }
        func marker() throws -> SPCAcceptedFire {
            try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
        }

        try #require(await sync(fire).fire == .accepted)
        let original = try marker()
        #expect(await sync(fire, transport: .localCache).fire == .accepted)
        let rejected: [(Data, HTTPResponse.Source)] = [
            (malformed, .live), (incompleteEmpty, .live), (older, .live), (olderValidity, .live), (corrected, .localCache),
            (emptyGeoJSONData(), .cacheFallback), (emptyGeoJSONData(), .localCache)
        ]
        for (data, transport) in rejected {
            let outcome = await sync(data, transport: transport)
            #expect(outcome.fire == .rejected)
            #expect(outcome.convective == (transport == .cacheFallback ? .rejected : .accepted))
            #expect(try marker().id == original.id)
            #expect(try Set(ModelContext(container).fetch(FetchDescriptor<FireRisk>()).map(\.id)) == original.geometryRowIDs)
        }
        try #require(await sync(corrected).fire == .accepted)
        let correction = try marker()
        #expect(correction.id != original.id)
        #expect(correction.source == original.source)
        #expect(correction.geometryRowIDs != original.geometryRowIDs)
        let map = try await FireRiskRepo(modelContainer: container).getLatestMapData(asOf: now)
        #expect(map.map(\.riskLevel) == [8])
        let polygon = try #require(map.first?.polygons.first)
        #expect(polygon.contains(CLLocationCoordinate2D(latitude: 39.5, longitude: -106.5)))
        #expect(!polygon.contains(CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)))

        try #require(await sync(emptyGeoJSONData(), transport: .cacheRevalidated304).fire == .accepted)
        let empty = try marker()
        #expect(empty.transportSource == HTTPResponse.Source.cacheRevalidated304.description)
        #expect(empty.valid == nil && empty.expires == nil)
        #expect(empty.geometryRowIDs.isEmpty)
        #expect(!empty.isEffective(at: now))
        #expect(empty.isEffective(at: now, acceptingRevision: empty.id))
        #expect(await sync(older).fire == .rejected)
        #expect(try marker().id == empty.id)
    }

    @Test("Prior Fire rows and projections migrate and a canceled replacement preserves the accepted pair on disk",
          arguments: [7, 8])
    @MainActor
    func fireRevisionMigrationAndRollback(priorVersion: Int) async throws {
        let now = try #require("202611240200".asUTCDate())
        let fire = makeFireData(issue: "202611240100", valid: "202611240100", expire: "202611241200")
        let clear = makeNoAreaData(label2: "", issue: "202611240145", valid: "202611240145", expire: "202611241200")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("cache.store")
        let fixture = try #require(Bundle(for: FireFixtureBundleLocator.self).url(
            forResource: "SkyAware_Fire_V\(priorVersion)", withExtension: "sqlite"
        ))
        try FileManager.default.copyItem(at: fixture, to: url)
        let legacyFireID = priorVersion == 7
            ? "F4A4122B-052D-466B-8A2E-909C473B826A"
            : "29315D89-7062-466E-A23F-08D460B0B178"
        let legacyProjectionID = priorVersion == 7
            ? "DE9085CD-6D92-4EB6-8ADF-064C3CCF96EF"
            : "FC4B4E8E-A301-4622-98CF-FDD9E83EB460"
        let priorProjection: HomeProjectionRecord
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        func reopen() throws -> ModelContainer {
            try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                               configurations: ModelConfiguration(schema: schema, url: url))
        }
        let acceptedID: UUID
        let acceptedRows: Set<UUID>
        let observation = try fireObservation(39.5, -104.5, observedAt: now - 10)
        let baselineLocation = "h3-r8:\(try #require(observation.h3Cell))"
        let priorSource = SpcMapSourceIdentity.forecast(issued: now - 3_600, valid: now - 3_600, expires: now + 3_600)
        let baselineToken = try #require(RiskComparisonBaselineState(
            baselineSourceKey: priorSource.persistenceToken, observedSourceKey: priorSource.persistenceToken,
            profile: .init(stormRisk: nil, severeRisk: nil, fireRisk: .critical)
        ).persistenceToken)
        do {
            let container = try reopen()
            let context = ModelContext(container)
            let projections = try context.fetch(FetchDescriptor<HomeProjection>())
            try #require(projections.count == 1)
            let projection = projections[0]
            projection.fireRiskComparisonLocationKey = baselineLocation
            projection.fireRiskComparisonSourceKey = baselineToken
            try context.save()
            priorProjection = projection.record
            #expect(priorProjection.id.uuidString == legacyProjectionID)
            #expect(priorProjection.fireRisk == .critical)
            #expect(priorProjection.lastSlowProductsLoadAt == now)
            #expect(try context.fetch(FetchDescriptor<FireRisk>()).map(\.id.uuidString) == [legacyFireID])
            #expect(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context) == nil)
            let map = try await FireRiskRepo(modelContainer: container).getLatestMapData(asOf: now)
            #expect(map.map(\.riskLevel) == [8])
            #expect(map.first?.polygons.first?.contains(.init(latitude: 39.5, longitude: -104.5)) == true)
            #expect(try await FireRiskRepo(modelContainer: container).assess(observation, at: now) == nil)

            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            _ = try await repo.commitAcceptedFireBatch(data: fire, transport: .live, now: { now })
            let marker = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
            acceptedID = marker.id
            acceptedRows = marker.geometryRowIDs
            try #require(acceptedRows.count == 1)
            await #expect(throws: CancellationError.self) {
                try await repo.commitAcceptedFireBatch(
                    data: clear, transport: .live, now: { now }, failureInjection: .afterFireMutation
                )
            }
        }
        do {
            let container = try reopen()
            let context = ModelContext(container)
            let marker = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context))
            #expect(marker.id == acceptedID)
            #expect(marker.geometryRowIDs == acceptedRows)
            #expect(try Set(context.fetch(FetchDescriptor<FireRisk>()).map(\.id)) == acceptedRows)
            #expect(try await FireRiskRepo(modelContainer: container).getLatestMapData(asOf: now).map(\.riskLevel) == [8])
            _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
                data: clear, transport: .cacheRevalidated304, now: { now }
            )
        }
        do {
            let container = try reopen()
            let context = ModelContext(container)
            let empty = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context))
            #expect(empty.id != acceptedID)
            #expect(empty.isEffective(at: now))
            #expect(empty.source == .acceptedAllClear(at: now))
            #expect(empty.transportSource == HTTPResponse.Source.cacheRevalidated304.description)
            #expect(empty.geometryRowIDs.isEmpty)
            #expect(try context.fetchCount(FetchDescriptor<FireRisk>()) == 0)
            let repo = FireRiskRepo(modelContainer: container)
            let coverage = FirePointAssessment.Coverage(revision: empty.id, point: .init(observation.coordinates))
            #expect(try await repo.assess(observation, at: now)?.result == .noMatchUnknownCoverage)
            #expect(try await repo.assess(observation, at: now + 1, coverage: coverage)?.result == .risk(.clear))
            let wrongPoint = FirePointAssessment.Coverage(revision: empty.id, point: .init(latitude: 0, longitude: 0))
            #expect(try await repo.assess(observation, at: now, coverage: wrongPoint)?.result == .noMatchUnknownCoverage)
            #expect(try await repo.assess(observation, at: try #require(empty.expires), coverage: coverage) == nil)
            let persisted = try ModelContext(container).fetch(FetchDescriptor<HomeProjection>())
            #expect(persisted.map(\.record) == [priorProjection])
            #expect(persisted.first?.fireRiskComparisonLocationKey == baselineLocation)
            #expect(persisted.first?.fireRiskComparisonSourceKey == baselineToken)
            _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
                data: emptyGeoJSONData(), transport: .live, now: { now }
            )
        }
        let context = try ModelContext(reopen())
        let undated = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context))
        #expect(undated.issued == nil && undated.valid == nil && undated.expires == nil)
        #expect(undated.latestDatedIssue == "202611240145".asUTCDate())
        #expect(!undated.isEffective(at: now))
        #expect(undated.isEffective(at: now, acceptingRevision: undated.id))
        let reader = FireRiskRepo(modelContainer: context.container)
        let coverage = FirePointAssessment.Coverage(revision: undated.id, point: .init(observation.coordinates))
        #expect(try await reader.assess(observation, at: now, coverage: coverage) == nil)
        #expect(try await reader.assess(observation, at: now, acceptingRevision: UUID(), coverage: coverage) == nil)
        let current = try #require(try await reader.assess(
            observation, at: now, acceptingRevision: undated.id, coverage: coverage
        ))
        #expect(current.result == .risk(.clear) && current.validFrom == nil && current.expires == nil)
        #expect(try context.fetchCount(FetchDescriptor<FireRisk>()) == 0)
    }

    @Test("Fire assessment uses the accepted point and strongest retained geometry after reopening")
    @MainActor
    func firePointAssessmentAfterReopening() async throws {
        let valid = try #require("202611240100".asUTCDate())
        let expires = try #require("202611241200".asUTCDate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fire.store")
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        func reopen() throws -> ModelContainer {
            try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                               configurations: ModelConfiguration(schema: schema, url: url))
        }
        let stateStore = FeedStateStore(directoryURL: directory)
        let feedID = "spc.map.fire"
        let acceptance = try await stateStore.update(.init(
            feedID: feedID, attemptedAt: valid, networkSucceededAt: valid, canonicalAcceptedAt: valid, validAt: valid
        ))
        let revisionID: UUID
        do {
            let container = try reopen()
            let exterior: [[Double]] = [[-105, 39], [-104, 39], [-104, 40], [-105, 40], [-105, 39]]
            let hole: [[Double]] = [[-104.7, 39.6], [-104.6, 39.6], [-104.6, 39.7], [-104.7, 39.7], [-104.7, 39.6]]
            let features = [(5, [exterior]), (8, [exterior, hole])].map { level, rings in
                makeFeature(
                    properties: makeProperties(
                        label: "Fire", label2: "Fire", issue: "202611240055",
                        valid: "202611240100", expire: "202611241200", dn: level
                    ),
                    geometry: GeoJSONGeometry(type: "MultiPolygon", coordinates: [rings])
                )
            }
            let data = try JSONEncoder().encode(makeFeatureCollection(features: features))
            _ = try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedFireBatch(
                data: data, transport: .live, now: { valid }
            )
            let marker = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: ModelContext(container)))
            revisionID = marker.id
        }

        // Assessment receives the reopened container alone and has no acquisition client.
        let container = try reopen()
        let repo = FireRiskRepo(modelContainer: container)
        let inside = try fireObservation(39.5, -104.00001, observedAt: valid - 5)
        let outside = try fireObservation(39.5, -103.99999, observedAt: valid - 4)
        let otherCell = try fireObservation(39.5, -104.5, observedAt: valid - 3)
        let grid = GridPointSnapshot(
            nwsId: "BOU/10,20", latitude: 39.5, longitude: -104, gridId: "BOU", gridX: 10, gridY: 20,
            forecastURL: nil, forecastHourlyURL: nil, forecastGridDataURL: nil, observationStationsURL: nil,
            city: nil, state: "CO", timeZoneId: nil, radarStationId: nil, forecastZone: "COZ038",
            countyCode: "COC005", fireZone: "COZ214", countyLabel: nil, fireZoneLabel: nil
        )
        func projectionKey(_ observation: LocationSnapshot) throws -> String {
            HomeProjection.projectionKey(for: .init(
                snapshot: observation, h3Cell: try #require(observation.h3Cell), grid: grid
            ))
        }
        try #require(inside.h3Cell == outside.h3Cell)
        let insideKey = try projectionKey(inside)
        let outsideKey = try projectionKey(outside)
        try #require(insideKey == outsideKey)
        try #require(inside.h3Cell != otherCell.h3Cell)

        let result = try #require(try await repo.assess(inside, at: valid))
        #expect(result.result == .risk(.critical))
        #expect(result.observation == inside)
        #expect(result.revision == revisionID)
        #expect(result.issued == "202611240055".asUTCDate())
        #expect(result.validFrom == valid && result.expires == expires)
        #expect(result.acceptedAt == valid && result.evaluatedAt == valid)
        #expect(try await repo.assess(outside, at: valid)?.result == .noMatchUnknownCoverage)
        let coverage = FirePointAssessment.Coverage(revision: revisionID, point: .init(outside.coordinates))
        #expect(try await repo.assess(outside, at: valid, coverage: coverage)?.result == .risk(.clear))
        let moved = try #require(try await repo.assess(otherCell, at: valid))
        #expect(moved.result == result.result && moved.observation == otherCell)

        let edge = try fireObservation(39.5, -104, observedAt: valid - 2)
        let holeEdge = try fireObservation(39.65, -104.7, observedAt: valid - 2)
        let holeInterior = try fireObservation(39.65, -104.65, observedAt: valid - 2)
        #expect(try await repo.assess(edge, at: valid)?.result == .risk(.critical))
        #expect(try await repo.assess(holeEdge, at: valid)?.result == .risk(.elevated))
        #expect(try await repo.assess(holeInterior, at: valid)?.result == .risk(.elevated))
        #expect(try await repo.assess(inside, at: valid - 1) == nil)
        #expect(try await repo.assess(inside, at: expires - 1)?.result == .risk(.critical))
        #expect(try await repo.assess(inside, at: expires) == nil)
        #expect(try await stateStore.record(for: feedID) == acceptance)

        let context = ModelContext(container)
        let marker = try #require(try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context))
        #expect(marker.id == revisionID && marker.acceptedAt == valid)
        let rows = try context.fetch(FetchDescriptor<FireRisk>())
        let critical = try #require(rows.first { $0.riskLevel == 8 })
        critical.polygons = []
        try context.save()
        #expect(try await repo.assess(inside, at: valid) == nil)
        context.delete(critical)
        try context.save()
        #expect(try await repo.assess(outside, at: valid, coverage: coverage) == nil)
    }

    private func fireObservation(_ latitude: Double, _ longitude: Double, observedAt: Date) throws -> LocationSnapshot {
        let point = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return LocationSnapshot(coordinates: point, timestamp: observedAt, accuracy: 20,
                                h3Cell: try SwiftyH3Hasher().h3Cell(for: point))
    }

    enum InvalidDay1OrderingCandidate: Sendable {
        case olderIssuance
        case olderValidityStart
        case datedAllClear
        case futureIssuance
    }

    @Test("Day 1 rejects out-of-order sources without advancing acceptance",
          arguments: [InvalidDay1OrderingCandidate.olderIssuance, .olderValidityStart, .datedAllClear, .futureIssuance])
    @MainActor
    func day1SourceOrderingPreservesAcceptedRevision(_ candidate: InvalidDay1OrderingCandidate) async throws {
        let now = Date()
        let newer = spcTimestamp(now.addingTimeInterval(-3600))
        let older = spcTimestamp(now.addingTimeInterval(-7200))
        let expires = spcTimestamp(now.addingTimeInterval(3600))
        let point = CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feedState = FeedStateStore(directoryURL: directory)
        func sync(categorical: Data, tornado: Data) async -> SpcMapSyncOutcome {
            let provider = makeSpcProviderForMapSyncTests(
                container: container,
                client: ScriptedMapSyncClient(geoJsonByProduct: [
                    .categorical: categorical, .tornado: tornado, .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(), .fireRH: emptyGeoJSONData()
                ]),
                feedStateStore: feedState
            )
            return await provider.syncMapProductsOutcome()
        }
        func currentRisk() throws -> SPCDay1LocalRisk? {
            try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
                in: ModelContext(container), for: point, at: .now, newlyAcceptedSource: nil
            )
        }
        let accepted = await sync(
            categorical: makeCategoricalData(label: "ENH", label2: "Enhanced Risk", dn: 4,
                                             issue: newer, valid: newer, expire: expires),
            tornado: makeTornadoData(issue: newer, valid: newer, expire: expires)
        )
        try #require(accepted.convective == .accepted)
        let before = try #require(try currentRisk())
        try #require(before.storm == .enhanced)
        try #require(before.severe == .tornado(probability: 0.02))
        let beforeFeed = try #require(await feedState.record(for: "spc.map.convective"))
        try #require(beforeFeed.lastCanonicalAcceptanceAt != nil)
        let initialContext = ModelContext(container)
        let stormIDs = try initialContext.fetch(FetchDescriptor<StormRisk>()).map(\.id)
        let severeIDs = try initialContext.fetch(FetchDescriptor<SevereRisk>()).map(\.id)

        let issue: String
        let valid: String
        switch candidate {
        case .olderIssuance: (issue, valid) = (older, newer)
        case .olderValidityStart: (issue, valid) = (newer, older)
        case .datedAllClear: (issue, valid) = (older, older)
        case .futureIssuance: (issue, valid) = (spcTimestamp(now.addingTimeInterval(1800)), newer)
        }
        let outcome = await sync(
            categorical: candidate == .datedAllClear
                ? makeNoAreaData(issue: issue, valid: valid, expire: expires)
                : makeCategoricalData(issue: issue, valid: valid, expire: expires),
            tornado: candidate == .datedAllClear
                ? emptyGeoJSONData() : makeTornadoData(issue: issue, valid: valid, expire: expires)
        )
        #expect(outcome.convective == .rejected)
        #expect(outcome.convectiveSource == nil)
        #expect(outcome.fire == .accepted)
        // Equality includes the revision UUID, acceptance timestamp and both local risk values.
        #expect(try currentRisk() == before)
        let finalContext = ModelContext(container)
        #expect(try finalContext.fetch(FetchDescriptor<StormRisk>()).map(\.id) == stormIDs)
        #expect(try finalContext.fetch(FetchDescriptor<SevereRisk>()).map(\.id) == severeIDs)
        let afterFeed = try #require(await feedState.record(for: "spc.map.convective"))
        #expect(afterFeed.lastFailure == .rejected)
        #expect(afterFeed.generation == beforeFeed.generation)
        #expect(afterFeed.lastCanonicalAcceptanceAt == beforeFeed.lastCanonicalAcceptanceAt)

        if candidate == .futureIssuance {
            let next = spcTimestamp(now.addingTimeInterval(-1800))
            let recovered = await sync(
                categorical: makeCategoricalData(issue: next, valid: next, expire: expires),
                tornado: makeTornadoData(issue: next, valid: next, expire: expires)
            )
            #expect(recovered.convective == .accepted)
            #expect(try currentRisk()?.source == recovered.convectiveSource)
            #expect(try currentRisk()?.storm == .marginal)
        }
    }

    @Test("Day 1 proof survives V6 migration, rollback and reopen with its exact effective window")
    @MainActor
    func day1RevisionMigrationAndReopen() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let valid = now.addingTimeInterval(-3600)
        let expires = now.addingTimeInterval(3600)
        let point = CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("cache.store")
        let legacySchema = Schema(versionedSchema: SkyAwarePersistenceSchemaV6.self)
        do {
            let container = try ModelContainer(
                for: legacySchema, configurations: ModelConfiguration(schema: legacySchema, url: url)
            )
            try await StormRiskRepo(modelContainer: container).refreshStormRisk(using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    issue: spcTimestamp(valid), valid: spcTimestamp(valid), expire: spcTimestamp(expires)
                )
            ))
        }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        func reopen() throws -> ModelContainer {
            try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                               configurations: ModelConfiguration(schema: schema, url: url))
        }
        func risk(in container: ModelContainer, asOf date: Date) throws -> SPCDay1LocalRisk? {
            try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
                in: ModelContext(container), for: point, at: date, newlyAcceptedSource: nil
            )
        }

        let candidate = ScriptedMapSyncClient(geoJsonByProduct: [
            .categorical: makeCategoricalData(
                issue: spcTimestamp(valid), valid: spcTimestamp(valid), expire: spcTimestamp(expires)
            ),
            .tornado: makeTornadoData(
                issue: spcTimestamp(valid), valid: spcTimestamp(valid), expire: spcTimestamp(expires)
            ),
            .hail: emptyGeoJSONData(),
            .wind: emptyGeoJSONData()
        ])
        let first: SPCDay1LocalRisk
        do {
            let container = try reopen()
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<StormRisk>()) == 1)
            #expect(try risk(in: container, asOf: now) == nil)
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            try await repo.commitAcceptedConvectiveBatch(
                using: candidate, anchorIssued: valid, anchorValid: valid, anchorExpires: expires, acceptedAt: now
            )
            first = try #require(try risk(in: container, asOf: now))
            #expect(first.storm == .marginal)
            #expect(first.severe == .tornado(probability: 0.02))
            await #expect(throws: CancellationError.self) {
                try await repo.commitAcceptedConvectiveBatch(
                    using: candidate, anchorIssued: valid, anchorValid: valid, anchorExpires: expires,
                    acceptedAt: now.addingTimeInterval(60), failureInjection: .afterHailMutation
                )
            }
        }
        do {
            let container = try reopen()
            #expect(try risk(in: container, asOf: now) == first)
            #expect(try risk(in: container, asOf: valid.addingTimeInterval(-1)) == nil)
            #expect(try risk(in: container, asOf: expires) == nil)
            let context = ModelContext(container)
            context.delete(try #require(context.fetch(FetchDescriptor<SevereRisk>()).first))
            try context.save()
            #expect(try risk(in: container, asOf: now) == nil)
            try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedAllClearConvectiveBatch(
                syncTime: now, window: (valid, valid, expires)
            )
        }
        do {
            let container = try reopen()
            let clear = try #require(try risk(in: container, asOf: now))
            #expect(clear.source == .acceptedAllClear(at: now))
            #expect(clear.storm == .allClear)
            #expect(clear.severe == .allClear)
            #expect(try risk(in: container, asOf: expires) == nil)
            try await SpcMapBatchPersistenceRepo(modelContainer: container).commitAcceptedAllClearConvectiveBatch(
                syncTime: now
            )
        }
        let container = try reopen()
        #expect(try risk(in: container, asOf: now) == nil)
        let justAccepted = try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
            in: ModelContext(container), for: point, at: now, newlyAcceptedSource: .acceptedAllClear(at: now)
        )
        #expect(justAccepted?.storm == .allClear)
        #expect(justAccepted?.severe == .allClear)
    }

    @Test("Map sync caps concurrent product fanout at three")
    func mapSyncCapsFanoutAtThree() async throws {
        let container = try await makeMapSyncContainer()
        let client = CountingMapSyncClient(delayNanoseconds: 50_000_000)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        await provider.syncMapProducts()

        #expect(await client.geoJsonCallCount() == 5)
        #expect(await client.maxConcurrentGeoJsonCalls() <= 3)
    }

    @Test("Concurrent calls share one in-flight map sync run")
    func concurrentCallsShareOneRun() async throws {
        let container = try await makeMapSyncContainer()
        let client = CountingMapSyncClient(delayNanoseconds: 50_000_000)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await provider.syncMapProducts() }
            group.addTask { await provider.syncMapProducts() }
            await group.waitForAll()
        }

        let calls = await client.geoJsonCallCount()
        #expect(calls == 5)
    }

    @Test("Back-to-back map sync calls avoid duplicate in-flight fanout")
    func backToBackCallsAreThrottled() async throws {
        let container = try await makeMapSyncContainer()
        let client = CountingMapSyncClient()
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        await provider.syncMapProducts()
        await provider.syncMapProducts()

        let calls = await client.geoJsonCallCount()
        #expect(calls == 5 || calls == 10)
    }

    @Test("Partially accepted map product run remains eligible for immediate retry")
    func partiallyAcceptedRunRemainsEligibleForImmediateRetry() async throws {
        let container = try await makeMapSyncContainer()
        let client = CountingMapSyncClient(failingProduct: .hail)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        await provider.syncMapProducts()
        await provider.syncMapProducts()

        let calls = await client.geoJsonCallCount()
        #expect(calls == 10)
    }

    @Test("Convective outlook provider sync maps each response source and failure outcome")
    func outlookSync_reportsTypedOutcomes() async throws {
        let container = try await makeMapSyncContainer()
        let acceptedProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .accepted))
        let revalidatedProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .revalidated))
        let rejectedProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .rejected))
        let failedProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .failed))
        let fallbackProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .fallback))
        let localCacheProvider = makeSpcProviderForMapSyncTests(container: container, client: OutlookSyncClient(mode: .localCache))

        #expect(await acceptedProvider.syncConvectiveOutlooks() == .live)
        #expect(await revalidatedProvider.syncConvectiveOutlooks() == .revalidated)
        #expect(await rejectedProvider.syncConvectiveOutlooks() == .rejected)
        #expect(await failedProvider.syncConvectiveOutlooks() == .failed)
        #expect(await fallbackProvider.syncConvectiveOutlooks() == .errorFallback)
        #expect(await localCacheProvider.syncConvectiveOutlooks() == .localCache)
    }

    @Test("Rejected network-backed text payloads retain transport success without canonical acceptance")
    func rejectedNetworkBackedTextPayloads_recordTransportWithoutAcceptance() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)

        let outlookProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .revalidatedRejected),
            feedStateStore: store
        )

        #expect(await outlookProvider.syncConvectiveOutlooks() == .rejected)

        let record = try #require(await store.record(for: "spc.outlook"))
        #expect(record.lastTransportSource == .revalidated)
        #expect(record.lastNetworkSuccessAt != nil)
        #expect(record.lastCanonicalAcceptanceAt == nil)
        #expect(record.generation == 0)
        #expect(record.lastFailure == .rejected)
    }

    @Test("Concurrent convective outlook calls share one in-flight run")
    func concurrentOutlookCallsShareOneRun() async throws {
        let container = try await makeMapSyncContainer()
        let gate = OutlookSyncGate()
        let client = OutlookSyncClient(mode: .accepted, responseGate: gate)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        let first = Task { await provider.syncConvectiveOutlooks() }
        await client.waitForRssResponseStart()
        let second = Task { await provider.syncConvectiveOutlooks() }
        await provider.waitForOutlookSyncWaiterCount(atLeast: 2)
        await gate.open()

        #expect(await client.rssResponseCallCount() == 1)
        #expect(await first.value == .accepted)
        #expect(await second.value == .accepted)
    }

    @Test("Cancelling the final convective outlook owner cancels the shared run")
    func cancellingFinalOutlookOwner_cancelsSharedRun() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let gate = OutlookSyncGate()
        let client = OutlookSyncClient(
            mode: .accepted,
            responseGate: gate,
            ignoresCancellationAfterGate: true
        )
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client, feedStateStore: store)

        let task = Task { await provider.syncConvectiveOutlooks() }
        await client.waitForRssResponseStart()
        #expect(try await FeedStateStore(directoryURL: directory).record(for: "spc.outlook")?.lastFailure == .cancelled)
        task.cancel()

        #expect(await task.value == .cancelled)
        await gate.open()
        await client.waitForRssResponseCompletion()
        #expect(await client.rssResponseCallCount() == 1)
        #expect(try await FeedStateStore(directoryURL: directory).record(for: "spc.outlook")?.lastFailure == .cancelled)
        let outlooks = try await ConvectiveOutlookRepo(modelContainer: container).fetchConvectiveOutlooks()
        #expect(outlooks.isEmpty)
        #expect(await provider.latestConvective == nil)
    }

    @Test("Cancelling one convective outlook joiner preserves the remaining owner")
    func cancellingOneOutlookJoiner_preservesRemainingOwner() async throws {
        let container = try await makeMapSyncContainer()
        let gate = OutlookSyncGate()
        let client = OutlookSyncClient(mode: .accepted, responseGate: gate)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        let first = Task { await provider.syncConvectiveOutlooks() }
        await client.waitForRssResponseStart()
        let second = Task { await provider.syncConvectiveOutlooks() }
        await provider.waitForOutlookSyncWaiterCount(atLeast: 2)
        first.cancel()

        #expect(await first.value == .cancelled)
        await gate.open()
        #expect(await second.value == .accepted)
        #expect(await client.rssResponseCallCount() == 1)
    }

    @Test("A fresh convective outlook request waits for a cancelled run to terminate")
    func freshOutlookRequest_afterFinalOwnerCancellation_startsNewRun() async throws {
        let container = try await makeMapSyncContainer()
        let gate = OutlookSyncGate()
        let client = OutlookSyncClient(mode: .accepted, responseGate: gate)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        let cancelledOwner = Task { await provider.syncConvectiveOutlooks() }
        await client.waitForRssResponseStart()
        cancelledOwner.cancel()
        #expect(await cancelledOwner.value == .cancelled)

        let freshOwner = Task { await provider.syncConvectiveOutlooks() }
        await provider.waitForPendingOutlookSyncWaiterCount(atLeast: 1)
        #expect(await client.rssResponseCallCount() == 1)

        await gate.open()
        #expect(await freshOwner.value == .accepted)
        #expect(await client.rssResponseCallCount() == 2)
        #expect(await client.maxConcurrentRssResponseCalls() == 1)
    }

    @Test("A promoted outlook sync retains the fresh request's HTTP execution mode")
    func freshOutlookRequest_afterCancellation_usesFreshExecutionMode() async throws {
        let container = try await makeMapSyncContainer()
        let gate = OutlookSyncGate()
        let client = OutlookSyncClient(mode: .accepted, responseGate: gate)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client)

        let cancelledOwner = Task {
            await HTTPExecutionMode.$current.withValue(.background) {
                await provider.syncConvectiveOutlooks()
            }
        }
        await client.waitForRssResponseStart()
        cancelledOwner.cancel()
        #expect(await cancelledOwner.value == .cancelled)

        let freshOwner = Task {
            await HTTPExecutionMode.$current.withValue(.foreground) {
                await provider.syncConvectiveOutlooks()
            }
        }
        await provider.waitForPendingOutlookSyncWaiterCount(atLeast: 1)
        await gate.open()

        #expect(await freshOwner.value == .accepted)
        #expect(await client.executionModes() == [.background, .foreground])
    }

    @Test("Cancelling the final owner after commit preserves the accepted result")
    func cancellingFinalOutlookOwner_afterCommit_preservesAcceptedResult() async throws {
        let container = try await makeMapSyncContainer()
        let publicationGate = OutlookSyncGate()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .accepted),
            beforeOutlookPublication: { await publicationGate.wait() }
        )

        let task = Task { await provider.syncConvectiveOutlooks() }
        await publicationGate.waitForWaiter()
        task.cancel()
        await publicationGate.open()

        #expect(await task.value == .accepted)
        #expect(await provider.latestConvective != nil)
    }

    @Test("Joining an outlook after acceptance preserves its durable state")
    func joiningOutlookAfterAcceptance_preservesFeedState() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let publicationGate = OutlookSyncGate()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .accepted),
            feedStateStore: store,
            beforeOutlookPublication: { await publicationGate.wait() }
        )

        let first = Task { await provider.syncConvectiveOutlooks() }
        await publicationGate.waitForWaiter()
        let second = Task { await provider.syncConvectiveOutlooks() }
        await provider.waitForOutlookSyncWaiterCount(atLeast: 2)
        await publicationGate.open()

        #expect(await first.value == .live)
        #expect(await second.value == .live)
        let record = try #require(await FeedStateStore(directoryURL: directory).record(for: "spc.outlook"))
        #expect(record.lastFailure == nil)
        #expect(record.lastTransportSource == .live)
        #expect(record.generation == 1)
    }

    @Test("Cancelling the final owner before commit preserves outlook rows")
    func cancellingFinalOutlookOwner_beforeCommit_preservesOutlooks() async throws {
        let container = try await makeMapSyncContainer()
        let commitGate = OutlookSyncGate()
        let repo = ConvectiveOutlookRepo(modelContainer: container)
        try await repo.refreshConvectiveOutlooks(
            using: OutlookSyncClient(mode: .accepted, description: "Accepted outlook")
        )
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .accepted),
            beforeOutlookCommit: { await commitGate.wait() }
        )

        let task = Task { await provider.syncConvectiveOutlooks() }
        await commitGate.waitForWaiter()
        task.cancel()
        #expect(await task.value == .cancelled)
        await commitGate.open()
        await Task.yield()

        let current = try #require(await repo.current())
        #expect(current.fullText == "Accepted outlook")
        #expect(await provider.latestConvective == nil)
    }

    @Test("Fallback outlook responses preserve accepted rows and do not publish")
    func fallbackOutlookSync_preservesAcceptedRows() async throws {
        let container = try await makeMapSyncContainer()
        let repo = ConvectiveOutlookRepo(modelContainer: container)
        try await repo.refreshConvectiveOutlooks(
            using: OutlookSyncClient(mode: .accepted, description: "Accepted outlook")
        )
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .fallback, description: "Fallback outlook")
        )

        #expect(await provider.syncConvectiveOutlooks() == .fallback)
        let current = try #require(await repo.current())
        #expect(current.fullText == "Accepted outlook")
        #expect(await provider.latestConvective == nil)
    }

    @Test("Local-cache and failed outlook syncs preserve accepted rows")
    func localCacheAndFailedOutlookSyncs_preserveAcceptedRows() async throws {
        for mode in [OutlookSyncClient.Mode.localCache, .failed] {
            let container = try await makeMapSyncContainer()
            let repo = ConvectiveOutlookRepo(modelContainer: container)
            try await repo.refreshConvectiveOutlooks(
                using: OutlookSyncClient(mode: .accepted, description: "Accepted outlook")
            )
            let provider = makeSpcProviderForMapSyncTests(
                container: container,
                client: OutlookSyncClient(mode: mode, description: "Non-authoritative outlook")
            )

            let expected: SpcOutlookSyncOutcome = mode == .localCache ? .localCache : .failed
            #expect(await provider.syncConvectiveOutlooks() == expected)
            let current = try #require(await repo.current())
            #expect(current.fullText == "Accepted outlook")
            #expect(await provider.latestConvective == nil)
        }
    }

    @Test("Publication lookup failure preserves the accepted sync outcome")
    func publicationLookupFailure_preservesAcceptedOutcome() async throws {
        enum PublicationError: Error { case unavailable }

        let container = try await makeMapSyncContainer()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: OutlookSyncClient(mode: .accepted),
            outlookPublicationDateProvider: { throw PublicationError.unavailable }
        )

        #expect(await provider.syncConvectiveOutlooks() == .accepted)
        let current = try await ConvectiveOutlookRepo(modelContainer: container).current()
        #expect(current != nil)
        #expect(await provider.latestConvective == nil)
    }

    @Test("All-empty valid map batch is accepted and clears active persisted risks")
    func allEmptyBatchAcceptedAndClearsActivePersistedRisks() async throws {
        let container = try await makeMapSyncContainer()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: makeCoherentBatch(categoricalFeatures: []))
        )

        let stormRepo = StormRiskRepo(modelContainer: container)
        let severeRepo = SevereRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))
        try await severeRepo.refreshTornadoRisk(using: MockClient(mode: .success(makeTornadoData())))
        try await fireRepo.refreshFireRisk(using: FireMockClient(fireData: makeFireData()))

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .accepted)
        #expect(outcome.convectiveSource != nil)
        #expect(outcome.fireSource != nil)

        let activeStorm = try await stormRepo.active(
            asOf: Date(),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let activeTornado = try await severeRepo.active(
            asOf: Date(),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let activeFire = try await fireRepo.active(
            asOf: Date(),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(activeStorm == .allClear)
        #expect(activeTornado == .allClear)
        #expect(activeFire == .clear)
    }

    @Test("Transport-fallback all-clear batch preserves active persisted risks")
    func fallbackAllClearBatchPreservesActivePersistedRisks() async throws {
        let container = try await makeMapSyncContainer()
        let stormRepo = StormRiskRepo(modelContainer: container)
        let severeRepo = SevereRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))
        try await severeRepo.refreshTornadoRisk(using: MockClient(mode: .success(makeTornadoData())))
        try await fireRepo.refreshFireRisk(using: FireMockClient(fireData: makeFireData()))

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(categoricalFeatures: []),
                transportSource: .cacheFallback
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .rejected)
        #expect(outcome.fire == .rejected)

        let coordinate = CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        #expect(try await stormRepo.active(asOf: Date(), for: coordinate) != .allClear)
        #expect(try await severeRepo.active(asOf: Date(), for: coordinate) != .allClear)
        #expect(try await fireRepo.active(asOf: Date(), for: coordinate) != .clear)
    }

    @Test("Map sync records domain transport only after accepted repository saves")
    func mapSync_recordsAcceptedDomainTransportAfterRepositorySave() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let batch = makeCoherentBatch(categoricalFeatures: [], fireData: makeFireData())

        let acceptedProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .live),
            feedStateStore: store
        )
        let acceptedOutcome = await acceptedProvider.syncMapProductsOutcome()
        #expect(acceptedOutcome.isFullyAccepted)
        #expect(acceptedOutcome.convectiveTransportSource == .live)
        #expect(acceptedOutcome.fireTransportSource == .live)

        #expect(await acceptedProvider.syncMapProductsOutcome() == .skipped)

        for feedID in ["spc.map.convective", "spc.map.fire"] {
            let record = try #require(await store.record(for: feedID))
            #expect(record.lastTransportSource == .live)
            #expect(record.lastFailure == nil)
            #expect(record.lastNetworkSuccessAt != nil)
            #expect(record.lastCanonicalAcceptanceAt != nil)
            #expect(record.generation == 1)
        }
        let revalidatedProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .cacheRevalidated304),
            feedStateStore: store
        )
        let revalidatedOutcome = await revalidatedProvider.syncMapProductsOutcome()
        #expect(revalidatedOutcome.isFullyAccepted)
        #expect(revalidatedOutcome.convectiveTransportSource == .revalidated)
        #expect(revalidatedOutcome.fireTransportSource == .revalidated)

        for feedID in ["spc.map.convective", "spc.map.fire"] {
            let record = try #require(await store.record(for: feedID))
            #expect(record.lastTransportSource == .revalidated)
            #expect(record.generation == 2)
        }
        let acceptedConvectiveRecord = try #require(await store.record(for: "spc.map.convective"))
        let acceptedFireRecord = try #require(await store.record(for: "spc.map.fire"))

        let localCacheProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .localCache),
            feedStateStore: store
        )
        let localCacheOutcome = await localCacheProvider.syncMapProductsOutcome()
        #expect(localCacheOutcome.isFullyAccepted)
        #expect(localCacheOutcome.convectiveTransportSource == .localCache)
        #expect(localCacheOutcome.fireTransportSource == .localCache)

        for feedID in ["spc.map.convective", "spc.map.fire"] {
            let record = try #require(await store.record(for: feedID))
            let acceptedRecord = feedID == "spc.map.convective" ? acceptedConvectiveRecord : acceptedFireRecord
            #expect(record.lastTransportSource == .localCache)
            #expect(record.lastNetworkSuccessAt == acceptedRecord.lastNetworkSuccessAt)
            #expect(record.lastCanonicalAcceptanceAt == acceptedRecord.lastCanonicalAcceptanceAt)
            #expect(record.generation == 2)
            #expect(record.lastFailure == nil)
        }

        let fallbackProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .cacheFallback),
            feedStateStore: store
        )
        let fallbackOutcome = await fallbackProvider.syncMapProductsOutcome()
        #expect(fallbackOutcome.convective == .rejected)
        #expect(fallbackOutcome.fire == .rejected)
        #expect(fallbackOutcome.convectiveTransportSource == .errorFallback)
        #expect(fallbackOutcome.fireTransportSource == .errorFallback)

        for feedID in ["spc.map.convective", "spc.map.fire"] {
            let record = try #require(await store.record(for: feedID))
            let acceptedRecord = feedID == "spc.map.convective" ? acceptedConvectiveRecord : acceptedFireRecord
            #expect(record.lastTransportSource == .errorFallback)
            #expect(record.lastNetworkSuccessAt == acceptedRecord.lastNetworkSuccessAt)
            #expect(record.lastCanonicalAcceptanceAt == acceptedRecord.lastCanonicalAcceptanceAt)
            #expect(record.generation == 2)
            #expect(record.lastFailure == .transport)
        }
    }

    @Test("Failed convective persistence retains its prior canonical feed state")
    func mapSync_failedConvectivePersistenceDoesNotAdvanceGeneration() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let batch = makeCoherentBatch(categoricalFeatures: [])

        let acceptedProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .live),
            feedStateStore: store
        )
        #expect(await acceptedProvider.syncMapProductsOutcome().convective == .accepted)

        let failingProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: batch, transportSource: .cacheRevalidated304),
            persistenceFailureInjection: .afterCategoricalMutation,
            feedStateStore: store
        )
        #expect(await failingProvider.syncMapProductsOutcome().convective == .failed)

        let record = try #require(await store.record(for: "spc.map.convective"))
        #expect(record.lastTransportSource == .revalidated)
        #expect(record.lastNetworkSuccessAt != nil)
        #expect(record.lastCanonicalAcceptanceAt != nil)
        #expect(record.generation == 1)
        #expect(record.lastFailure == .persistence)
    }

    @Test("Rejected convective transport preserves its canonical state independently from accepted fire")
    func mapSync_rejectedConvectiveRecordsTransportIndependently() async throws {
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)

        let acceptedProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: makeCoherentBatch(categoricalFeatures: [])),
            feedStateStore: store
        )
        #expect(await acceptedProvider.syncMapProductsOutcome().isFullyAccepted)
        let acceptedConvectiveRecord = try #require(await store.record(for: "spc.map.convective"))

        let rejectedConvectiveProvider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: Data("not-geojson".utf8),
                    .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: emptyGeoJSONData()
                ],
                transportSource: .cacheRevalidated304
            ),
            feedStateStore: store
        )
        let outcome = await rejectedConvectiveProvider.syncMapProductsOutcome()
        #expect(outcome.convective == .rejected)
        #expect(outcome.fire == .accepted)
        #expect(outcome.convectiveTransportSource == .revalidated)
        #expect(outcome.fireTransportSource == .revalidated)

        let convectiveRecord = try #require(await store.record(for: "spc.map.convective"))
        #expect(convectiveRecord.lastTransportSource == .revalidated)
        #expect(convectiveRecord.lastNetworkSuccessAt != nil)
        #expect(convectiveRecord.lastCanonicalAcceptanceAt == acceptedConvectiveRecord.lastCanonicalAcceptanceAt)
        #expect(convectiveRecord.generation == acceptedConvectiveRecord.generation)
        #expect(convectiveRecord.lastFailure == .rejected)

        let fireRecord = try #require(await store.record(for: "spc.map.fire"))
        #expect(fireRecord.lastTransportSource == .revalidated)
        #expect(fireRecord.lastCanonicalAcceptanceAt != nil)
        #expect(fireRecord.generation == 2)
        #expect(fireRecord.lastFailure == nil)
    }

    @Test("No-area categorical GeometryCollection is treated as all-clear and clears active convective risks")
    func noAreaCategoricalGeometryCollectionClearsActiveConvectiveRisks() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let issue = spcTimestamp(now.addingTimeInterval(-3600))
        let valid = spcTimestamp(now.addingTimeInterval(-3600))
        let expire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeNoAreaData(
                        label: "No Areas",
                        label2: "No Areas",
                        dn: 0,
                        issue: issue,
                        valid: valid,
                        expire: expire
                    ),
                    .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: emptyGeoJSONData()
                ]
            )
        )

        let stormRepo = StormRiskRepo(modelContainer: container)
        let severeRepo = SevereRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))
        try await severeRepo.refreshTornadoRisk(using: MockClient(mode: .success(makeTornadoData())))

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .accepted)
        #expect(outcome.convectiveSource != nil)
        #expect(outcome.fireSource != nil)

        let activeStorm = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let activeTornado = try await severeRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(activeStorm == .allClear)
        #expect(activeTornado == .allClear)
    }

    @Test("Future-only categorical candidate does not replace active projection window")
    func futureOnlyCategoricalDoesNotReplaceActiveProjectionWindow() async throws {
        let container = try await makeMapSyncContainer()
        let futureCategoricalData = makeCategoricalData(issue: "209905011200", valid: "209905011200", expire: "209905012000")
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder()
                        .decode(GeoJSONFeatureCollection.self, from: futureCategoricalData).features
                )
            )
        )

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))

        await provider.syncMapProducts()

        let active = try await stormRepo.active(
            asOf: Date(),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("Upcoming Day 1 preserves the effective revision and retries at or after VALID",
          arguments: [0.0, 1.0])
    @MainActor
    func upcomingDay1DefersUntilApplicable(_ retryOffset: TimeInterval) async throws {
        let valid = try #require("202611240100".asUTCDate())
        let issued = try #require("202611240055".asUTCDate())
        let expires = try #require("202611241200".asUTCDate())
        let before = valid.addingTimeInterval(-68)
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory, nowProvider: { valid.addingTimeInterval(1) })
        let prior = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: [
                .categorical: makeCategoricalData(issue: "202611232000", valid: "202611232000", expire: "202611240100"),
                .hail: emptyGeoJSONData(), .wind: emptyGeoJSONData(), .tornado: emptyGeoJSONData(),
                .fireRH: emptyGeoJSONData()
            ]),
            feedStateStore: feed
        )
        let priorTime = before.addingTimeInterval(-120)
        let accepted = await prior.syncMapProductsOutcome(now: { priorTime })
        try #require(accepted.isFullyAccepted)
        let feedBefore = try #require(await feed.record(for: "spc.map.convective"))
        func risk(at time: Date) throws -> SPCDay1LocalRisk? {
            try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
                in: ModelContext(container),
                for: .init(latitude: 39.5, longitude: -104.5),
                at: time,
                newlyAcceptedSource: nil
            )
        }
        let priorRisk = try #require(try risk(at: before))
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: upcomingDay1Batch(), transportSource: .cacheRevalidated304),
            feedStateStore: feed
        )
        for time in [before, valid.addingTimeInterval(-1)] {
            let deferred = await provider.syncMapProductsOutcome(now: { time })
            #expect(deferred.convective == .deferred(until: valid))
            #expect(deferred.convectiveSource == nil)
            #expect(deferred.fire == .accepted)
            #expect(try risk(at: time) == priorRisk)
        }
        #expect(try risk(at: valid) == nil)
        let pending = try #require(await feed.record(for: "spc.map.convective"))
        #expect(pending.lastDeferredUntil == valid)
        #expect(pending.lastFailure == nil)
        #expect(pending.lastTransportSource == .revalidated)
        #expect(pending.lastNetworkSuccessAt == valid.addingTimeInterval(-1))
        #expect(pending.lastCanonicalAcceptanceAt == feedBefore.lastCanonicalAcceptanceAt)
        #expect(pending.lastValidityAt == feedBefore.lastValidityAt)
        #expect(pending.generation == feedBefore.generation)

        let retry = valid.addingTimeInterval(retryOffset)
        let recovered = await provider.syncMapProductsOutcome(now: { retry })
        let source = SpcMapSourceIdentity.forecast(issued: issued, valid: valid, expires: expires)
        #expect(recovered.convective == .accepted)
        #expect(recovered.convectiveSource == source)
        #expect(try risk(at: retry)?.source == source)
        let feedAfter = try #require(await feed.record(for: "spc.map.convective"))
        #expect(feedAfter.lastDeferredUntil == nil)
        #expect(feedAfter.lastCanonicalAcceptanceAt == retry)
        #expect(feedAfter.generation == feedBefore.generation + 1)
    }

    enum InvalidDatedBatch: CaseIterable {
        case mixedMaterial, mixedAllClear, unanchoredAllClear, futureIssuance
    }

    @Test("Invalid dated Day 1 candidates preserve the accepted revision", arguments: InvalidDatedBatch.allCases)
    @MainActor
    func invalidDatedBatchPreservesAcceptedRevision(_ candidate: InvalidDatedBatch) async throws {
        let valid = try #require("202611240100".asUTCDate())
        let before = valid.addingTimeInterval(-120)
        let priorTime = before.addingTimeInterval(-120)
        let container = try await makeMapSyncContainer()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = FeedStateStore(directoryURL: directory, nowProvider: { valid })
        let oldIssue = "202611232000"
        let oldExpiry = "202611240300"
        let prior = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: [
                .categorical: makeCategoricalData(issue: oldIssue, valid: oldIssue, expire: oldExpiry),
                .tornado: makeTornadoData(issue: oldIssue, valid: oldIssue, expire: oldExpiry),
                .hail: emptyGeoJSONData(), .wind: emptyGeoJSONData(), .fireRH: emptyGeoJSONData()
            ]),
            feedStateStore: feed
        )
        try #require(await prior.syncMapProductsOutcome(now: { priorTime }).isFullyAccepted)
        let feedBefore = try #require(await feed.record(for: "spc.map.convective"))

        func risk(at time: Date) throws -> SPCDay1LocalRisk? {
            try SpcMapBatchPersistenceRepo.acceptedDay1Risk(
                in: ModelContext(container), for: .init(latitude: 39.5, longitude: -104.5),
                at: time, newlyAcceptedSource: nil
            )
        }
        let priorRisk = try #require(try risk(at: before))
        try #require(priorRisk.storm == .marginal && priorRisk.severe == .tornado(probability: 0.02))
        let beforeContext = ModelContext(container)
        let stormIDs = try Set(beforeContext.fetch(FetchDescriptor<StormRisk>()).map(\.id))
        let severeIDs = try Set(beforeContext.fetch(FetchDescriptor<SevereRisk>()).map(\.id))

        var products = upcomingDay1Batch()
        let oldNoArea = makeNoAreaData(issue: oldIssue, valid: oldIssue, expire: oldExpiry)
        switch candidate {
        case .mixedMaterial:
            products[.tornado] = oldNoArea
        case .mixedAllClear, .unanchoredAllClear:
            products[.categorical] = candidate == .mixedAllClear
                ? makeNoAreaData(issue: "202611240055", valid: "202611240100", expire: "202611241200")
                : emptyGeoJSONData()
            products[.hail] = emptyGeoJSONData()
            products[.wind] = emptyGeoJSONData()
            products[.tornado] = oldNoArea
        case .futureIssuance:
            products = upcomingDay1Batch(issue: "202611240059")
        }
        let provider = makeSpcProviderForMapSyncTests(
            container: container, client: ScriptedMapSyncClient(geoJsonByProduct: products), feedStateStore: feed
        )

        for time in candidate == .futureIssuance ? [before] : [before, valid] {
            let outcome = await provider.syncMapProductsOutcome(now: { time })
            #expect(outcome.convective == .rejected)
            #expect(outcome.convectiveSource == nil)
            #expect(outcome.fire == .accepted)
            #expect(try risk(at: time) == priorRisk)
            let context = ModelContext(container)
            #expect(try Set(context.fetch(FetchDescriptor<StormRisk>()).map(\.id)) == stormIDs)
            #expect(try Set(context.fetch(FetchDescriptor<SevereRisk>()).map(\.id)) == severeIDs)
            let latest = try #require(await feed.record(for: "spc.map.convective"))
            #expect(latest.lastFailure == .rejected)
            #expect(latest.lastDeferredUntil == nil)
            #expect(latest.generation == feedBefore.generation)
            #expect(latest.lastCanonicalAcceptanceAt == feedBefore.lastCanonicalAcceptanceAt)
            #expect(latest.lastValidityAt == feedBefore.lastValidityAt)
        }
    }

    @Test("Day 1 uses the evaluation time after the fetch completes")
    @MainActor
    func day1FetchStraddlesValidityBoundary() async throws {
        let valid = try #require("202611240100".asUTCDate())
        let clock = Mutex(valid.addingTimeInterval(-1))
        let gate = OutlookSyncGate()
        let provider = makeSpcProviderForMapSyncTests(
            container: try await makeMapSyncContainer(),
            client: ScriptedMapSyncClient(geoJsonByProduct: upcomingDay1Batch(), categoricalGate: gate)
        )
        let first = Task { await provider.syncMapProductsOutcome(now: { clock.withLock { $0 } }) }
        await gate.waitForWaiter()
        clock.withLock { $0 = valid }
        await gate.open()
        let outcome = await first.value
        #expect(outcome.convective == .accepted)
    }

    @Test("A dated upcoming all-clear leaves Day 1 unavailable until VALID when there is no accepted revision")
    @MainActor
    func upcomingAllClearDoesNotCreatePrematureAvailability() async throws {
        let valid = try #require("202611240100".asUTCDate())
        let before = valid.addingTimeInterval(-1)
        let container = try await makeMapSyncContainer()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: [
                .categorical: makeNoAreaData(issue: "202611240055", valid: "202611240100", expire: "202611241200"),
                .hail: emptyGeoJSONData(), .wind: emptyGeoJSONData(), .tornado: emptyGeoJSONData(),
                .fireRH: emptyGeoJSONData()
            ])
        )
        let deferred = await provider.syncMapProductsOutcome(now: { before })
        #expect(deferred.convective == .deferred(until: valid))
        #expect(deferred.convectiveSource == nil)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<SPCAcceptedDay1Convective>()) == 0)

        let accepted = await provider.syncMapProductsOutcome(now: { valid })
        #expect(accepted.convective == .accepted)
        #expect(accepted.convectiveSource == .acceptedAllClear(at: valid))
    }

    enum InvalidUpcomingBatch: CaseIterable {
        case mixed, malformedDates, malformedGeometry, incomplete, expired, fallback, local
    }

    @Test("Untrustworthy upcoming Day 1 products are rejected", arguments: InvalidUpcomingBatch.allCases)
    func rejectsInvalidUpcomingDay1(_ candidate: InvalidUpcomingBatch) async throws {
        let now = try #require("202611240059".asUTCDate())
        var products = upcomingDay1Batch()
        var transport: HTTPResponse.Source = .live
        switch candidate {
        case .mixed:
            products[.wind] = makeTornadoData(issue: "202611232000", valid: "202611232000", expire: "202611240100")
        case .malformedDates:
            products[.wind] = makeTornadoData(issue: "202611240055", valid: "202611240100", expire: "bad")
        case .malformedGeometry:
            let data = try #require(products[.wind])
            let document = try JSONDecoder().decode(GeoJSONFeatureCollection.self, from: data)
            let feature = try #require(document.features.first)
            products[.wind] = try JSONEncoder().encode(makeFeatureCollection(features: [
                makeFeature(properties: feature.properties, geometry: .init(type: "MultiPolygon", coordinates: [[]]))
            ]))
        case .incomplete:
            products[.wind] = nil
        case .expired:
            products[.wind] = makeTornadoData(issue: "202611232000", valid: "202611232000", expire: "202611240059")
        case .fallback:
            transport = .cacheFallback
        case .local:
            transport = .localCache
        }
        let container = try await makeMapSyncContainer()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: products, transportSource: transport)
        )
        let outcome = await provider.syncMapProductsOutcome(now: { now })
        #expect(outcome.convective == .rejected)
        #expect(outcome.convectiveSource == nil)
    }

    @Test("Coherent categorical candidate allows empty severe product to clear active severe threat")
    func coherentCategoricalAllowsEmptySevereClear() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData(issue: acceptedIssue, valid: acceptedValid, expire: acceptedExpire)
                    ).features,
                    tornadoData: emptyGeoJSONData()
                )
            )
        )

        let severeRepo = SevereRiskRepo(modelContainer: container)
        try await severeRepo.refreshTornadoRisk(
            using: MockClient(
                mode: .success(makeTornadoData(issue: priorIssue, valid: priorValid, expire: priorExpire))
            )
        )

        await provider.syncMapProducts()

        let active = try await severeRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .allClear)
    }

    @Test("No-area fire product clears active fire risk using its own fire window")
    func noAreaFireProductClearsActiveFireRiskUsingOwnWindow() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let convectiveIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let convectiveValid = spcTimestamp(now.addingTimeInterval(-3600))
        let convectiveExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let fireIssue = spcTimestamp(now.addingTimeInterval(-90 * 60))
        let fireValid = spcTimestamp(now.addingTimeInterval(-90 * 60))
        let fireExpire = spcTimestamp(now.addingTimeInterval(5 * 3600))
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData(issue: convectiveIssue, valid: convectiveValid, expire: convectiveExpire)
                    ).features,
                    fireData: makeNoAreaData(
                        label: "No Areas",
                        label2: "No Areas",
                        dn: 0,
                        issue: fireIssue,
                        valid: fireValid,
                        expire: fireExpire
                    )
                )
            )
        )

        let fireRepo = FireRiskRepo(modelContainer: container)
        try await fireRepo.refreshFireRisk(
            using: FireMockClient(fireData: makeFireData(issue: priorIssue, valid: priorValid, expire: priorExpire))
        )

        await provider.syncMapProducts()

        let active = try await fireRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .clear)
    }

    @Test("No-area tornado product clears active severe risk when convective batch is coherent")
    func noAreaTornadoProductClearsActiveSevereRisk() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData(issue: acceptedIssue, valid: acceptedValid, expire: acceptedExpire)
                    ).features,
                    tornadoData: makeNoAreaData(
                        label: "No Areas",
                        label2: "No Areas",
                        dn: 0,
                        issue: acceptedIssue,
                        valid: acceptedValid,
                        expire: acceptedExpire
                    )
                )
            )
        )

        let severeRepo = SevereRiskRepo(modelContainer: container)
        try await severeRepo.refreshTornadoRisk(
            using: MockClient(
                mode: .success(makeTornadoData(issue: priorIssue, valid: priorValid, expire: priorExpire))
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .accepted)
        #expect(outcome.convectiveSource != nil)
        #expect(outcome.fireSource != nil)

        let active = try await severeRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .allClear)
    }

    @Test("Accepted coherent batch replaces only rows in its validity window")
    func acceptedBatchReplacesOnlyAcceptedWindowRows() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let futureIssue = spcTimestamp(now.addingTimeInterval(12 * 3600))
        let futureValid = spcTimestamp(now.addingTimeInterval(12 * 3600))
        let futureExpire = spcTimestamp(now.addingTimeInterval(20 * 3600))

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    label: "MRGL",
                    label2: "Marginal Risk",
                    dn: 2,
                    issue: acceptedIssue,
                    valid: acceptedValid,
                    expire: acceptedExpire
                )
            )
        )
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    label: "SLGT",
                    label2: "Slight Risk",
                    dn: 3,
                    issue: futureIssue,
                    valid: futureValid,
                    expire: futureExpire
                )
            )
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData(
                            label: "ENH",
                            label2: "Enhanced Risk",
                            dn: 4,
                            issue: acceptedIssue,
                            valid: acceptedValid,
                            expire: acceptedExpire
                        )
                    ).features
                )
            )
        )

        await provider.syncMapProducts()

        let acceptedActive = try await stormRepo.active(
            asOf: now.addingTimeInterval(30 * 60),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let futureActive = try await stormRepo.active(
            asOf: now.addingTimeInterval(13 * 3600),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )

        #expect(acceptedActive == .enhanced)
        #expect(futureActive == .slight)
    }

    @Test("Malformed fire metadata in staged batch does not clear active fire risk")
    func malformedFireMetadataDoesNotClearActiveFireRisk() async throws {
        let container = try await makeMapSyncContainer()
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData()
                    ).features,
                    fireData: makeFireData(issue: "bad")
                )
            )
        )

        let fireRepo = FireRiskRepo(modelContainer: container)
        try await fireRepo.refreshFireRisk(using: FireMockClient(fireData: makeFireData()))

        await provider.syncMapProducts()

        let active = try await fireRepo.active(
            asOf: Date(),
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .critical)
    }

    @Test("Malformed non-categorical staged product rejects batch and cannot partially commit categorical")
    func malformedNonCategoricalRejectsBatchWithoutPartialCategoricalCommit() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorCategorical = makeCategoricalData(
            label: "MRGL",
            label2: "Marginal Risk",
            dn: 2,
            issue: spcTimestamp(now.addingTimeInterval(-3600)),
            valid: spcTimestamp(now.addingTimeInterval(-3600)),
            expire: spcTimestamp(now.addingTimeInterval(6 * 3600))
        )
        let incomingCategorical = makeCategoricalData(
            label: "ENH",
            label2: "Enhanced Risk",
            dn: 4,
            issue: spcTimestamp(now.addingTimeInterval(-3500)),
            valid: spcTimestamp(now.addingTimeInterval(-3500)),
            expire: spcTimestamp(now.addingTimeInterval(6 * 3600))
        )
        let malformedHail = makeTornadoData(issue: "bad")
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: incomingCategorical,
                    .hail: malformedHail,
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: emptyGeoJSONData()
                ]
            )
        )

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: priorCategorical))

        await provider.syncMapProducts()

        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("Missing fire product rejects fire domain and preserves existing state")
    func missingFireProductRejectsFireDomainAndPreservesExistingState() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let stormRepo = StormRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    issue: priorIssue,
                    valid: priorValid,
                    expire: priorExpire
                )
            )
        )
        try await fireRepo.refreshFireRisk(
            using: FireMockClient(fireData: makeFireData(issue: priorIssue, valid: priorValid, expire: priorExpire))
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(
                        issue: acceptedIssue,
                        valid: acceptedValid,
                        expire: acceptedExpire
                    ),
                    .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData()
                ]
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .rejected)
        #expect(outcome.convectiveSource == .forecast(
            issued: try #require(acceptedIssue.asUTCDate()),
            valid: try #require(acceptedValid.asUTCDate()),
            expires: try #require(acceptedExpire.asUTCDate())
        ))
        #expect(outcome.fireSource == nil)
        let activeStorm = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let activeFire = try await fireRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(activeStorm == .marginal)
        #expect(activeFire == .critical)
    }

    @Test("Decode-failed product rejects batch and preserves existing risk state")
    func decodeFailedProductRejectsBatchAndPreservesState() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(),
                    .hail: Data("not-geojson".utf8),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: emptyGeoJSONData()
                ]
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .rejected)
        #expect(outcome.fire == .accepted)
        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("HTML fire product body rejects fire domain and preserves existing state")
    func htmlFireProductBodyRejectsFireDomainAndPreservesExistingState() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let stormRepo = StormRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(issue: priorIssue, valid: priorValid, expire: priorExpire)
            )
        )
        try await fireRepo.refreshFireRisk(
            using: FireMockClient(fireData: makeFireData(issue: priorIssue, valid: priorValid, expire: priorExpire))
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(
                        issue: acceptedIssue,
                        valid: acceptedValid,
                        expire: acceptedExpire
                    ),
                    .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: Data("<html><body>Not Found</body></html>".utf8)
                ]
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .rejected)
        let activeStorm = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        let activeFire = try await fireRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(activeStorm == .marginal)
        #expect(activeFire == .critical)
    }

    @Test("Rejected convective domain with accepted fire domain preserves storm and updates fire only")
    func rejectedConvectiveAcceptedFireUpdatesOnlyFire() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let fireIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let fireValid = spcTimestamp(now.addingTimeInterval(-3600))
        let fireExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))

        let stormRepo = StormRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(issue: priorIssue, valid: priorValid, expire: priorExpire)
            )
        )
        try await fireRepo.refreshFireRisk(
            using: FireMockClient(fireData: makeFireData(issue: priorIssue, valid: priorValid, expire: priorExpire))
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: Data("not-geojson".utf8),
                    .hail: emptyGeoJSONData(),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: makeNoAreaData(
                        label: "No Areas",
                        label2: "No Areas",
                        dn: 0,
                        issue: fireIssue,
                        valid: fireValid,
                        expire: fireExpire
                    )
                ]
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .rejected)
        #expect(outcome.fire == .accepted)
        #expect(
            try await stormRepo.active(
                asOf: now,
                for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
            ) == .marginal
        )
        #expect(
            try await fireRepo.active(
                asOf: now,
                for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
            ) == .clear
        )
    }

    @Test("Accepted convective domain with rejected fire domain updates storm and preserves fire")
    func acceptedConvectiveRejectedFirePreservesFire() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-2 * 3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(4 * 3600))
        let acceptedIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedValid = spcTimestamp(now.addingTimeInterval(-3600))
        let acceptedExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))

        let stormRepo = StormRiskRepo(modelContainer: container)
        let fireRepo = FireRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(issue: priorIssue, valid: priorValid, expire: priorExpire)
            )
        )
        try await fireRepo.refreshFireRisk(
            using: FireMockClient(fireData: makeFireData(issue: priorIssue, valid: priorValid, expire: priorExpire))
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(
                    categoricalFeatures: try JSONDecoder().decode(
                        GeoJSONFeatureCollection.self,
                        from: makeCategoricalData(
                            label: "ENH",
                            label2: "Enhanced Risk",
                            dn: 4,
                            issue: acceptedIssue,
                            valid: acceptedValid,
                            expire: acceptedExpire
                        )
                    ).features,
                    fireData: Data("<html><body>Not Found</body></html>".utf8)
                )
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .accepted)
        #expect(outcome.fire == .rejected)
        #expect(
            try await stormRepo.active(
                asOf: now,
                for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
            ) == .enhanced
        )
        #expect(
            try await fireRepo.active(
                asOf: now,
                for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
            ) == .critical
        )
    }

    @Test("Empty categorical with non-empty severe product is rejected")
    func emptyCategoricalWithNonEmptySevereIsRejected() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(using: CategoricalMockClient(categoricalData: makeCategoricalData()))

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: makeCoherentBatch(categoricalFeatures: [], tornadoData: makeTornadoData())
            )
        )

        let outcome = await provider.syncMapProductsOutcome()
        #expect(outcome.convective == .rejected)
        #expect(outcome.fire == .accepted)
        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("Mixed-window staged products are rejected")
    func mixedWindowStagedProductsAreRejected() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let anchorIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let anchorValid = spcTimestamp(now.addingTimeInterval(-3600))
        let anchorExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let mismatchedIssue = spcTimestamp(now.addingTimeInterval(-1800))
        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(
                        label: "ENH",
                        label2: "Enhanced Risk",
                        dn: 4,
                        issue: anchorIssue,
                        valid: anchorValid,
                        expire: anchorExpire
                    ),
                    .hail: makeTornadoData(issue: mismatchedIssue, valid: anchorValid, expire: anchorExpire),
                    .wind: emptyGeoJSONData(),
                    .tornado: emptyGeoJSONData(),
                    .fireRH: emptyGeoJSONData()
                ]
            )
        )

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    label: "MRGL",
                    label2: "Marginal Risk",
                    dn: 2,
                    issue: anchorIssue,
                    valid: anchorValid,
                    expire: anchorExpire
                )
            )
        )

        await provider.syncMapProducts()

        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("Persistence failure after categorical mutation rolls back entire accepted batch")
    func acceptedBatchFailureAfterCategoricalMutationRollsBackAllRows() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let incomingIssue = spcTimestamp(now.addingTimeInterval(-3500))
        let incomingValid = spcTimestamp(now.addingTimeInterval(-3500))
        let incomingExpire = spcTimestamp(now.addingTimeInterval(7 * 3600))

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    label: "MRGL",
                    label2: "Marginal Risk",
                    dn: 2,
                    issue: priorIssue,
                    valid: priorValid,
                    expire: priorExpire
                )
            )
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(
                        label: "ENH",
                        label2: "Enhanced Risk",
                        dn: 4,
                        issue: incomingIssue,
                        valid: incomingValid,
                        expire: incomingExpire
                    ),
                    .hail: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .wind: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .tornado: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .fireRH: makeFireData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire)
                ]
            ),
            persistenceFailureInjection: .afterCategoricalMutation
        )

        await provider.syncMapProducts()

        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }

    @Test("Cancellation between accepted products does not partially persist staged rows")
    func acceptedBatchCancellationBetweenProductsRollsBackAllRows() async throws {
        let container = try await makeMapSyncContainer()
        let now = Date()
        let priorIssue = spcTimestamp(now.addingTimeInterval(-3600))
        let priorValid = spcTimestamp(now.addingTimeInterval(-3600))
        let priorExpire = spcTimestamp(now.addingTimeInterval(6 * 3600))
        let incomingIssue = spcTimestamp(now.addingTimeInterval(-3500))
        let incomingValid = spcTimestamp(now.addingTimeInterval(-3500))
        let incomingExpire = spcTimestamp(now.addingTimeInterval(7 * 3600))

        let stormRepo = StormRiskRepo(modelContainer: container)
        try await stormRepo.refreshStormRisk(
            using: CategoricalMockClient(
                categoricalData: makeCategoricalData(
                    label: "MRGL",
                    label2: "Marginal Risk",
                    dn: 2,
                    issue: priorIssue,
                    valid: priorValid,
                    expire: priorExpire
                )
            )
        )

        let provider = makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(
                geoJsonByProduct: [
                    .categorical: makeCategoricalData(
                        label: "ENH",
                        label2: "Enhanced Risk",
                        dn: 4,
                        issue: incomingIssue,
                        valid: incomingValid,
                        expire: incomingExpire
                    ),
                    .hail: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .wind: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .tornado: makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire),
                    .fireRH: makeFireData(issue: incomingIssue, valid: incomingValid, expire: incomingExpire)
                ]
            ),
            persistenceFailureInjection: .afterHailMutation
        )

        await provider.syncMapProducts()

        let active = try await stormRepo.active(
            asOf: now,
            for: CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        )
        #expect(active == .marginal)
    }
}

private actor FireRecoveryHTTPClient: HTTPClient {
    private let body: Data
    private let revalidationFails: Bool
    private let ordinaryFireGate: OutlookSyncGate?
    private(set) var ordinaryFireRequests = 0
    private(set) var explicitPaths: [String] = []
    private(set) var explicitCacheDirectives: [String?] = []

    init(body: Data, revalidationFails: Bool, ordinaryFireGate: OutlookSyncGate? = nil) {
        self.body = body
        self.revalidationFails = revalidationFails
        self.ordinaryFireGate = ordinaryFireGate
    }

    func get(_ url: URL, headers: [String: String], fallbackPolicy: HTTPFallbackPolicy) async throws -> HTTPResponse {
        if fallbackPolicy == .explicitRevalidation {
            explicitPaths.append(url.path)
            explicitCacheDirectives.append(headers["Cache-Control"])
            if revalidationFails { throw URLError(.notConnectedToInternet) }
            return .init(status: 200, headers: [:], data: body, source: .live)
        }
        let isFire = url.path.hasPrefix("/products/fire_wx/")
        if isFire {
            ordinaryFireRequests += 1
            await ordinaryFireGate?.wait()
        }
        return .init(status: 200, headers: [:], data: body, source: isFire ? .localCache : .live)
    }

    func post(_ url: URL, headers: [String: String], body: Data?) async throws -> HTTPResponse {
        throw URLError(.unsupportedURL)
    }

    nonisolated func clearCache() {}
}

private actor CountingMapSyncClient: SpcClient {
    private var geoJsonCalls = 0
    private var inFlightGeoJsonCalls = 0
    private var maxConcurrentGeoJsonCallsValue = 0
    private let delayNanoseconds: UInt64
    private let failingProduct: GeoJSONProduct?

    init(delayNanoseconds: UInt64 = 0, failingProduct: GeoJSONProduct? = nil) {
        self.delayNanoseconds = delayNanoseconds
        self.failingProduct = failingProduct
    }

    func fetchRssData(for product: RssProduct) async throws -> Data {
        Data()
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        geoJsonCalls += 1
        inFlightGeoJsonCalls += 1
        maxConcurrentGeoJsonCallsValue = max(maxConcurrentGeoJsonCallsValue, inFlightGeoJsonCalls)

        defer {
            inFlightGeoJsonCalls -= 1
        }

        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if product == failingProduct {
            throw SpcError.networkError(status: 500)
        }
        if product == .categorical {
            return makeCategoricalData()
        }
        if product == .fireRH {
            return makeFireData()
        }
        return makeTornadoData()
    }

    func geoJsonCallCount() -> Int {
        geoJsonCalls
    }

    func maxConcurrentGeoJsonCalls() -> Int {
        maxConcurrentGeoJsonCallsValue
    }
}

private struct ScriptedMapSyncClient: SpcClient {
    let geoJsonByProduct: [GeoJSONProduct: Data]
    let transportSource: HTTPResponse.Source
    let categoricalGate: OutlookSyncGate?
    let fireGate: OutlookSyncGate?

    init(
        geoJsonByProduct: [GeoJSONProduct: Data],
        transportSource: HTTPResponse.Source = .live,
        categoricalGate: OutlookSyncGate? = nil,
        fireGate: OutlookSyncGate? = nil
    ) {
        self.geoJsonByProduct = geoJsonByProduct
        self.transportSource = transportSource
        self.categoricalGate = categoricalGate
        self.fireGate = fireGate
    }

    func fetchRssData(for product: RssProduct) async throws -> Data {
        Data()
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        guard let data = geoJsonByProduct[product] else {
            throw SpcError.missingGeoJsonData
        }
        return data
    }

    func fetchGeoJsonResponse(for product: GeoJSONProduct) async throws -> HTTPResponse {
        if product == .categorical { await categoricalGate?.wait() }
        if product == .fireRH { await fireGate?.wait() }
        return .init(status: 200, headers: [:], data: try await fetchGeoJsonData(for: product), source: transportSource)
    }
}

private actor OutlookSyncClient: SpcClient {
    enum Mode {
        case accepted
        case revalidated
        case rejected
        case failed
        case fallback
        case localCache
        case revalidatedRejected
    }

    private let mode: Mode
    private let responseGate: OutlookSyncGate?
    private var rssResponseCalls = 0
    private var inFlightRssResponseCalls = 0
    private var maxConcurrentRssResponseCallsValue = 0
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var cancellationContinuation: CheckedContinuation<Void, Never>?
    private var cancellationOccurred = false
    private var completionContinuation: CheckedContinuation<Void, Never>?
    private var completedRssResponses = 0
    private var recordedExecutionModes: [HTTPExecutionMode] = []
    private let ignoresCancellationAfterGate: Bool
    private let description: String

    init(
        mode: Mode,
        responseGate: OutlookSyncGate? = nil,
        ignoresCancellationAfterGate: Bool = false,
        description: String = "Valid outlook"
    ) {
        self.mode = mode
        self.responseGate = responseGate
        self.ignoresCancellationAfterGate = ignoresCancellationAfterGate
        self.description = description
    }

    private static func publicationDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: .now)
    }

    func fetchRssData(for product: RssProduct) async throws -> Data {
        let response = try await fetchRssResponse(for: product)
        guard let data = response.data else { throw SpcError.missingData }
        return data
    }

    func fetchRssResponse(for product: RssProduct) async throws -> HTTPResponse {
        rssResponseCalls += 1
        recordedExecutionModes.append(HTTPExecutionMode.current)
        inFlightRssResponseCalls += 1
        maxConcurrentRssResponseCallsValue = max(maxConcurrentRssResponseCallsValue, inFlightRssResponseCalls)
        defer {
            inFlightRssResponseCalls -= 1
            completedRssResponses += 1
            completionContinuation?.resume()
            completionContinuation = nil
        }
        startContinuation?.resume()
        startContinuation = nil

        if let responseGate {
            await responseGate.wait()
            if ignoresCancellationAfterGate == false {
                do {
                    try Task.checkCancellation()
                } catch {
                    cancellationOccurred = true
                    cancellationContinuation?.resume()
                    cancellationContinuation = nil
                    throw error
                }
            }
        }

        switch mode {
        case .accepted, .revalidated, .fallback, .localCache, .revalidatedRejected:
            let source: HTTPResponse.Source = switch mode {
            case .accepted: .live
            case .revalidated: .cacheRevalidated304
            case .fallback: .cacheFallback
            case .localCache: .localCache
            case .revalidatedRejected: .cacheRevalidated304
            case .rejected, .failed: fatalError("Unexpected outcome mode")
            }
            return .init(
                status: 200,
                headers: [:],
                data: mode == .revalidatedRejected ? Data("not-xml".utf8) : Data("""
                <rss><channel><item>
                <title>Day 1 Convective Outlook</title>
                <link>https://www.spc.noaa.gov/products/outlook/day1otlk.html</link>
                <pubDate>\(Self.publicationDate())</pubDate>
                <description>\(description)</description>
                </item></channel></rss>
                """.utf8),
                source: source
            )
        case .rejected:
            return .init(status: 200, headers: [:], data: Data("not-xml".utf8))
        case .failed:
            throw SpcError.networkError(status: 503)
        }
    }

    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        throw SpcError.missingGeoJsonData
    }

    func rssResponseCallCount() -> Int {
        rssResponseCalls
    }

    func maxConcurrentRssResponseCalls() -> Int {
        maxConcurrentRssResponseCallsValue
    }

    func waitForRssResponseStart() async {
        guard rssResponseCalls == 0 else { return }
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func waitForCancellation() async {
        guard cancellationOccurred == false else { return }
        await withCheckedContinuation { continuation in
            cancellationContinuation = continuation
        }
    }

    func waitForRssResponseCompletion() async {
        guard completedRssResponses == 0 else { return }
        await withCheckedContinuation { continuation in
            completionContinuation = continuation
        }
    }

    func executionModes() -> [HTTPExecutionMode] {
        recordedExecutionModes
    }
}

private actor OutlookSyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiterContinuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard isOpen == false else { return }
        waiterContinuation?.resume()
        waiterContinuation = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func waitForWaiter() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { continuation in
            waiterContinuation = continuation
        }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

/// Both providers use the same persisted geometry and feed state, as on a subsequent app run.
func makeConvectiveMovementProviders(
    container: ModelContainer,
    now: Date,
    feedStateStore: FeedStateStore,
    coherentUpcoming: Bool,
    effectiveTransport: HTTPResponse.Source = .live,
    effectiveFireData: Data = emptyGeoJSONData()
) -> (effective: SpcProvider, futureOnly: SpcProvider, valid: Date?) {
    let issued = spcTimestamp(now.addingTimeInterval(-7200))
    let expires = spcTimestamp(now.addingTimeInterval(7200))
    let incomingIssue = spcTimestamp(now.addingTimeInterval(-1800))
    let incomingValid = spcTimestamp(now.addingTimeInterval(3600))
    let effective: [GeoJSONProduct: Data] = [
        .categorical: makeCategoricalData(issue: issued, valid: issued, expire: expires),
        .hail: emptyGeoJSONData(),
        .wind: emptyGeoJSONData(),
        .tornado: makeTornadoData(issue: issued, valid: issued, expire: expires),
        .fireRH: effectiveFireData
    ]
    let futureHazard = makeTornadoData(issue: incomingIssue, valid: incomingValid, expire: expires)
    let futureOnly: [GeoJSONProduct: Data] = [
        .categorical: makeCategoricalData(issue: incomingIssue, valid: incomingValid, expire: expires),
        .hail: futureHazard,
        .wind: coherentUpcoming ? futureHazard : makeTornadoData(issue: issued, valid: issued, expire: expires),
        .tornado: futureHazard,
        .fireRH: makeFireData(issue: incomingIssue, valid: incomingIssue, expire: expires)
    ]
    return (
        makeSpcProviderForMapSyncTests(
            container: container,
            client: ScriptedMapSyncClient(geoJsonByProduct: effective, transportSource: effectiveTransport),
            feedStateStore: feedStateStore
        ),
        makeSpcProviderForMapSyncTests(
            container: container, client: ScriptedMapSyncClient(geoJsonByProduct: futureOnly),
            feedStateStore: feedStateStore
        ),
        incomingValid.asUTCDate()
    )
}

func makeSpcProviderForMapSyncTests(
    container: ModelContainer,
    client: any SpcClient,
    persistenceFailureInjection: SpcMapBatchPersistenceFailureInjection = .none,
    feedStateStore: FeedStateStore? = nil,
    onFireRevisionReplaced: @escaping @Sendable () async -> Void = {},
    beforeOutlookCommit: @escaping @Sendable () async -> Void = {},
    beforeOutlookPublication: @escaping @Sendable () async -> Void = {},
    outlookPublicationDateProvider: (@Sendable () async throws -> Date?)? = nil
) -> SpcProvider {
    let outlookRepo = ConvectiveOutlookRepo(modelContainer: container)
    let mesoRepo = MesoRepo(modelContainer: container)
    let alertRepo = AlertRepo(modelContainer: container)
    let stormRiskRepo = StormRiskRepo(modelContainer: container)
    let severeRiskRepo = SevereRiskRepo(modelContainer: container)
    let fireRiskRepo = FireRiskRepo(modelContainer: container)
    let spcMapBatchPersistenceRepo = SpcMapBatchPersistenceRepo(modelContainer: container)

    return SpcProvider(
        outlookRepo: outlookRepo,
        mesoRepo: mesoRepo,
        alertRepo: alertRepo,
        stormRiskRepo: stormRiskRepo,
        severeRiskRepo: severeRiskRepo,
        fireRiskRepo: fireRiskRepo,
        spcMapBatchPersistenceRepo: spcMapBatchPersistenceRepo,
        mapBatchPersistenceFailureInjection: persistenceFailureInjection,
        client: client,
        feedStateStore: feedStateStore,
        onFireRevisionReplaced: onFireRevisionReplaced,
        beforeOutlookCommit: beforeOutlookCommit,
        beforeOutlookPublication: beforeOutlookPublication,
        outlookPublicationDateProvider: outlookPublicationDateProvider
    )
}

private func makeMapSyncContainer() async throws -> ModelContainer {
    try await MainActor.run {
        let container = try TestStore.container(
            for: [ConvectiveOutlook.self, MD.self, Watch.self, StormRisk.self, SevereRisk.self, FireRisk.self,
                  SPCAcceptedDay1Convective.self, SPCAcceptedFire.self]
        )
        try TestStore.reset(ConvectiveOutlook.self, in: container)
        try TestStore.reset(MD.self, in: container)
        try TestStore.reset(Watch.self, in: container)
        try TestStore.reset(StormRisk.self, in: container)
        try TestStore.reset(SevereRisk.self, in: container)
        try TestStore.reset(FireRisk.self, in: container)
        return container
    }
}

private func upcomingDay1Batch(issue: String = "202611240055") -> [GeoJSONProduct: Data] {
    let hazard = makeTornadoData(issue: issue, valid: "202611240100", expire: "202611241200")
    return [
        .categorical: makeCategoricalData(
            label: "ENH", label2: "Enhanced Risk", dn: 4,
            issue: issue, valid: "202611240100", expire: "202611241200"
        ),
        .hail: hazard, .wind: hazard, .tornado: hazard,
        .fireRH: makeFireData(issue: "202611232000", valid: "202611232000", expire: "202611241200")
    ]
}

private func makeCoherentBatch(
    categoricalFeatures: [GeoJSONFeature],
    tornadoData: Data? = nil,
    fireData: Data? = nil
) -> [GeoJSONProduct: Data] {
    [
        .categorical: (try? JSONEncoder().encode(makeFeatureCollection(features: categoricalFeatures))) ?? emptyGeoJSONData(),
        .hail: emptyGeoJSONData(),
        .wind: emptyGeoJSONData(),
        .tornado: tornadoData ?? emptyGeoJSONData(),
        .fireRH: fireData ?? emptyGeoJSONData()
    ]
}

private func emptyGeoJSONData() -> Data {
    (try? JSONEncoder().encode(GeoJSONFeatureCollection.empty)) ?? Data()
}

private func makeNoAreaGeometryCollection() -> GeoJSONGeometry {
    GeoJSONGeometry(type: "GeometryCollection", geometries: [])
}

private func makeCategoricalData(
    label: String = "MRGL",
    label2: String = "Marginal Risk",
    dn: Int = 2,
    issue: String? = nil,
    valid: String? = nil,
    expire: String? = nil
) -> Data {
    let now = Date()
    let issueTimestamp = issue ?? spcTimestamp(now.addingTimeInterval(-3600))
    let validTimestamp = valid ?? spcTimestamp(now.addingTimeInterval(-3600))
    let expireTimestamp = expire ?? spcTimestamp(now.addingTimeInterval(6 * 3600))

    let feature = makeFeature(
        properties: makeProperties(
            label: label,
            label2: label2,
            issue: issueTimestamp,
            valid: validTimestamp,
            expire: expireTimestamp,
            dn: dn
        ),
        geometry: makeMultiPolygonGeometry(squareAtLonLat: (-105.0, 39.0), size: 1.5)
    )
    return (try? JSONEncoder().encode(makeFeatureCollection(features: [feature]))) ?? emptyGeoJSONData()
}

private func makeTornadoData() -> Data {
    makeTornadoData(issue: nil, valid: nil, expire: nil)
}

private func makeTornadoData(issue: String?, valid: String? = nil, expire: String? = nil) -> Data {
    let now = Date()
    let feature = makeFeature(
        properties: makeProperties(
            label: "0.02",
            label2: "2% Tornado Risk",
            issue: issue ?? spcTimestamp(now.addingTimeInterval(-3600)),
            valid: valid ?? spcTimestamp(now.addingTimeInterval(-3600)),
            expire: expire ?? spcTimestamp(now.addingTimeInterval(6 * 3600)),
            dn: 2
        ),
        geometry: makeMultiPolygonGeometry(squareAtLonLat: (-105.0, 39.0), size: 1.5)
    )
    return (try? JSONEncoder().encode(makeFeatureCollection(features: [feature]))) ?? emptyGeoJSONData()
}

func makeFireData(
    issue: String? = nil, valid: String? = nil, expire: String? = nil,
    squareAt: (Double, Double) = (-105, 39)
) -> Data {
    let now = Date()
    let feature = makeFeature(
        properties: makeProperties(
            label: "CRIT",
            label2: "Critical",
            issue: issue ?? spcTimestamp(now.addingTimeInterval(-3600)),
            valid: valid ?? spcTimestamp(now.addingTimeInterval(-3600)),
            expire: expire ?? spcTimestamp(now.addingTimeInterval(6 * 3600)),
            dn: 8
        ),
        geometry: makeMultiPolygonGeometry(squareAtLonLat: squareAt, size: 1.5)
    )
    return (try? JSONEncoder().encode(makeFeatureCollection(features: [feature]))) ?? emptyGeoJSONData()
}

func makeNoAreaData(
    label: String = "No Areas",
    label2: String = "No Areas",
    dn: Int = 0,
    issue: String,
    valid: String,
    expire: String
) -> Data {
    let feature = makeFeature(
        properties: makeProperties(
            label: label,
            label2: label2,
            issue: issue,
            valid: valid,
            expire: expire,
            dn: dn
        ),
        geometry: makeNoAreaGeometryCollection()
    )
    return (try? JSONEncoder().encode(makeFeatureCollection(features: [feature]))) ?? emptyGeoJSONData()
}

func spcTimestamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMddHHmm"
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
}

private func makeFeatureCollection(features: [GeoJSONFeature]) -> GeoJSONFeatureCollection {
    GeoJSONFeatureCollection(type: "FeatureCollection", features: features)
}

private func makeFeature(properties: GeoJSONProperties, geometry: GeoJSONGeometry) -> GeoJSONFeature {
    // GeoJSONFeature is Decodable-only in app code, but tests can construct via init if visible.
    // If not visible, we can encode/decode via dictionaries. Here, we rely on the internal struct being visible to tests via @testable.
    return GeoJSONFeature(type: "Feature", geometry: geometry, properties: properties)
}

private func makeProperties(
    label: String,
    label2: String,
    issue: String,
    valid: String,
    expire: String,
    dn: Int,
    stroke: String = "#000000",
    fill: String = "#000000"
) -> GeoJSONProperties {
    // Include required stroke/fill fields to satisfy Decodable shape
    return GeoJSONProperties(DN: dn, VALID: valid, EXPIRE: expire, ISSUE: issue, LABEL: label, LABEL2: label2, stroke: stroke, fill: fill)
}

private func makeMultiPolygonGeometry(squareAtLonLat origin: (Double, Double), size: Double) -> GeoJSONGeometry {
    let (lon, lat) = origin
    // MultiPolygon → [[[[lon, lat]...]]]
    let ring: [[Double]] = [
        [lon, lat],
        [lon, lat + size],
        [lon + size, lat + size],
        [lon + size, lat],
        [lon, lat]
    ]
    let coordinates = [[ring]]
    return GeoJSONGeometry(type: "MultiPolygon", coordinates: coordinates)
}

private func makeUTCDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar.date(
        from: DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
    )!
}

@Suite("Future categorical forecast acceptance", .serialized)
@MainActor
struct SPCFutureCategoricalForecastTests {
    private let now = Date(timeIntervalSince1970: 1_809_368_000)

    private func payload(
        day: SPCForecastDay, at date: Date, noArea: Bool = false, label: String = "MRGL"
    ) -> Data {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let valid = utc.startOfDay(for: date).addingTimeInterval(Double(day.rawValue - 1) * 86400 + 43200)
        if noArea {
            return makeNoAreaData(issue: spcTimestamp(date), valid: spcTimestamp(valid),
                                  expire: spcTimestamp(valid.addingTimeInterval(86400)))
        }
        return makeCategoricalData(label: label, issue: spcTimestamp(date), valid: spcTimestamp(valid),
                                   expire: spcTimestamp(valid.addingTimeInterval(86400)))
    }

    @Test("Day updates and replacements are independent, bounded and isolated from Day 1")
    func independentReplacement() async throws {
        let container = try TestStore.container(for: [SPCCategoricalForecast.self, StormRisk.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        #expect(try await repo.categoricalForecast(for: .day2) == nil)
        let day2 = payload(day: .day2, at: now)
        let day3 = payload(day: .day3, at: now)
        try await repo.acceptCategoricalForecast(day2, day: .day2, source: .live, now: now)
        try await repo.acceptCategoricalForecast(day3, day: .day3, source: .cacheRevalidated304, now: now)
        let updated = now.addingTimeInterval(3600)
        try await repo.acceptCategoricalForecast(payload(day: .day2, at: updated, label: "SLGT"),
                                                 day: .day2, source: .live, now: updated)
        let second = try #require(await repo.categoricalForecast(for: .day2))
        let third = try #require(await repo.categoricalForecast(for: .day3))
        #expect(second.risks.first?.riskLevel == .slight)
        #expect(third.issued == now.asMinute)
        #expect(second.valid != third.valid)
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<SPCCategoricalForecast>()) == 2)
        #expect(try context.fetchCount(FetchDescriptor<StormRisk>()) == 0)
    }

    @Test("Rejected source and malformed or partial publication preserve the accepted forecast",
          arguments: ["fallback", "local", "empty", "decode", "stale", "wrongDay", "mixed", "partial", "futureIssue", "older"])
    func rejectionPreservesCache(reason: String) async throws {
        let container = try TestStore.container(for: [SPCCategoricalForecast.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        let original = payload(day: .day2, at: now)
        try await repo.acceptCategoricalForecast(original, day: .day2, source: .live, now: now)
        var data = original
        var source: HTTPResponse.Source = .live
        switch reason {
        case "fallback": source = .cacheFallback
        case "local": source = .localCache
        case "empty": data = emptyGeoJSONData()
        case "decode": data = Data("broken".utf8)
        case "older": data = payload(day: .day2, at: now.addingTimeInterval(-3600))
        case "stale": data = payload(day: .day2, at: now.addingTimeInterval(-86400))
        case "wrongDay": data = payload(day: .day3, at: now)
        case "futureIssue": data = payload(day: .day2, at: now.addingTimeInterval(3600))
        case "partial":
            var document = try JSONDecoder().decode(GeoJSONFeatureCollection.self, from: original)
            let feature = try #require(document.features.first)
            document = makeFeatureCollection(features: [makeFeature(properties: feature.properties,
                geometry: GeoJSONGeometry(type: "MultiPolygon", coordinates: feature.geometry.coordinates + [[]]))])
            data = try JSONEncoder().encode(document)
        default:
            let first = try JSONDecoder().decode(GeoJSONFeatureCollection.self, from: original)
            let next = try JSONDecoder().decode(GeoJSONFeatureCollection.self,
                from: payload(day: .day2, at: now.addingTimeInterval(3600)))
            data = try JSONEncoder().encode(makeFeatureCollection(features: first.features + next.features))
        }
        await #expect(throws: (any Error).self) {
            try await repo.acceptCategoricalForecast(data, day: .day2, source: source, now: now)
        }
        let cached = try #require(await repo.categoricalForecast(for: .day2))
        #expect(cached.issued == now.asMinute)
        #expect(cached.risks.first?.riskLevel == .marginal)
    }

    @Test("Explicit dated no-area replaces geometry; ambiguous empty and same-issuance changes do not")
    func acceptedEmptyAndPublicationTransition() async throws {
        let container = try TestStore.container(for: [SPCCategoricalForecast.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        try await repo.acceptCategoricalForecast(payload(day: .day3, at: now),
                                                 day: .day3, source: .live, now: now)
        await #expect(throws: (any Error).self) {
            try await repo.acceptCategoricalForecast(payload(day: .day3, at: now, noArea: true),
                                                     day: .day3, source: .live, now: now)
        }
        let next = now.addingTimeInterval(3600)
        let empty = payload(day: .day3, at: next, noArea: true)
        try await repo.acceptCategoricalForecast(empty, day: .day3, source: .live, now: next)
        // Revalidation of the same source identity is valid and does not create history.
        try await repo.acceptCategoricalForecast(empty, day: .day3, source: .cacheRevalidated304, now: next)
        #expect(try await repo.categoricalForecast(for: .day3)?.isAcceptedEmpty == true)
        #expect(try await repo.categoricalForecast(for: .day2) == nil)
    }

    @Test("V4 store migrates without losing Day 1 and future geometry/empty survive disk reopen")
    @MainActor
    func migrationAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("cache.store")
        do {
            let schema = Schema(versionedSchema: SkyAwarePersistenceSchemaV4.self)
            let container = try ModelContainer(for: schema,
                configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(container)
            context.insert(StormRisk(riskLevel: .enhanced, issued: now, expires: now.addingTimeInterval(86400),
                                     valid: now, stroke: nil, fill: nil, polygons: []))
            try context.save()
        }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        do {
            let container = try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                configurations: ModelConfiguration(schema: schema, url: url))
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            try await repo.acceptCategoricalForecast(payload(day: .day2, at: now),
                                                     day: .day2, source: .live, now: now)
            try await repo.acceptCategoricalForecast(payload(day: .day3, at: now, noArea: true),
                                                     day: .day3, source: .cacheRevalidated304, now: now)
        }
        let container = try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
            configurations: ModelConfiguration(schema: schema, url: url))
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        let second = try #require(await repo.categoricalForecast(for: .day2))
        #expect(second.risks.count == 1)
        #expect(second.risks.first?.polygons.first?.coordinates.isEmpty == false)
        #expect(try await repo.categoricalForecast(for: .day3)?.isAcceptedEmpty == true)
        let context = ModelContext(container)
        #expect(try context.fetch(FetchDescriptor<StormRisk>()).first?.riskLevel == .enhanced)
        let rows = try context.fetch(FetchDescriptor<SPCCategoricalForecast>())
        #expect(Set(rows.map(\.transportSource)) == ["live", "revalidated"])
        #expect(rows.allSatisfy { $0.acceptedAt == now })
    }

    @Test("Provider refresh accepts each future day independently and retries after failure")
    func providerRefresh() async throws {
        let container = try TestStore.container(for: SkyAwarePersistenceSchema.models)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let issued = Date().addingTimeInterval(-120)
        let client = FutureCategoricalClient(day2: payload(day: .day2, at: issued),
                                             day3: payload(day: .day3, at: issued))
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client, feedStateStore: store)
        let initial = await provider.syncMapProductsOutcome()
        #expect(initial.isFullyAccepted)
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        #expect(try await repo.categoricalForecast(for: .day2) != nil)
        #expect(try await repo.categoricalForecast(for: .day3) == nil)
        #expect(try await store.record(for: "spc.map.categorical.day3")?.generation == 0)
        let currentGeneration = try await store.record(for: "spc.map.convective")?.generation
        let fireGeneration = try await store.record(for: "spc.map.fire")?.generation
        let retry = await provider.syncMapProductsOutcome()
        #expect(retry == .skipped)
        #expect(try await repo.categoricalForecast(for: .day3) != nil)
        #expect(await client.day3Calls == 2)
        #expect(await client.day2Calls == 1)
        #expect(await client.currentCalls == 5)
        #expect(try await store.record(for: "spc.map.convective")?.generation == currentGeneration)
        #expect(try await store.record(for: "spc.map.fire")?.generation == fireGeneration)
        #expect(try await store.record(for: "spc.map.categorical.day2")?.generation == 1)
        #expect(try await store.record(for: "spc.map.categorical.day3")?.generation == 1)
        #expect(await provider.syncMapProductsOutcome() == .skipped)
        #expect(await client.day3Calls == 2)
        #expect(await client.currentCalls == 5)
    }

    @Test("Offline reopened forecasts reach Map scenes without cross-day publication or current-risk changes")
    func persistedForecasts_integrateWithMapScenes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("cache.store"))
        let point = CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        do {
            let container = try ModelContainer(for: schema, configurations: configuration)
            let document = try JSONDecoder().decode(GeoJSONFeatureCollection.self,
                from: payload(day: .day1, at: now))
            let context = ModelContext(container)
            context.insert(StormRisk(riskLevel: .enhanced, issued: now, expires: now.addingTimeInterval(86400),
                valid: now, stroke: nil, fill: nil,
                polygons: try #require(document.features.first).createPolygonEntities(polyTitle: "Current risk")))
            try context.save()
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            try await repo.acceptCategoricalForecast(payload(day: .day2, at: now),
                day: .day2, source: .live, now: now)
            await #expect(throws: (any Error).self) {
                try await repo.acceptCategoricalForecast(Data("partial publication".utf8),
                    day: .day3, source: .live, now: now)
            }
        }

        // A new container, provider and model consume only the durable accepted cache.
        let container = try ModelContainer(for: schema, configurations: configuration)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: FireMockClient(fireData: Data()))
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        let currentRisk = StormRiskRepo(modelContainer: container)
        #expect(try await currentRisk.active(asOf: now, for: point) == .enhanced)
        var clock = now
        let model = MapFeatureModel(nowProvider: { clock })
        model.captureInitialCenterCoordinateIfNeeded(point)
        let warnings = StubArcusAlertQuerying(activeWarnings: .success([]))
        await model.reload(using: provider, warningSource: warnings, selectedLayer: .categorical)
        model.selectForecast(day: .day2, layer: .categorical)
        let day2Keys = model.activeScene.canvasState.overlays.map(\.key)
        #expect(!day2Keys.isEmpty)
        #expect(model.activeScene.legendState.forecastPeriod?.issued == now.asMinute)
        model.selectForecast(day: .day3, layer: .categorical)
        #expect(model.activeScene.legendState.presentationState == .unavailable)
        #expect(model.activeScene.canvasState.overlays.isEmpty)

        let next = now.addingTimeInterval(3600)
        try await repo.acceptCategoricalForecast(payload(day: .day3, at: next, noArea: true),
            day: .day3, source: .live, now: next)
        clock = next
        await model.reload(using: provider, warningSource: warnings, selectedLayer: .categorical)
        #expect(model.activeScene.legendState.forecastDay == .day3)
        #expect(model.activeScene.legendState.presentationState == .confirmedEmpty)
        #expect(model.activeScene.legendState.forecastPeriod?.issued == next.asMinute)
        #expect(model.activeScene.canvasState.overlays.isEmpty)
        model.selectForecast(day: .day2, layer: .categorical)
        #expect(model.activeScene.canvasState.overlays.map(\.key) == day2Keys)
        #expect(model.activeScene.legendState.forecastPeriod?.issued == now.asMinute)

        // Advance beyond source validity without refreshing: each cached scene remains day-scoped and stale.
        clock = now.addingTimeInterval(5 * 86400)
        for day in [SPCForecastDay.day3, .day2] {
            model.selectForecast(day: day, layer: .categorical)
            #expect(model.activeScene.legendState.forecastDay == day)
            #expect(model.activeScene.legendState.presentationState == .stale)
            let center = try #require(model.activeScene.canvasState.initialCenterCoordinate)
            #expect(center.latitude == point.latitude && center.longitude == point.longitude)
        }
        #expect(model.activeScene.canvasState.overlays.map(\.key) == day2Keys)
        #expect(!model.selectForecast(day: .day3, layer: .tornado))
        #expect(model.selectedForecastDay == .day2)
        #expect(try await currentRisk.active(asOf: now, for: point) == .enhanced)
    }

    @Test("Rollover replaces expired cached geometry only with a coherent newer source period")
    func rollover() async throws {
        let container = try TestStore.container(for: [SPCCategoricalForecast.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        try await repo.acceptCategoricalForecast(payload(day: .day2, at: now),
                                                 day: .day2, source: .live, now: now)
        let later = now.addingTimeInterval(3 * 86400)
        let retained = try #require(await repo.categoricalForecast(for: .day2))
        #expect(retained.expires < later)
        await #expect(throws: (any Error).self) {
            try await repo.acceptCategoricalForecast(emptyGeoJSONData(), day: .day2, source: .live, now: later)
        }
        #expect(try await repo.categoricalForecast(for: .day2)?.issued == retained.issued)
        try await repo.acceptCategoricalForecast(payload(day: .day2, at: later, noArea: true),
                                                 day: .day2, source: .live, now: later)
        let replaced = try #require(await repo.categoricalForecast(for: .day2))
        #expect(replaced.valid > retained.expires)
        #expect(replaced.isAcceptedEmpty)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<SPCCategoricalForecast>()) == 1)
    }
}

private extension Date {
    var asMinute: Date { Date(timeIntervalSince1970: floor(timeIntervalSince1970 / 60) * 60) }
}

private actor FutureCategoricalClient: SpcClient {
    let day2: Data
    let day3: Data
    private(set) var day3Calls = 0
    private(set) var day2Calls = 0
    private(set) var currentCalls = 0

    init(day2: Data, day3: Data) { self.day2 = day2; self.day3 = day3 }
    func fetchRssData(for product: RssProduct) async throws -> Data { throw SpcError.missingData }
    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        currentCalls += 1
        return product == .categorical ? makeCategoricalData() : emptyGeoJSONData()
    }
    func fetchGeoJsonResponse(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> HTTPResponse {
        guard product == .categorical else { throw SpcError.missingData }
        if day == .day2 { day2Calls += 1 }
        if day == .day3 {
            day3Calls += 1
            if day3Calls == 1 { throw SpcError.missingData }
        }
        return HTTPResponse(status: 200, headers: [:], data: day == .day2 ? day2 : day3, source: .live)
    }
}


@Suite("Day 2 hazard forecast acceptance", .serialized)
@MainActor
struct SPCFutureHazardForecastTests {
    private let now = Date(timeIntervalSince1970: 1_809_368_000)

    private func bundle(at date: Date, label: String = "0.05", empty: Bool = false,
                        source: HTTPResponse.Source = .live) -> [GeoJSONProduct: HTTPResponse] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let valid = utc.startOfDay(for: date).addingTimeInterval(129600)
        let data: Data
        if empty {
            data = makeNoAreaData(issue: spcTimestamp(date), valid: spcTimestamp(valid),
                                 expire: spcTimestamp(valid.addingTimeInterval(86400)))
        } else {
            data = makeCategoricalData(label: label, label2: label == "SIGN" ? "10% Significant Risk" : label,
                dn: 5, issue: spcTimestamp(date), valid: spcTimestamp(valid),
                expire: spcTimestamp(valid.addingTimeInterval(86400)))
        }
        return Dictionary(uniqueKeysWithValues: [GeoJSONProduct.tornado, .hail, .wind].map {
            let payload = empty ? makeNoAreaData(
                label: $0 == .tornado ? "Less Than 2% All Areas" : "Less Than 5% All Areas",
                issue: spcTimestamp(date), valid: spcTimestamp(valid),
                expire: spcTimestamp(valid.addingTimeInterval(86400))) : data
            return ($0, HTTPResponse(status: 200, headers: [:], data: payload, source: source))
        })
    }

    @Test("Accepted map shapes retain probability and conditional intensity semantics",
          arguments: ["0.05", "SIGN", "CIG1", "CIG2", "CIG3"])
    func semantics(label: String) async throws {
        let container = try TestStore.container(for: [SPCHazardForecast.self, SevereRisk.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        #expect(try await repo.hazardForecast(for: .day2) == nil)
        var supported = bundle(at: now, label: label)
        if label == "CIG3" { supported[.hail] = bundle(at: now, label: "CIG2")[.hail] }
        try await repo.acceptHazardForecast(supported, day: .day2, now: now)
        let snapshot = try #require(await repo.hazardForecast(for: .day2))
        #expect(snapshot.day == .day2)
        #expect(snapshot.shapes.count == 3)
        for (shape, threat) in zip(snapshot.shapes, [ThreatType.tornado, .hail, .wind]) {
            let expectedLabel = threat == .hail && label == "CIG3" ? "CIG2" : label
            #expect(shape.type == threat)
            #expect(shape.label == expectedLabel)
            #expect(shape.polygons.count == 1)
            #expect(shape.stroke == "#000000")
            #expect(shape.fill == "#000000")
            if label.hasPrefix("CIG") {
                #expect(shape.intensityLevel == Int(expectedLabel.dropFirst(3)))
                #expect(shape.probabilities == .percent(0))
            } else {
                #expect(shape.probabilities == (label == "SIGN" ? .significant(10) : .percent(0.05)))
            }
        }
        let current = SevereRiskRepo(modelContainer: container)
        #expect(try await current.active(asOf: snapshot.valid, for: .init(latitude: 39.5, longitude: -104.5)) == .allClear)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<SevereRisk>()) == 0)
    }

    @Test("Invalid or stale bundle retains all last-known-good hazards",
          arguments: ["fallback", "local", "missing", "decode", "empty", "mixed", "wrongDay",
                      "older", "stale", "future", "partial", "unknown", "sameIssue", "day3", "hailCIG3"])
    func rejection(reason: String) async throws {
        let container = try TestStore.container(for: [SPCHazardForecast.self])
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        let originalBundle = bundle(at: now)
        try await repo.acceptHazardForecast(originalBundle, day: .day2, now: now)
        var next = bundle(at: now.addingTimeInterval(3600))
        var day = SPCForecastDay.day2
        switch reason {
        case "fallback": next = bundle(at: now, source: .cacheFallback)
        case "local": next = bundle(at: now, source: .localCache)
        case "missing": next[.wind] = nil
        case "decode": next[.wind] = HTTPResponse(status: 200, headers: [:], data: Data("broken".utf8))
        case "empty": next[.wind] = HTTPResponse(status: 200, headers: [:], data: emptyGeoJSONData())
        case "mixed": next[.wind] = bundle(at: now)[.wind]
        case "older": next = bundle(at: now.addingTimeInterval(-3600))
        case "stale": next = bundle(at: now.addingTimeInterval(-86400))
        case "future": next = bundle(at: now.addingTimeInterval(7200))
        case "sameIssue": next = bundle(at: now, empty: true)
        case "unknown": next = bundle(at: now, label: "UNKNOWN")
        case "day3": day = .day3
        case "hailCIG3": next[.hail] = bundle(at: now.addingTimeInterval(3600), label: "CIG3")[.hail]
        default:
            let original = try #require(next[.wind]?.data)
            let document = try JSONDecoder().decode(GeoJSONFeatureCollection.self, from: original)
            let feature = try #require(document.features.first)
            var props = feature.properties
            let geometry: GeoJSONGeometry
            if reason == "wrongDay" {
                props = makeProperties(label: "0.05", label2: "5%", issue: props.ISSUE,
                    valid: spcTimestamp(now.addingTimeInterval(3 * 86400)), expire: props.EXPIRE, dn: 5)
                geometry = feature.geometry
            } else {
                geometry = GeoJSONGeometry(type: "MultiPolygon", coordinates: feature.geometry.coordinates + [[]])
            }
            next[.wind] = HTTPResponse(status: 200, headers: [:], data: try JSONEncoder().encode(
                makeFeatureCollection(features: [makeFeature(properties: props, geometry: geometry)])))
        }
        await #expect(throws: (any Error).self) {
            try await repo.acceptHazardForecast(next, day: day, now: now.addingTimeInterval(3600))
        }
        let cached = try #require(await repo.hazardForecast(for: .day2))
        #expect(cached.issued == now.asMinute)
        #expect(cached.shapes.count == 3)
        #expect(cached.shapes.allSatisfy { $0.probabilities == .percent(0.05) })
        let row = try #require(ModelContext(container).fetch(FetchDescriptor<SPCHazardForecast>()).first)
        #expect(row.tornado == originalBundle[.tornado]?.data)
        #expect(row.hail == originalBundle[.hail]?.data)
        #expect(row.wind == originalBundle[.wind]?.data)
    }

    @Test("Distinct hazard payloads retain their mapping while populated Day 1 risk stays authoritative")
    func hazardMappingAndCurrentRiskIsolation() async throws {
        let container = try TestStore.container(for: [SPCHazardForecast.self, SevereRisk.self])
        let context = ModelContext(container)
        let document = try JSONDecoder().decode(GeoJSONFeatureCollection.self,
            from: makeTornadoData(issue: spcTimestamp(now), valid: spcTimestamp(now),
                                  expire: spcTimestamp(now.addingTimeInterval(86400))))
        let polygons = try #require(document.features.first).createPolygonEntities(polyTitle: "Current tornado")
        context.insert(SevereRisk(type: .tornado, probability: .percent(0.02), threatLevel: .tornado(probability: 0.02),
            issued: now, valid: now, expires: now.addingTimeInterval(86400), dn: 2,
            stroke: nil, fill: nil, polygons: polygons, label: "0.02"))
        try context.save()
        let current = SevereRiskRepo(modelContainer: container)
        let point = CLLocationCoordinate2D(latitude: 39.5, longitude: -104.5)
        let expected = try await current.active(asOf: now, for: point)
        #expect(expected == .tornado(probability: 0.02))
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        var distinct = bundle(at: now)
        distinct[.hail] = bundle(at: now, label: "0.15")[.hail]
        distinct[.wind] = bundle(at: now, label: "CIG2")[.wind]
        try await repo.acceptHazardForecast(distinct, day: .day2, now: now)
        let shapes = try #require(await repo.hazardForecast(for: .day2)).shapes
        #expect(shapes.first { $0.type == .tornado }?.probabilities == .percent(0.05))
        #expect(shapes.first { $0.type == .hail }?.probabilities == .percent(0.15))
        #expect(shapes.first { $0.type == .wind }?.intensityLevel == 2)
        #expect(shapes.first { $0.type == .wind }?.probabilities == .percent(0))
        #expect(try await current.active(asOf: now, for: point) == expected)
        await #expect(throws: (any Error).self) {
            try await repo.acceptHazardForecast(bundle(at: now, source: .cacheFallback), day: .day2, now: now)
        }
        #expect(try await current.active(asOf: now, for: point) == expected)
        let next = now.addingTimeInterval(3600)
        try await repo.acceptHazardForecast(bundle(at: next, empty: true), day: .day2, now: next)
        #expect(try await repo.hazardForecast(for: .day2)?.isAcceptedEmpty == true)
        #expect(try await current.active(asOf: next, for: point) == expected)
    }

    @Test("V5 migration preserves categorical/current data and hazards survive replacement and reopen")
    func migrationAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("cache.store")
        do {
            let schema = Schema(versionedSchema: SkyAwarePersistenceSchemaV5.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(container)
            context.insert(SevereRisk(type: .tornado, probability: .percent(0.02), threatLevel: .tornado(probability: 0.02),
                issued: now, valid: now, expires: now.addingTimeInterval(86400), dn: 2,
                stroke: nil, fill: nil, polygons: [], label: "0.02"))
            try context.save()
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            let data = makeCategoricalData(issue: spcTimestamp(now),
                valid: spcTimestamp(now.startOfUTCDay.addingTimeInterval(129600)),
                expire: spcTimestamp(now.startOfUTCDay.addingTimeInterval(216000)))
            try await repo.acceptCategoricalForecast(data, day: .day2, source: .live, now: now)
        }
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        do {
            let container = try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                configurations: ModelConfiguration(schema: schema, url: url))
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            try await repo.acceptHazardForecast(bundle(at: now, label: "CIG2"), day: .day2, now: now)
        }
        do {
            let container = try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                configurations: ModelConfiguration(schema: schema, url: url))
            let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
            let snapshot = try #require(await repo.hazardForecast(for: .day2))
            #expect(snapshot.shapes.count == 3)
            #expect(snapshot.shapes.allSatisfy { $0.intensityLevel == 2 && $0.polygons.first?.coordinates.isEmpty == false })
            #expect(try await repo.categoricalForecast(for: .day2) != nil)
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<SevereRisk>()) == 1)
            let next = now.addingTimeInterval(86400)
            try await repo.acceptHazardForecast(bundle(at: next, empty: true, source: .cacheRevalidated304),
                                               day: .day2, now: next)
        }
        let container = try ModelContainer(for: schema, migrationPlan: SkyAwarePersistenceMigrationPlan.self,
            configurations: ModelConfiguration(schema: schema, url: url))
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        #expect(try await repo.hazardForecast(for: .day2)?.isAcceptedEmpty == true)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<SPCHazardForecast>()) == 1)
    }

    @Test("Provider retries failed Day 2 hazards independently of current and categorical cooldowns")
    func providerRetry() async throws {
        let container = try TestStore.container(for: SkyAwarePersistenceSchema.models)
        let client = FutureHazardClient(responses: bundle(at: Date().addingTimeInterval(-120)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FeedStateStore(directoryURL: directory)
        let provider = makeSpcProviderForMapSyncTests(container: container, client: client, feedStateStore: store)
        _ = await provider.syncMapProductsOutcome()
        let repo = SpcMapBatchPersistenceRepo(modelContainer: container)
        #expect(try await repo.hazardForecast(for: .day2) == nil)
        #expect(try await store.record(for: "spc.map.hazards.day2")?.generation == 0)
        #expect(await provider.syncMapProductsOutcome() == .skipped)
        #expect(try await repo.hazardForecast(for: .day2)?.shapes.count == 3)
        #expect(try await store.record(for: "spc.map.hazards.day2")?.generation == 1)
        #expect(await client.hazardCalls == 4)
        #expect(await provider.syncMapProductsOutcome() == .skipped)
        #expect(await client.hazardCalls == 4)
        #expect(await client.currentCalls == 5)
    }
}

private extension Date {
    var startOfUTCDay: Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        return utc.startOfDay(for: self)
    }
}

private actor FutureHazardClient: SpcClient {
    let responses: [GeoJSONProduct: HTTPResponse]
    private(set) var hazardCalls = 0
    private(set) var currentCalls = 0
    init(responses: [GeoJSONProduct: HTTPResponse]) { self.responses = responses }
    func fetchRssData(for product: RssProduct) async throws -> Data { throw SpcError.missingData }
    func fetchGeoJsonData(for product: GeoJSONProduct) async throws -> Data {
        currentCalls += 1
        return product == .categorical ? makeCategoricalData() : emptyGeoJSONData()
    }
    func fetchGeoJsonResponse(for product: GeoJSONProduct, day: SPCForecastDay) async throws -> HTTPResponse {
        guard day == .day2, product != .categorical else { throw SpcError.missingData }
        hazardCalls += 1
        if hazardCalls == 1 { throw SpcError.missingData }
        return try #require(responses[product])
    }
}
