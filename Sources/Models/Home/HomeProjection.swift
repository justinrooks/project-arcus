//
//  HomeProjection.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import ArcusCore
import Foundation
import SwiftData

struct HomeProjectionWeatherPayload: Sendable, Codable, Equatable {
    let temperatureFahrenheit: Double
    let symbolName: String
    let conditionText: String
    let asOf: Date
    let dewPointFahrenheit: Double
    let humidity: Double
    let windSpeedMilesPerHour: Double
    let windGustMilesPerHour: Double?
    let windDirection: String
    let pressureInchesOfMercury: Double
    let pressureTrend: String
    let visibilityMeters: Double?

    init(summary: SummaryWeather) {
        temperatureFahrenheit = summary.temperature.converted(to: .fahrenheit).value
        symbolName = summary.symbolName
        conditionText = summary.conditionText
        asOf = summary.asOf
        dewPointFahrenheit = summary.dewPoint.converted(to: .fahrenheit).value
        humidity = summary.humidity
        windSpeedMilesPerHour = summary.windSpeed.converted(to: .milesPerHour).value
        windGustMilesPerHour = summary.windGust?.converted(to: .milesPerHour).value
        windDirection = summary.windDirection
        pressureInchesOfMercury = summary.pressure.converted(to: .inchesOfMercury).value
        pressureTrend = summary.pressureTrend
        visibilityMeters = summary.visibility?.converted(to: .meters).value
    }

    var summaryWeather: SummaryWeather {
        SummaryWeather(
            temperature: .init(value: temperatureFahrenheit, unit: .fahrenheit),
            symbolName: symbolName,
            conditionText: conditionText,
            asOf: asOf,
            dewPoint: .init(value: dewPointFahrenheit, unit: .fahrenheit),
            humidity: humidity,
            windSpeed: .init(value: windSpeedMilesPerHour, unit: .milesPerHour),
            windGust: windGustMilesPerHour.map { .init(value: $0, unit: .milesPerHour) },
            windDirection: windDirection,
            pressure: .init(value: pressureInchesOfMercury, unit: .inchesOfMercury),
            pressureTrend: pressureTrend,
            visibility: visibilityMeters.map { .init(value: $0, unit: .meters) }
        )
    }
}

struct HomeProjectionRecord: Sendable, Equatable {
    let id: UUID
    let projectionKey: String
    let latitude: Double
    let longitude: Double
    let h3Cell: Int64
    let countyCode: String
    let forecastZone: String?
    let fireZone: String
    var placemarkSummary: String?
    let timeZoneId: String?
    let locationTimestamp: Date
    let createdAt: Date
    let updatedAt: Date
    let lastViewedAt: Date?
    let weather: SummaryWeather?
    let stormRisk: StormRiskLevel?
    let severeRisk: SevereWeatherThreat?
    let fireRisk: FireRiskLevel?
    let activeAlerts: [AlertDTO]
    let activeMesos: [MdDTO]
    let airQuality: AirQualityCurrentResponse?
    let stormSetupCurrentResponse: StormSetupCurrentResponse?
    let stormSetup: StormSetupDTO?
    let lastHotAlertsLoadAt: Date?
    let lastSlowProductsLoadAt: Date?
    let lastWeatherLoadAt: Date?
    let lastAirQualityLoadAt: Date?
    let lastStormSetupLoadAt: Date?
    let convectiveSourceToken: String?

    init(
        id: UUID,
        projectionKey: String,
        latitude: Double,
        longitude: Double,
        h3Cell: Int64,
        countyCode: String,
        forecastZone: String?,
        fireZone: String,
        placemarkSummary: String?,
        timeZoneId: String?,
        locationTimestamp: Date,
        createdAt: Date,
        updatedAt: Date,
        lastViewedAt: Date?,
        weather: SummaryWeather?,
        stormRisk: StormRiskLevel?,
        severeRisk: SevereWeatherThreat?,
        fireRisk: FireRiskLevel?,
        activeAlerts: [AlertDTO],
        activeMesos: [MdDTO],
        lastHotAlertsLoadAt: Date?,
        lastSlowProductsLoadAt: Date?,
        lastWeatherLoadAt: Date?,
        airQuality: AirQualityCurrentResponse? = nil,
        lastAirQualityLoadAt: Date? = nil,
        stormSetupCurrentResponse: StormSetupCurrentResponse? = nil,
        stormSetup: StormSetupDTO? = nil,
        lastStormSetupLoadAt: Date? = nil,
        convectiveSourceToken: String? = nil
    ) {
        self.id = id
        self.projectionKey = projectionKey
        self.latitude = latitude
        self.longitude = longitude
        self.h3Cell = h3Cell
        self.countyCode = countyCode
        self.forecastZone = forecastZone
        self.fireZone = fireZone
        self.placemarkSummary = placemarkSummary
        self.timeZoneId = timeZoneId
        self.locationTimestamp = locationTimestamp
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastViewedAt = lastViewedAt
        self.weather = weather
        self.stormRisk = stormRisk
        self.severeRisk = severeRisk
        self.fireRisk = fireRisk
        self.activeAlerts = activeAlerts
        self.activeMesos = activeMesos
        self.airQuality = airQuality
        self.stormSetupCurrentResponse = stormSetupCurrentResponse
        self.stormSetup = stormSetup
        self.lastHotAlertsLoadAt = lastHotAlertsLoadAt
        self.lastSlowProductsLoadAt = lastSlowProductsLoadAt
        self.lastWeatherLoadAt = lastWeatherLoadAt
        self.lastAirQualityLoadAt = lastAirQualityLoadAt
        self.lastStormSetupLoadAt = lastStormSetupLoadAt
        self.convectiveSourceToken = convectiveSourceToken
    }
}

extension HomeProjectionRecord {
    var isDisplayReady: Bool {
        weather != nil ||
        stormRisk != nil ||
        severeRisk != nil ||
        fireRisk != nil ||
        lastHotAlertsLoadAt != nil
    }

    static func newestDisplayReady(in records: [HomeProjectionRecord]) -> HomeProjectionRecord? {
        records
            .filter(\.isDisplayReady)
            .max {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.projectionKey > $1.projectionKey
            }
    }

    var locationSnapshot: LocationSnapshot {
        LocationSnapshot(
            coordinates: .init(latitude: latitude, longitude: longitude),
            timestamp: locationTimestamp,
            accuracy: 0,
            placemarkSummary: placemarkSummary,
            h3Cell: h3Cell
        )
    }
}

struct HomeFireProjectionRecord: Sendable, Equatable {
    let observation: LocationSnapshot
    let revision: UUID
    let risk: FireRiskLevel?
    let acceptingProcess: UUID?

    func applies(
        to point: LocationSnapshot?, source: SPCAcceptedFire?, at time: Date,
        processID: UUID = HomeFireProjection.processID
    ) -> Bool {
        guard let point, point.hasSameObservation(as: observation), let source, source.id == revision else {
            return false
        }
        return source.isEffective(at: time, acceptingRevision: acceptingProcess == processID
            ? revision : nil)
    }
}

/// Fire can commit before regional context resolves. Keep its point evidence independent of the
/// mutable location metadata and other accepted domains on a regional Home projection.
@Model
final class HomeFireProjection {
    static let processID = UUID()

    private var latitude: Double
    private var longitude: Double
    private var observedAt: Date
    private var accuracy: Double
    private var h3Cell: Int64
    private var revision: UUID
    private var riskRawValue: Int?
    private var acceptingProcess: UUID?

    init(assessment: FirePointAssessment, h3Cell: Int64, acceptingRevision: UUID?) {
        let observation = assessment.observation
        latitude = observation.coordinates.latitude
        longitude = observation.coordinates.longitude
        observedAt = observation.timestamp
        accuracy = observation.accuracy
        self.h3Cell = h3Cell
        revision = assessment.revision
        if case .risk(let level) = assessment.result { riskRawValue = level.rawValue }
        acceptingProcess = acceptingRevision == revision ? Self.processID : nil
    }

    var record: HomeFireProjectionRecord {
        .init(
            observation: .init(
                coordinates: .init(latitude: latitude, longitude: longitude),
                timestamp: observedAt, accuracy: accuracy, h3Cell: h3Cell
            ),
            revision: revision,
            risk: riskRawValue.flatMap(FireRiskLevel.init(rawValue:)),
            acceptingProcess: acceptingProcess
        )
    }
}

@Model
final class HomeProjection {
    var id: UUID
    var projectionKey: String

    var latitude: Double
    var longitude: Double
    var h3Cell: Int64
    var countyCode: String
    var forecastZone: String?
    var fireZone: String
    var placemarkSummary: String?
    var timeZoneId: String?

    var locationTimestamp: Date
    var createdAt: Date
    var updatedAt: Date
    var lastViewedAt: Date?

    var weatherPayload: HomeProjectionWeatherPayload?
    var stormSetupCurrentResponseData: Data?
    var stormRisk: StormRiskLevel?
    var severeRiskKindRawValue: String?
    var severeRiskProbability: Double?
    var fireRisk: FireRiskLevel?
    var convectiveRiskComparisonLocationKey: String?
    var convectiveRiskComparisonSourceKey: String?
    var fireRiskComparisonLocationKey: String?
    var fireRiskComparisonSourceKey: String?
    var activeAlerts: [AlertDTO]
    var activeMesos: [MdDTO]
    var airQualityAQI: Int?
    var airQualityCategoryIdentifier: Int?
    var airQualityCategoryName: String?
    var airQualityCategoryIsPresent: Bool?
    var airQualityPrimaryPollutant: String?
    var airQualityObservedAt: Date?
    var airQualitySourceIdentifier: String?

    var lastHotAlertsLoadAt: Date?
    var lastSlowProductsLoadAt: Date?
    var lastWeatherLoadAt: Date?
    var lastAirQualityLoadAt: Date?
    var lastStormSetupLoadAt: Date?

    init(
        context: LocationContext,
        createdAt: Date = .now,
        lastViewedAt: Date? = nil
    ) {
        id = UUID()
        projectionKey = Self.projectionKey(for: context)
        latitude = context.snapshot.coordinates.latitude
        longitude = context.snapshot.coordinates.longitude
        h3Cell = context.h3Cell
        countyCode = context.grid.countyCode ?? ""
        forecastZone = context.grid.forecastZone
        fireZone = context.grid.fireZone ?? ""
        placemarkSummary = context.snapshot.placemarkSummary
        timeZoneId = context.grid.timeZoneId
        locationTimestamp = context.snapshot.timestamp
        self.createdAt = createdAt
        updatedAt = createdAt
        self.lastViewedAt = lastViewedAt
        weatherPayload = nil
        stormSetupCurrentResponseData = nil
        stormRisk = nil
        severeRiskKindRawValue = nil
        severeRiskProbability = nil
        fireRisk = nil
        convectiveRiskComparisonLocationKey = nil
        convectiveRiskComparisonSourceKey = nil
        fireRiskComparisonLocationKey = nil
        fireRiskComparisonSourceKey = nil
        activeAlerts = []
        activeMesos = []
        airQualityAQI = nil
        airQualityCategoryIdentifier = nil
        airQualityCategoryName = nil
        airQualityCategoryIsPresent = nil
        airQualityPrimaryPollutant = nil
        airQualityObservedAt = nil
        airQualitySourceIdentifier = nil
        lastHotAlertsLoadAt = nil
        lastSlowProductsLoadAt = nil
        lastWeatherLoadAt = nil
        lastAirQualityLoadAt = nil
        lastStormSetupLoadAt = nil
    }
}

extension HomeProjection {
    static func orderedProjectionsDescriptor() -> FetchDescriptor<HomeProjection> {
        FetchDescriptor<HomeProjection>(
            sortBy: [
                SortDescriptor(\.updatedAt, order: .reverse),
                SortDescriptor(\.createdAt, order: .reverse),
                SortDescriptor(\.projectionKey, order: .forward)
            ]
        )
    }

    var severeRisk: SevereWeatherThreat? {
        get {
            guard let severeRiskKindRawValue else { return nil }
            return SevereWeatherThreatStorage.decode(
                kindRawValue: severeRiskKindRawValue,
                probability: severeRiskProbability
            )
        }
        set {
            guard let newValue else {
                severeRiskKindRawValue = nil
                severeRiskProbability = nil
                return
            }

            let storage = SevereWeatherThreatStorage.encode(newValue)
            severeRiskKindRawValue = storage.kindRawValue
            severeRiskProbability = storage.probability
        }
    }

    var airQuality: AirQualityCurrentResponse? {
        guard let airQualityAQI,
              let airQualityObservedAt,
              let airQualitySourceIdentifier else {
            return nil
        }
        return AirQualityCurrentResponse(
            aqi: airQualityAQI,
            category: airQualityCategoryIsPresent == true
                ? .init(identifier: airQualityCategoryIdentifier, name: airQualityCategoryName)
                : nil,
            primaryPollutant: airQualityPrimaryPollutant,
            observedAt: airQualityObservedAt,
            sourceIdentifier: airQualitySourceIdentifier
        )
    }

    func setAirQuality(_ response: AirQualityCurrentResponse) {
        airQualityAQI = response.aqi
        airQualityCategoryIdentifier = response.category?.identifier
        airQualityCategoryName = response.category?.name
        airQualityCategoryIsPresent = response.category != nil
        airQualityPrimaryPollutant = response.primaryPollutant
        airQualityObservedAt = response.observedAt
        airQualitySourceIdentifier = response.sourceIdentifier
    }

    static func projectionKey(for context: LocationContext) -> String {
        let components = [
            "h3:\(context.h3Cell)",
            "county:\(normalizedKeyComponent(context.grid.countyCode))",
            "forecast:\(normalizedKeyComponent(context.grid.forecastZone))",
            "fire:\(normalizedKeyComponent(context.grid.fireZone))"
        ]
        return components.joined(separator: "|")
    }

    /// Risk-change notifications use the app's existing resolution-8 H3 cell as their location identity.
    /// Projection and coordinate cache keys intentionally remain independent from this contract.
    static func riskComparisonLocationKey(for context: LocationContext) -> String {
        "h3-r8:\(context.h3Cell)"
    }

    var record: HomeProjectionRecord {
        let stormSetupCurrentResponse = StormSetupCurrentResponsePersistenceCodec.decode(stormSetupCurrentResponseData)
        return HomeProjectionRecord(
            id: id,
            projectionKey: projectionKey,
            latitude: latitude,
            longitude: longitude,
            h3Cell: h3Cell,
            countyCode: countyCode,
            forecastZone: forecastZone,
            fireZone: fireZone,
            placemarkSummary: placemarkSummary,
            timeZoneId: timeZoneId,
            locationTimestamp: locationTimestamp,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastViewedAt: lastViewedAt,
            weather: weatherPayload?.summaryWeather,
            stormRisk: stormRisk,
            severeRisk: severeRisk,
            fireRisk: fireRisk,
            activeAlerts: activeAlerts,
            activeMesos: activeMesos,
            lastHotAlertsLoadAt: lastHotAlertsLoadAt,
            lastSlowProductsLoadAt: lastSlowProductsLoadAt,
            lastWeatherLoadAt: lastWeatherLoadAt,
            airQuality: airQuality,
            lastAirQualityLoadAt: lastAirQualityLoadAt,
            stormSetupCurrentResponse: stormSetupCurrentResponse,
            stormSetup: stormSetupCurrentResponse.map(StormSetupDTO.init(response:)),
            lastStormSetupLoadAt: lastStormSetupLoadAt,
            convectiveSourceToken: RiskComparisonBaselineState.observedSourceKey(
                from: convectiveRiskComparisonSourceKey
            )
        )
    }

    func updateLocationContext(_ context: LocationContext, touchedAt: Date, viewedAt: Date? = nil) {
        latitude = context.snapshot.coordinates.latitude
        longitude = context.snapshot.coordinates.longitude
        h3Cell = context.h3Cell
        countyCode = context.grid.countyCode ?? ""
        forecastZone = context.grid.forecastZone
        fireZone = context.grid.fireZone ?? ""
        placemarkSummary = context.snapshot.placemarkSummary
        timeZoneId = context.grid.timeZoneId
        locationTimestamp = context.snapshot.timestamp
        updatedAt = touchedAt
        if let viewedAt {
            lastViewedAt = viewedAt
        }
    }

    private static func normalizedKeyComponent(_ value: String?) -> String {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return "_"
        }
        return trimmed.uppercased()
    }
}

enum StormSetupCurrentResponsePersistenceCodec {
    static func encode(_ response: StormSetupCurrentResponse) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(response)
    }

    static func decode(_ data: Data?) -> StormSetupCurrentResponse? {
        guard let data else {
            return nil
        }
        return try? DecoderFactory.iso8601.decode(StormSetupCurrentResponse.self, from: data)
    }
}
