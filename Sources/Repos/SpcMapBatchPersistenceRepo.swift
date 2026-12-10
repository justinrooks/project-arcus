//
//  SpcMapBatchPersistenceRepo.swift
//  SkyAware
//
//  Created by Codex on 5/28/26.
//

import Foundation
import CoreLocation
import CryptoKit
import SwiftData

enum SpcMapBatchPersistenceFailureInjection: Sendable {
    case none
    case afterCategoricalMutation
    case afterHailMutation
    case afterFireMutation
}

enum SpcDay1SourceRejection: String, Error {
    case olderForecast = "older_day1_forecast"
    case futureIssuance = "future_day1_issuance"
}

@Model
final class SPCAcceptedDay1Convective {
    var id: UUID
    var issued: Date?
    var valid: Date?
    var expires: Date?
    var acceptedAt: Date
    var stormCount: Int
    var severeCount: Int

    init(
        issued: Date?, valid: Date?, expires: Date?, acceptedAt: Date,
        stormCount: Int, severeCount: Int
    ) {
        id = UUID()
        self.issued = issued
        self.valid = valid
        self.expires = expires
        self.acceptedAt = acceptedAt
        self.stormCount = stormCount
        self.severeCount = severeCount
    }

    var source: SpcMapSourceIdentity? {
        if stormCount == 0 && severeCount == 0 { return .acceptedAllClear(at: acceptedAt) }
        guard let issued, let valid, let expires else { return nil }
        return .forecast(issued: issued, valid: valid, expires: expires)
    }

    func isEffective(at now: Date, newlyAcceptedSource: SpcMapSourceIdentity?) -> Bool {
        guard acceptedAt <= now, let source else { return false }
        if let issued, let valid, let expires {
            return issued <= now && valid <= now && now < expires
        }
        // The existing immediate acceptance of undated empties does not establish a reusable validity window.
        return stormCount == 0 && severeCount == 0 && source == newlyAcceptedSource
    }
}

struct SPCDay1LocalRisk: Sendable, Equatable {
    let revision: UUID
    let source: SpcMapSourceIdentity
    let acceptedAt: Date
    let storm: StormRiskLevel
    let severe: SevereWeatherThreat
    let latitude: Double
    let longitude: Double
}

enum SpcFireSourceRejection: Error {
    case invalidCandidate
    case outsideValidity
    case futureValidity(Date)
    case olderForecast
    case unqualifiedTransport
    case supersededRollover
}

@Model
final class SPCAcceptedFire {
    var id: UUID
    var issued: Date?
    var valid: Date?
    var expires: Date?
    var acceptedAt: Date
    var transportSource: String
    var payloadDigest: Data
    private var geometryIDs: String
    // An undated empty has no source ordering, so retain the most recent dated ordering floor.
    var latestDatedIssue: Date?
    var latestDatedValidityStart: Date?

    init(
        issued: Date?, valid: Date?, expires: Date?, acceptedAt: Date, transportSource: String,
        payloadDigest: Data, geometryRowIDs: [UUID], previous: SPCAcceptedFire?
    ) {
        id = UUID()
        self.issued = issued
        self.valid = valid
        self.expires = expires
        self.acceptedAt = acceptedAt
        self.transportSource = transportSource
        self.payloadDigest = payloadDigest
        self.geometryIDs = geometryRowIDs.map(\.uuidString).sorted().joined(separator: ",")
        self.latestDatedIssue = issued ?? previous?.latestDatedIssue
        self.latestDatedValidityStart = valid ?? previous?.latestDatedValidityStart
    }

    var geometryRowIDs: Set<UUID> {
        Set(geometryIDs.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }

    var source: SpcMapSourceIdentity? {
        if geometryIDs.isEmpty { return .acceptedAllClear(at: acceptedAt) }
        guard let issued, let valid, let expires else { return nil }
        return .forecast(issued: issued, valid: valid, expires: expires)
    }

    func isEffective(at now: Date, acceptingRevision: UUID? = nil) -> Bool {
        guard acceptedAt <= now else { return false }
        if let issued, let valid, let expires {
            return issued <= now && valid <= now && now < expires
        }
        return geometryIDs.isEmpty && acceptingRevision == id
    }
}

@ModelActor
actor SpcMapBatchPersistenceRepo {
    // The Home store validates this revision and saves its projection without suspending under the same lock.
    static let day1CommitLock = NSLock()
    static let fireCommitLock = NSLock()

    static func acceptedDay1Revision(in context: ModelContext) throws -> SPCAcceptedDay1Convective? {
        var descriptor = FetchDescriptor<SPCAcceptedDay1Convective>()
        descriptor.fetchLimit = 2
        let revisions = try context.fetch(descriptor)
        return revisions.count == 1 ? revisions.first : nil
    }

    static func acceptedDay1Risk(
        in context: ModelContext, for point: CLLocationCoordinate2D, at now: Date,
        newlyAcceptedSource: SpcMapSourceIdentity?
    ) throws -> SPCDay1LocalRisk? {
        guard CLLocationCoordinate2DIsValid(point),
              let revision = try acceptedDay1Revision(in: context),
              let source = revision.source,
              revision.isEffective(at: now, newlyAcceptedSource: newlyAcceptedSource) else { return nil }
        let storm: StormRiskLevel
        let severe: SevereWeatherThreat
        if case .forecast(let issued, let valid, let expires) = source {
            let storms = try context.fetch(FetchDescriptor<StormRisk>(predicate: #Predicate {
                $0.issued == issued && $0.valid == valid && $0.expires == expires
            }))
            let hazards = try context.fetch(FetchDescriptor<SevereRisk>(predicate: #Predicate {
                $0.issued == issued && $0.valid == valid && $0.expires == expires
            }))
            guard revision.stormCount > 0, storms.count == revision.stormCount,
                  hazards.count == revision.severeCount,
                  storms.allSatisfy({ !$0.polygons.isEmpty }), hazards.allSatisfy({ !$0.polygons.isEmpty })
            else { return nil }
            storm = StormRiskRepo.strongestLocalRisk(in: storms, for: point)
            severe = SevereRiskRepo.strongestLocalRisk(in: hazards, for: point)
        } else {
            storm = .allClear
            severe = .allClear
        }
        return .init(
            revision: revision.id, source: source, acceptedAt: revision.acceptedAt, storm: storm, severe: severe,
            latitude: point.latitude, longitude: point.longitude
        )
    }

    private func replaceAcceptedDay1Revision(_ revision: SPCAcceptedDay1Convective) throws {
        for previous in try modelContext.fetch(FetchDescriptor<SPCAcceptedDay1Convective>()) {
            modelContext.delete(previous)
        }
        modelContext.insert(revision)
    }

    func acceptHazardForecast(
        _ responses: [GeoJSONProduct: HTTPResponse], day: SPCForecastDay, now: Date
    ) throws {
        guard responses.count == 3,
              responses.values.allSatisfy({ $0.source == .live || $0.source == .cacheRevalidated304 }),
              let tornado = responses[.tornado]?.data, let hail = responses[.hail]?.data,
              let wind = responses[.wind]?.data else { throw SpcError.parsingError }
        let snapshot = try SPCHazardForecastSnapshot.parse(tornado: tornado, hail: hail, wind: wind, day: day)
        guard snapshot.issued <= now, snapshot.valid > now,
              now.timeIntervalSince(snapshot.issued) < 86400 else { throw SpcError.parsingError }
        let rows = try modelContext.fetch(FetchDescriptor<SPCHazardForecast>())
        guard rows.allSatisfy({ $0.issued <= snapshot.issued && $0.valid <= snapshot.valid }) else {
            throw SpcError.parsingError
        }
        try Task.checkCancellation()
        if let previous = rows.first, previous.issued == snapshot.issued {
            guard previous.tornado == tornado, previous.hail == hail, previous.wind == wind else {
                throw SpcError.parsingError
            }
            return
        }
        do {
            for row in rows { modelContext.delete(row) }
            modelContext.insert(SPCHazardForecast(snapshot: snapshot, tornado: tornado, hail: hail, wind: wind, now: now))
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Reads accepted geometry with its source period, including expired last-known-good data.
    func hazardForecast(for day: SPCForecastDay) throws -> SPCHazardForecastSnapshot? {
        guard day == .day2 else { throw SpcError.parsingError }
        guard let row = try modelContext.fetch(FetchDescriptor<SPCHazardForecast>()).first else { return nil }
        return try SPCHazardForecastSnapshot.parse(tornado: row.tornado, hail: row.hail, wind: row.wind, day: day)
    }

    /// Replaces only this forecast day, atomically with its source identity and explicit empty state.
    func acceptCategoricalForecast(
        _ data: Data, day: SPCForecastDay, source: HTTPResponse.Source, now: Date
    ) throws {
        guard source == .live || source == .cacheRevalidated304 else { throw SpcError.parsingError }
        let snapshot = try SPCCategoricalForecastSnapshot.parse(data, day: day)
        guard snapshot.issued <= now, snapshot.valid > now,
              now.timeIntervalSince(snapshot.issued) < 86400 else { throw SpcError.parsingError }
        let dayValue = day.rawValue
        let rows = try modelContext.fetch(FetchDescriptor<SPCCategoricalForecast>(
            predicate: #Predicate { $0.day == dayValue }
        ))
        guard rows.allSatisfy({ $0.issued <= snapshot.issued && $0.valid <= snapshot.valid }) else {
            throw SpcError.parsingError
        }
        // Identical issuance metadata with different geometry is an incomplete/corrected publication.
        // Wait for a new source issuance rather than accepting a partial replacement.
        if let previous = rows.first, previous.issued == snapshot.issued {
            guard previous.payload == data else { throw SpcError.parsingError }
            return
        }
        do {
            try Task.checkCancellation()
            for row in rows { modelContext.delete(row) }
            modelContext.insert(SPCCategoricalForecast(
                day: day, snapshot: snapshot, payload: data,
                source: source == .live ? "live" : "revalidated", now: now
            ))
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// nil is never-loaded; an accepted snapshot may be empty or expired and remains cache-forward.
    func categoricalForecast(for day: SPCForecastDay) throws -> SPCCategoricalForecastSnapshot? {
        let dayValue = day.rawValue
        let rows = try modelContext.fetch(FetchDescriptor<SPCCategoricalForecast>(
            predicate: #Predicate { $0.day == dayValue }
        ))
        guard let row = rows.first else { return nil }
        return try SPCCategoricalForecastSnapshot.parse(row.payload, day: day)
    }

    func commitAcceptedConvectiveBatch(
        using client: any SpcClient,
        anchorIssued: Date,
        anchorValid: Date,
        anchorExpires: Date,
        acceptedAt: Date = .now,
        failureInjection: SpcMapBatchPersistenceFailureInjection = .none
    ) async throws {
        let categoricalData = try await client.fetchGeoJsonData(for: .categorical)
        let hailData = try await client.fetchGeoJsonData(for: .hail)
        let windData = try await client.fetchGeoJsonData(for: .wind)
        let tornadoData = try await client.fetchGeoJsonData(for: .tornado)
        let categorical = try parseStormRiskRows(from: categoricalData)
        let hail = try parseSevereRisks(from: hailData, threat: .hail)
        let wind = try parseSevereRisks(from: windData, threat: .wind)
        let tornado = try parseSevereRisks(from: tornadoData, threat: .tornado)

        let revision = SPCAcceptedDay1Convective(
            issued: anchorIssued, valid: anchorValid, expires: anchorExpires, acceptedAt: acceptedAt,
            stormCount: categorical.count, severeCount: hail.count + wind.count + tornado.count
        )
        try commitDay1(revision) {
            try replaceStormRows(
                inWindowIssued: anchorIssued, valid: anchorValid, expires: anchorExpires, with: categorical
            )
            if failureInjection == .afterCategoricalMutation { throw SpcError.missingData }
            try replaceSevereRows(for: .hail, valid: anchorValid, expires: anchorExpires, with: hail)
            if failureInjection == .afterHailMutation { throw CancellationError() }
            try replaceSevereRows(for: .wind, valid: anchorValid, expires: anchorExpires, with: wind)
            try replaceSevereRows(for: .tornado, valid: anchorValid, expires: anchorExpires, with: tornado)
        }
    }

    private func commitDay1(_ revision: SPCAcceptedDay1Convective, updateGeometry: () throws -> Void) throws {
        try Self.day1CommitLock.withLock {
            do {
                try Task.checkCancellation()
                if let issued = revision.issued, issued > revision.acceptedAt {
                    throw SpcDay1SourceRejection.futureIssuance
                }
                if let issued = revision.issued, let valid = revision.valid,
                   let accepted = try Self.acceptedDay1Revision(in: modelContext),
                   let acceptedIssued = accepted.issued, let acceptedValid = accepted.valid,
                   issued < acceptedIssued || valid < acceptedValid {
                    throw SpcDay1SourceRejection.olderForecast
                }
                try updateGeometry()
                try Task.checkCancellation()
                try replaceAcceptedDay1Revision(revision)
                try modelContext.save()
            } catch {
                modelContext.rollback()
                throw error
            }
        }
    }

    static func acceptedFireRevision(in context: ModelContext) throws -> SPCAcceptedFire? {
        var descriptor = FetchDescriptor<SPCAcceptedFire>()
        descriptor.fetchLimit = 2
        let revisions = try context.fetch(descriptor)
        guard revisions.count <= 1 else { throw SpcFireSourceRejection.invalidCandidate }
        return revisions.first
    }

    func expiredFireRevision(at now: Date) throws -> UUID? {
        try Self.fireCommitLock.withLock {
            guard let source = try Self.acceptedFireRevision(in: ModelContext(modelContainer)),
                  let expires = source.expires, expires <= now else { return nil }
            return source.id
        }
    }

    func commitAcceptedFireBatch(
        data: Data, transport: HTTPResponse.Source,
        now: @Sendable () -> Date, replacingExpiredRevision: UUID? = nil,
        failureInjection: SpcMapBatchPersistenceFailureInjection = .none
    ) throws -> SpcFireAcceptance {
        guard transport != .cacheFallback else { throw SpcFireSourceRejection.unqualifiedTransport }
        guard let decoded: GeoJSONFeatureCollection = JsonParser.decode(from: data) else {
            throw SpcFireSourceRejection.invalidCandidate
        }
        let (window, rows) = try Self.parseFireCandidate(decoded)
        let digest = Data(SHA256.hash(data: data))

        return try Self.fireCommitLock.withLock {
            do {
                try Task.checkCancellation()
                let acceptedAt = now()
                let previous = try Self.acceptedFireRevision(in: modelContext)
                if let replacingExpiredRevision {
                    guard previous?.id == replacingExpiredRevision,
                          let expires = previous?.expires, expires <= acceptedAt else {
                        throw SpcFireSourceRejection.supersededRollover
                    }
                    // Scheduled rollover requires a dated successor, not a one-opportunity empty.
                    guard window != nil else { throw SpcFireSourceRejection.invalidCandidate }
                }
                if let window, let previousIssue = previous?.latestDatedIssue,
                   let previousValid = previous?.latestDatedValidityStart,
                   window.issued < previousIssue || window.valid < previousValid {
                    throw SpcFireSourceRejection.olderForecast
                }

                if transport.isNetworkBacked { try Self.validateFireWindow(window, at: acceptedAt) }
                let replacedRows = try window.map { try fetchFireRows(valid: $0.valid, expires: $0.expires) }
                    ?? fetchActiveFireRows(asOf: acceptedAt)
                if let window, let previous, previous.isEffective(at: acceptedAt),
                   previous.payloadDigest == digest, previous.issued == window.issued,
                   previous.valid == window.valid, previous.expires == window.expires,
                   previous.geometryRowIDs == Set(replacedRows.map(\.id)), let source = previous.source {
                    return .init(source: source, acceptingRevision: nil, replacedPreviousRevision: false)
                }
                guard transport.isNetworkBacked else { throw SpcFireSourceRejection.unqualifiedTransport }

                let revision = SPCAcceptedFire(
                    issued: window?.issued, valid: window?.valid, expires: window?.expires, acceptedAt: acceptedAt,
                    transportSource: transport.description, payloadDigest: digest, geometryRowIDs: rows.map(\.id),
                    previous: previous
                )
                guard let source = revision.source else { throw SpcFireSourceRejection.invalidCandidate }
                for row in replacedRows { modelContext.delete(row) }
                for row in rows { modelContext.insert(row) }
                if let previous { modelContext.delete(previous) }
                modelContext.insert(revision)
                if failureInjection == .afterFireMutation { throw CancellationError() }
                try Self.validateFireWindow(window, at: now())
                try Task.checkCancellation()
                try modelContext.save()
                return .init(
                    source: source, acceptingRevision: window == nil ? revision.id : nil,
                    replacedPreviousRevision: previous != nil
                )
            } catch {
                modelContext.rollback()
                throw error
            }
        }
    }

    private typealias FireWindow = (issued: Date, valid: Date, expires: Date)

    private static func validateFireWindow(_ window: FireWindow?, at now: Date) throws {
        guard let window else { return }
        guard window.issued <= now, now < window.expires else { throw SpcFireSourceRejection.outsideValidity }
        if window.valid > now { throw SpcFireSourceRejection.futureValidity(window.valid) }
    }

    func commitAcceptedAllClearConvectiveBatch(
        syncTime: Date,
        window: (issued: Date, valid: Date, expires: Date)? = nil,
        failureInjection: SpcMapBatchPersistenceFailureInjection = .none
    ) throws {
        let revision = SPCAcceptedDay1Convective(
            issued: window?.issued, valid: window?.valid, expires: window?.expires, acceptedAt: syncTime,
            stormCount: 0, severeCount: 0
        )
        try commitDay1(revision) {
            try clearActiveStormRows(asOf: syncTime)
            if failureInjection == .afterCategoricalMutation { throw SpcError.missingData }
            try clearActiveSevereRows(asOf: syncTime, type: .hail)
            if failureInjection == .afterHailMutation { throw CancellationError() }
            try clearActiveSevereRows(asOf: syncTime, type: .wind)
            try clearActiveSevereRows(asOf: syncTime, type: .tornado)
        }
    }

    private func replaceStormRows(
        inWindowIssued issued: Date,
        valid: Date,
        expires: Date,
        with items: [StormRisk]
    ) throws {
        let predicate = #Predicate<StormRisk> {
            $0.issued == issued &&
            $0.valid == valid &&
            $0.expires == expires
        }
        let existing = try modelContext.fetch(FetchDescriptor<StormRisk>(predicate: predicate))
        for item in existing {
            modelContext.delete(item)
        }

        for item in items where item.issued == issued && item.valid == valid && item.expires == expires {
            modelContext.insert(item)
        }
    }

    private func replaceSevereRows(
        for type: ThreatType,
        valid: Date,
        expires: Date,
        with items: [SevereRisk]
    ) throws {
        let predicate = #Predicate<SevereRisk> {
            $0.valid <= expires &&
            $0.expires >= valid
        }
        let existing = try modelContext.fetch(FetchDescriptor<SevereRisk>(predicate: predicate))
        for item in existing where item.type == type {
            modelContext.delete(item)
        }

        for item in items where item.type == type && item.valid == valid && item.expires == expires {
            modelContext.insert(item)
        }
    }

    private func fetchFireRows(valid: Date, expires: Date) throws -> [FireRisk] {
        let predicate = #Predicate<FireRisk> {
            $0.valid <= expires &&
            $0.expires >= valid
        }
        return try modelContext.fetch(FetchDescriptor<FireRisk>(predicate: predicate))
    }

    private func fetchActiveFireRows(asOf now: Date) throws -> [FireRisk] {
        let predicate = #Predicate<FireRisk> {
            $0.valid <= now &&
            $0.expires >= now
        }
        return try modelContext.fetch(FetchDescriptor<FireRisk>(predicate: predicate))
    }

    private func parseStormRiskRows(from data: Data) throws -> [StormRisk] {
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

            return StormRisk(
                riskLevel: StormRiskLevel(abbreviation: props.LABEL),
                issued: issued,
                expires: expires,
                valid: valid,
                stroke: props.stroke,
                fill: props.fill,
                polygons: $0.createPolygonEntities(polyTitle: props.LABEL2)
            )
        }
    }

    private func clearActiveStormRows(asOf now: Date) throws {
        let predicate = #Predicate<StormRisk> {
            $0.valid <= now &&
            $0.expires >= now
        }
        let existing = try modelContext.fetch(FetchDescriptor<StormRisk>(predicate: predicate))
        for row in existing {
            modelContext.delete(row)
        }
    }

    private func clearActiveSevereRows(asOf now: Date, type: ThreatType) throws {
        let predicate = #Predicate<SevereRisk> {
            $0.valid <= now &&
            $0.expires >= now
        }
        let existing = try modelContext.fetch(FetchDescriptor<SevereRisk>(predicate: predicate))
        for row in existing where row.type == type {
            modelContext.delete(row)
        }
    }

    private func parseSevereRisks(from data: Data, threat: ThreatType) throws -> [SevereRisk] {
        guard let decoded: GeoJSONFeatureCollection = JsonParser.decode(from: data) else {
            throw SpcError.parsingError
        }

        return try decoded.features.map {
            let props = $0.properties
            let probability = parseProbability(from: props)
            guard
                let issued = props.ISSUE.asUTCDate(),
                let valid = props.VALID.asUTCDate(),
                let expires = props.EXPIRE.asUTCDate()
            else {
                throw SpcError.parsingError
            }

            return SevereRisk(
                type: threat,
                probability: probability,
                threatLevel: severeThreatLevel(for: threat, probability: probability.decimalValue),
                issued: issued,
                valid: valid,
                expires: expires,
                dn: props.DN,
                stroke: props.stroke,
                fill: props.fill,
                polygons: $0.createPolygonEntities(polyTitle: props.LABEL2),
                label: props.LABEL
            )
        }
    }

    private static func parseFireCandidate(_ decoded: GeoJSONFeatureCollection) throws -> (FireWindow?, [FireRisk]) {
        guard decoded.type == "FeatureCollection" else { throw SpcFireSourceRejection.invalidCandidate }
        var window: FireWindow?
        var rows: [FireRisk] = []
        var levels: Set<Int> = []

        for feature in decoded.features {
            let props = feature.properties
            let geometry = feature.geometry
            guard feature.type == "Feature", geometry.geometries.isEmpty,
                  let issued = props.ISSUE.asUTCDate(), let valid = props.VALID.asUTCDate(),
                  let expires = props.EXPIRE.asUTCDate(), issued < expires, valid < expires,
                  window.map({ $0 == (issued, valid, expires) }) ?? true else {
                throw SpcFireSourceRejection.invalidCandidate
            }
            window = (issued, valid, expires)
            if geometry.type == "GeometryCollection", geometry.hasExplicitGeometries,
               geometry.coordinates.isEmpty, props.DN == 0,
               props.LABEL.caseInsensitiveCompare("No Areas") == .orderedSame, decoded.features.count == 1 {
                continue
            }
            guard geometry.type == "MultiPolygon", !geometry.coordinates.isEmpty,
                  [5, 8, 10].contains(props.DN), levels.insert(props.DN).inserted,
                  geometry.coordinates.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isValidFireRing) }) else {
                throw SpcFireSourceRejection.invalidCandidate
            }

            rows.append(FireRisk(
                product: "WindRH", issued: issued, expires: expires, valid: valid,
                riskLevel: props.DN, label: props.LABEL2, stroke: props.stroke, fill: props.fill,
                polygons: feature.createPolygonEntities(polyTitle: props.LABEL2)
            ))
        }
        return (window, rows)
    }

    private static func isValidFireRing(_ positions: [[Double]]) -> Bool {
        guard positions.count >= 4, positions.first == positions.last,
              positions.allSatisfy({ position in
                  position.count >= 2 && (-180...180).contains(position[0]) && (-90...90).contains(position[1])
              }) else { return false }
        let twiceArea = zip(positions, positions.dropFirst()).reduce(0.0) { area, edge in
            area + (edge.0[0] * edge.1[1] - edge.1[0] * edge.0[1])
        }
        return twiceArea != 0
    }

    private func parseProbability(from properties: GeoJSONProperties) -> ThreatProbability {
        if let parsedDouble = Double(properties.LABEL) {
            return .percent(parsedDouble)
        }

        if properties.LABEL == "SIGN" {
            let cleaned = properties.LABEL2.split(separator: "%").first?
                .trimmingCharacters(in: .whitespaces)
            if let intPercent = Int(cleaned ?? "0") {
                return .significant(intPercent)
            }
        }

        return .percent(0)
    }

    private func severeThreatLevel(for threat: ThreatType, probability: Double) -> SevereWeatherThreat {
        switch threat {
        case .wind:
            return .wind(probability: probability)
        case .hail:
            return .hail(probability: probability)
        case .tornado:
            return .tornado(probability: probability)
        case .unknown:
            return .allClear
        }
    }
}
