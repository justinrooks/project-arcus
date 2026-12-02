//
//  FireRiskRepo.swift
//  SkyAware
//
//  Created by Justin Rooks on 2/16/26.
//

import CoreLocation
import Foundation
import OSLog
import SwiftData

struct FirePointAssessment: Sendable, Equatable {
    /// Affirmative spatial coverage supplied by a caller with evidence for this Fire revision and point.
    struct Coverage: Sendable, Equatable {
        let revision: UUID
        let point: Coordinate2D
    }

    enum Result: Sendable, Equatable {
        case risk(FireRiskLevel)
        case noMatchUnknownCoverage
    }

    let observation: LocationSnapshot
    let evaluatedAt: Date
    let revision: UUID
    let source: SpcMapSourceIdentity
    let acceptedAt: Date
    let issued: Date?
    let validFrom: Date?
    let expires: Date?
    let result: Result
}

enum SPCDay1WindRHCoverage {
    private static let polygons: [GeoPolygonEntity] = {
        guard let url = Bundle.main.url(forResource: "SPCFireDay1Coverage", withExtension: "deflate"),
              let compressed = NSData(contentsOf: url),
              let data = try? compressed.decompressed(using: .zlib),
              let polygons = try? JSONDecoder().decode([[[[Double]]]].self, from: data as Data)
        else { return [] }

        return polygons.compactMap { polygon in
            let rings = polygon.map { ring in
                ring.compactMap { position -> Coordinate2D? in
                    guard position.count == 2 else { return nil }
                    return .init(latitude: position[1], longitude: position[0])
                }
            }
            guard let exterior = rings.first, zip(rings, polygon).allSatisfy({ ring, source in
                ring.count == source.count && ring.count >= 4 && ring.first == ring.last
            }) else { return nil }
            return GeoPolygonEntity(title: "", coordinates: exterior, interiorCoordinates: Array(rings.dropFirst()))
        }
    }()

    static func contains(_ point: CLLocationCoordinate2D) -> Bool {
        polygons.contains { $0.bbox?.contains(point) == true && $0.contains(point) }
    }
}

@ModelActor
actor FireRiskRepo {
    private let logger = Logger.reposFireRisk

    func refreshFireRisk(using client: any SpcClient) async throws {
        let data = try await client.fetchGeoJsonData(for: .fireRH)
        let dtos = try parseFireRisks(from: data)

        try replaceCurrentAndFutureRows(with: dtos)
        logger.debug(
            "Updated \(dtos.count, privacy: .public) fire risk feature\(dtos.count > 1 ? "s" : "", privacy: .public)"
        )
    }

    /// Returns the strongest fire risk level whose polygon contains the given point, as of `date`.
    func active(asOf date: Date = .init(), for point: CLLocationCoordinate2D) throws -> FireRiskLevel {
        let pred = #Predicate<FireRisk> { date >= $0.valid && date <= $0.expires }
        let risks = try modelContext.fetch(FetchDescriptor<FireRisk>(predicate: pred))
        return Self.strongestLocalRisk(in: latestIssuanceSlice(from: risks), for: point)
    }

    /// Reads one accepted Fire revision locally. Nil means applicable evidence is unavailable.
    /// Pass an accepting revision only during the qualified opportunity that accepted it.
    func assess(
        _ observation: LocationSnapshot, at time: Date, acceptingRevision: UUID? = nil,
        coverage: FirePointAssessment.Coverage? = nil
    ) throws -> FirePointAssessment? {
        try assess(observation, at: time, acceptingRevision: acceptingRevision, coverage: coverage, inWindRHDomain: false)
    }

    func assessDay1WindRH(
        _ observation: LocationSnapshot, at time: Date, acceptingRevision: UUID? = nil
    ) throws -> FirePointAssessment? {
        try assess(
            observation, at: time, acceptingRevision: acceptingRevision, coverage: nil,
            inWindRHDomain: SPCDay1WindRHCoverage.contains(observation.coordinates)
        )
    }

    private func assess(
        _ observation: LocationSnapshot, at time: Date, acceptingRevision: UUID?,
        coverage: FirePointAssessment.Coverage?, inWindRHDomain: Bool
    ) throws -> FirePointAssessment? {
        let point = observation.coordinates
        guard CLLocationCoordinate2DIsValid(point), observation.timestamp <= time else { return nil }

        // Read through a fresh context under the same lock as accepted replacement.
        return try SpcMapBatchPersistenceRepo.fireCommitLock.withLock {
            let context = ModelContext(modelContainer)
            guard let revision = try SpcMapBatchPersistenceRepo.acceptedFireRevision(in: context),
                  revision.isEffective(at: time, acceptingRevision: acceptingRevision),
                  let source = revision.source else { return nil }

            let level: FireRiskLevel
            if let issued = revision.issued, let valid = revision.valid, let expires = revision.expires {
                let rows = try context.fetch(FetchDescriptor<FireRisk>(predicate: #Predicate {
                    $0.issued == issued && $0.valid == valid && $0.expires == expires
                }))
                guard Set(rows.map(\.id)) == revision.geometryRowIDs,
                      rows.count == revision.geometryRowIDs.count,
                      rows.allSatisfy(Self.hasAcceptedGeometry) else { return nil }
                level = Self.strongestLocalRisk(in: rows, for: point)
            } else {
                guard revision.issued == nil, revision.valid == nil, revision.expires == nil else { return nil }
                level = .clear
            }

            // The fixed geographic domain is only affirmative when this exact accepted revision is effective.
            let confirmed = inWindRHDomain || coverage == .init(revision: revision.id, point: .init(point))
            return FirePointAssessment(
                observation: observation, evaluatedAt: time, revision: revision.id, source: source,
                acceptedAt: revision.acceptedAt, issued: revision.issued, validFrom: revision.valid,
                expires: revision.expires,
                result: level != .clear || confirmed ? .risk(level) : .noMatchUnknownCoverage
            )
        }
    }

    private static func hasAcceptedGeometry(_ row: FireRisk) -> Bool {
        guard row.product == "WindRH", [5, 8, 10].contains(row.riskLevel), !row.polygons.isEmpty else { return false }
        return row.polygons.allSatisfy { polygon in
            isClosedRing(polygon.coordinates) && polygon.interiorCoordinates.allSatisfy(isClosedRing)
        }
    }

    private static func isClosedRing(_ ring: [Coordinate2D]) -> Bool {
        ring.count >= 4 && ring.first == ring.last
    }

    private static func strongestLocalRisk(in rows: [FireRisk], for point: CLLocationCoordinate2D) -> FireRiskLevel {
        for row in rows.sorted(by: { $0.riskLevel > $1.riskLevel }) {
            for polygon in row.polygons {
                if let bbox = polygon.bbox, !bbox.contains(point) { continue }
                if polygon.contains(point) {
                    switch row.riskLevel {
                    case 5: return .elevated
                    case 8: return .critical
                    case 10: return .extreme
                    default: return .clear
                    }
                }
            }
        }
        return .clear
    }

    func getLatestMapData(asOf date: Date = .init()) throws -> [FireRiskDTO] {
        let pred = #Predicate<FireRisk> {
            $0.valid <= date && date <= $0.expires
        }
        let desc = FetchDescriptor<FireRisk>(predicate: pred)
        let risks = try modelContext.fetch(desc)
        let latestRisks = latestIssuanceSlice(from: risks)

        // For each risk level, keep only the most recent record within the latest issuance.
        let mostRecentByLevel: [Int: FireRisk] = Dictionary(
            latestRisks.map { ($0.riskLevel, $0) },
            uniquingKeysWith: { lhs, rhs in
                self.isMoreRecent(lhs, than: rhs) ? lhs : rhs
            }
        )

        let selected = mostRecentByLevel.values.sorted { $0.riskLevel > $1.riskLevel }

        return selected.map {
            FireRiskDTO(
                product: $0.product,
                issued: $0.issued,
                expires: $0.expires,
                valid: $0.valid,
                riskLevel: $0.riskLevel,
                riskLevelDescription: $0.riskLevelDescription,
                label: $0.label,
                stroke: $0.stroke,
                fill: $0.fill,
                polygons: $0.polygons
            )
        }
    }

    func purge(asOf now: Date = .init()) throws {
        logger.info("Purging expired fire risk geometry")

        // Fetch in batches to avoid large in-memory sets
        let predicate = #Predicate<FireRisk> { $0.expires < now }
        var desc = FetchDescriptor<FireRisk>(predicate: predicate)
        desc.fetchLimit = 50

        while true {
            let batch = try modelContext.fetch(desc)
            if batch.isEmpty { break }
            logger.debug("Found \(batch.count, privacy: .public) to purge")

            for obj in batch { modelContext.delete(obj) }

            try modelContext.save()
        }

        logger.info("Purged old fire risk geometry")
    }

    private func replaceCurrentAndFutureRows(with items: [FireRisk], asOf now: Date = .init()) throws {
        let predicate = #Predicate<FireRisk> { $0.expires >= now }
        let existing = try modelContext.fetch(FetchDescriptor<FireRisk>(predicate: predicate))
        for item in existing {
            modelContext.delete(item)
        }

        for item in items {
            modelContext.insert(item)
        }
        try modelContext.save()
    }

    private func parseFireRisks(from data: Data) throws -> [FireRisk] {
        guard let decoded: GeoJSONFeatureCollection = JsonParser.decode(from: data) else {
            throw SpcError.parsingError
        }

        return try decoded.features.map {
            let props = $0.properties
            guard
                let issued = props.ISSUE.asUTCDate(),
                let expires = props.EXPIRE.asUTCDate(),
                let valid = props.VALID.asUTCDate()
            else {
                throw SpcError.parsingError
            }

            return FireRisk(
                product: "WindRH",
                issued: issued,
                expires: expires,
                valid: valid,
                riskLevel: props.DN,
                label: props.LABEL2,
                stroke: props.stroke,
                fill: props.fill,
                polygons: $0.createPolygonEntities(polyTitle: props.LABEL2)
            )
        }
    }

    func validateFirePayload(_ data: Data) async throws {
        _ = try parseFireRisks(from: data)
    }

    private func latestIssuanceSlice(from risks: [FireRisk]) -> [FireRisk] {
        guard let latest = risks.max(by: { lhs, rhs in isMoreRecent(rhs, than: lhs) }) else { return [] }
        return risks.filter {
            $0.issued == latest.issued &&
            $0.valid == latest.valid &&
            $0.expires == latest.expires
        }
    }

    private func isMoreRecent(_ lhs: FireRisk, than rhs: FireRisk) -> Bool {
        if lhs.issued != rhs.issued { return lhs.issued > rhs.issued }
        if lhs.valid != rhs.valid { return lhs.valid > rhs.valid }
        if lhs.expires != rhs.expires { return lhs.expires > rhs.expires }
        return lhs.key > rhs.key
    }
}
