import Foundation
import Testing
@testable import SkyAware

@Suite("WidgetSnapshot")
struct WidgetSnapshotTests {
    @Test("accessory availability preserves per-risk, snapshot, quiet, and elevated states")
    func accessoryAvailability_preservesRiskStateMatrix() {
        let quiet = WidgetRiskDisplayState(label: "No Active Threats", severity: 0)
        let elevatedStorm = WidgetRiskDisplayState(label: "Enhanced Risk", severity: 4)
        let elevatedSevere = WidgetRiskDisplayState(label: "Tornado", severity: 3)

        let stormMissing = accessorySnapshot(storm: .placeholder, severe: quiet)
        #expect(stormMissing.isUnavailableForAccessoryRisk(stormMissing.stormRisk))
        #expect(stormMissing.isUnavailableForAccessoryRisk(stormMissing.severeRisk) == false)

        let severeMissing = accessorySnapshot(storm: elevatedStorm, severe: .placeholder)
        #expect(severeMissing.isUnavailableForAccessoryRisk(severeMissing.stormRisk) == false)
        #expect(severeMissing.isUnavailableForAccessoryRisk(severeMissing.severeRisk))

        let globallyUnavailable = accessorySnapshot(
            storm: elevatedStorm,
            severe: elevatedSevere,
            availability: .unavailable(message: WidgetSnapshot.unavailableMessage)
        )
        #expect(globallyUnavailable.isUnavailableForAccessoryRisk(globallyUnavailable.stormRisk))
        #expect(globallyUnavailable.isUnavailableForAccessoryRisk(globallyUnavailable.severeRisk))

        let acceptedQuiet = accessorySnapshot(storm: quiet, severe: quiet)
        #expect(acceptedQuiet.isUnavailableForAccessoryRisk(acceptedQuiet.stormRisk) == false)
        #expect(acceptedQuiet.isUnavailableForAccessoryRisk(acceptedQuiet.severeRisk) == false)

        let elevated = accessorySnapshot(storm: elevatedStorm, severe: elevatedSevere)
        #expect(elevated.isUnavailableForAccessoryRisk(elevated.stormRisk) == false)
        #expect(elevated.isUnavailableForAccessoryRisk(elevated.severeRisk) == false)
    }

    private func accessorySnapshot(
        storm: WidgetRiskDisplayState,
        severe: WidgetRiskDisplayState,
        availability: WidgetAvailabilityState = .available
    ) -> WidgetSnapshot {
        WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: storm,
            severeRisk: severe,
            selectedAlert: nil,
            hiddenAlertCount: 0,
            freshness: .from(timestamp: iso("2026-05-01T11:55:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: availability
        )
    }

    @Test("encodes and decodes snapshot deterministically")
    func encodeDecode_roundTrip() throws {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .init(label: "Slight Risk", severity: 3),
            severeRisk: .init(label: "Tornado", severity: 3),
            fireRisk: .init(label: "Extreme Fire Risk", severity: 10),
            selectedAlert: .init(
                title: "Tornado Warning",
                typeLabel: "Warning",
                severity: 3,
                issuedAt: iso("2026-05-01T11:58:00Z")
            ),
            activeAlerts: [
                .init(
                    title: "Tornado Warning",
                    typeLabel: "Warning",
                    severity: 3,
                    issuedAt: iso("2026-05-01T11:58:00Z")
                )
            ],
            hiddenAlertCount: 2,
            freshness: .from(
                timestamp: iso("2026-05-01T11:55:00Z"),
                now: iso("2026-05-01T12:00:00Z")
            ),
            availability: .available,
            destination: .summary
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        let data = try encoder.encode(snapshot)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(WidgetSnapshot.self, from: data)
        #expect(decoded == snapshot)

        let reEncoded = try encoder.encode(decoded)
        #expect(String(decoding: data, as: UTF8.self) == String(decoding: reEncoded, as: UTF8.self))
    }

@Test("decodes legacy snapshot without fire risk")
func decodesLegacySnapshot_withoutFireRisk() throws {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .init(label: "Slight Risk", severity: 3),
            severeRisk: .init(label: "Tornado", severity: 3),
            fireRisk: .init(label: "Critical Fire Risk", severity: 8),
            selectedAlert: nil,
            hiddenAlertCount: 0,
            freshness: .from(timestamp: iso("2026-05-01T11:55:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: .available
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try #require(JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
        var legacyPayload = payload
        legacyPayload.removeValue(forKey: "fireRisk")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            WidgetSnapshot.self,
            from: JSONSerialization.data(withJSONObject: legacyPayload)
        )

        #expect(decoded.fireRisk == nil)
        #expect(decoded.stormRisk == snapshot.stormRisk)
        #expect(decoded.severeRisk == snapshot.severeRisk)
    }

    @Test("A legacy Fire quiet value decodes but is unavailable at presentation")
    func legacyFireWithoutProof() throws {
        let now = iso("2026-05-01T12:00:00Z")
        let legacy = WidgetSnapshot(
            generatedAt: now, stormRisk: .placeholder, severeRisk: .placeholder,
            fireRisk: .init(label: "No Elevated Fire Risk", severity: 0),
            selectedAlert: nil, hiddenAlertCount: 0, freshness: .from(timestamp: now, now: now),
            availability: .available
        )
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
        #expect(decoded.fireRisk?.severity == 0)
        #expect(decoded.normalizedForWidgetPresentation(at: now).fireRisk == nil)
    }

    @Test("decodes legacy snapshot without alert freshness")
    func decodesLegacySnapshot_withoutAlertFreshness() throws {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .init(label: "Slight Risk", severity: 3),
            severeRisk: .init(label: "Tornado", severity: 3),
            selectedAlert: nil,
            hiddenAlertCount: 0,
            freshness: .from(timestamp: iso("2026-05-01T11:55:00Z"), now: iso("2026-05-01T12:00:00Z")),
            alertFreshness: .from(timestamp: iso("2026-05-01T11:59:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: .available
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let currentPayload = try #require(JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
        var legacyPayload = currentPayload
        legacyPayload.removeValue(forKey: "alertFreshness")

        let legacyData = try JSONSerialization.data(withJSONObject: legacyPayload)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WidgetSnapshot.self, from: legacyData)

        #expect(decoded.freshness == snapshot.freshness)
        #expect(decoded.alertFreshness == nil)
    }

    @Test("decodes legacy snapshot without active alert collection")
    func decodesLegacySnapshot_withoutActiveAlerts() throws {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .init(label: "Slight Risk", severity: 3),
            severeRisk: .init(label: "Tornado", severity: 3),
            selectedAlert: .init(
                title: "Tornado Warning",
                typeLabel: "Warning",
                severity: 5,
                issuedAt: iso("2026-05-01T11:58:00Z")
            ),
            activeAlerts: [
                .init(
                    title: "Tornado Warning",
                    typeLabel: "Warning",
                    severity: 5,
                    issuedAt: iso("2026-05-01T11:58:00Z")
                )
            ],
            hiddenAlertCount: 3,
            freshness: .from(timestamp: iso("2026-05-01T11:55:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: .available
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let currentPayload = try #require(JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
        var legacyPayload = currentPayload
        legacyPayload.removeValue(forKey: "activeAlerts")

        let legacyData = try JSONSerialization.data(withJSONObject: legacyPayload)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WidgetSnapshot.self, from: legacyData)

        #expect(decoded.selectedAlert == snapshot.selectedAlert)
        #expect(decoded.activeAlerts == [snapshot.selectedAlert].compactMap { $0 })
        #expect(decoded.hiddenAlertCount == 3)
        #expect(decoded.knownActiveAlertCount == 4)
        let visibleAlerts = WidgetLargeAlertPresentation.visibleAlerts(
            from: decoded.activeAlerts,
            isAccessibilitySize: false
        )
        #expect(WidgetLargeAlertPresentation.overflowCount(
            knownAlertCount: decoded.knownActiveAlertCount,
            visibleAlertCount: visibleAlerts.count
        ) == 3)
    }

    @Test("known active alert count preserves legacy hidden alerts")
    func knownActiveAlertCount_preservesLegacyHiddenAlerts() {
        let selectedAlert = WidgetSelectedAlertRowDisplayState(
            title: "Tornado Warning",
            typeLabel: "Warning",
            severity: 5,
            issuedAt: iso("2026-05-01T11:58:00Z")
        )
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .placeholder,
            severeRisk: .placeholder,
            selectedAlert: selectedAlert,
            activeAlerts: [selectedAlert],
            hiddenAlertCount: 3,
            freshness: .from(timestamp: iso("2026-05-01T12:00:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: .available
        )

        #expect(snapshot.knownActiveAlertCount == 4)
    }

    @Test("known active alert count keeps current ordered collection authoritative")
    func knownActiveAlertCount_prefersCurrentCollection() {
        let alerts = (1...5).map {
            WidgetSelectedAlertRowDisplayState(
                title: "Alert \($0)",
                typeLabel: "Warning",
                severity: 1,
                issuedAt: nil
            )
        }
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .placeholder,
            severeRisk: .placeholder,
            selectedAlert: alerts.first,
            activeAlerts: alerts,
            hiddenAlertCount: 4,
            freshness: .from(timestamp: iso("2026-05-01T12:00:00Z"), now: iso("2026-05-01T12:00:00Z")),
            availability: .available
        )

        #expect(snapshot.knownActiveAlertCount == 5)
    }

    @Test("large alert presentation mirrors regular and accessibility capacities")
    func largeAlertPresentation_usesVisiblePrefixForOverflow() {
        let alerts = (1...5).map {
            WidgetSelectedAlertRowDisplayState(
                title: "Alert \($0)",
                typeLabel: "Warning",
                severity: 1,
                issuedAt: nil
            )
        }

        let regular = WidgetLargeAlertPresentation.visibleAlerts(
            from: alerts,
            isAccessibilitySize: false
        )
        let accessibility = WidgetLargeAlertPresentation.visibleAlerts(
            from: alerts,
            isAccessibilitySize: true
        )

        #expect(regular.map(\.title) == ["Alert 1", "Alert 2", "Alert 3"])
        #expect(accessibility.map(\.title) == ["Alert 1"])
        #expect(WidgetLargeAlertPresentation.overflowCount(
            knownAlertCount: alerts.count,
            visibleAlertCount: regular.count
        ) == 2)
        #expect(WidgetLargeAlertPresentation.overflowCount(
            knownAlertCount: alerts.count,
            visibleAlertCount: accessibility.count
        ) == 4)
    }

    @Test("stale threshold marks snapshots stale at 30 minutes")
    func staleThreshold_isThirtyMinutes() {
        let updatedAt = iso("2026-05-01T10:00:00Z")

        let justBefore = WidgetFreshnessState.from(
            timestamp: updatedAt,
            now: iso("2026-05-01T10:29:59Z")
        )
        #expect(justBefore.state == .fresh)

        let atThreshold = WidgetFreshnessState.from(
            timestamp: updatedAt,
            now: iso("2026-05-01T10:30:00Z")
        )
        #expect(atThreshold.state == .stale)

        #expect(atThreshold.isStale(at: iso("2026-05-01T10:35:00Z")))
    }

    @Test("unavailable snapshot provides fallback state and copy")
    func unavailableSnapshot_defaults() {
        let snapshot = WidgetSnapshot.unavailable(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            timestamp: iso("2026-05-01T11:40:00Z")
        )

        #expect(snapshot.selectedAlert == nil)
        #expect(snapshot.hiddenAlertCount == 0)
        #expect(snapshot.destination == .summary)
        #expect(snapshot.freshness.state == .unavailable)

        if case .unavailable(let message) = snapshot.availability {
            #expect(message == WidgetSnapshot.unavailableMessage)
        } else {
            Issue.record("Expected unavailable availability state")
        }
    }

    @Test("normalization removes expired alerts and promotes the next active alert")
    func normalizedForWidgetPresentation_removesExpiredAlerts() {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T11:20:00Z"),
            stormRisk: .init(label: "Enhanced Risk", severity: 4),
            severeRisk: .init(label: "Tornado", severity: 3),
            selectedAlert: .init(
                title: "Tornado Warning",
                typeLabel: "Tornado Warning",
                severity: 5,
                issuedAt: iso("2026-05-01T10:55:00Z"),
                validEnd: iso("2026-05-01T11:50:00Z")
            ),
            activeAlerts: [
                .init(
                    title: "Tornado Warning",
                    typeLabel: "Warning",
                    severity: 5,
                    issuedAt: iso("2026-05-01T10:55:00Z"),
                    validEnd: iso("2026-05-01T11:50:00Z")
                ),
                .init(
                    title: "Tornado Watch",
                    typeLabel: "Watch",
                    severity: 1,
                    issuedAt: iso("2026-05-01T11:30:00Z"),
                    validEnd: iso("2026-05-01T12:30:00Z")
                ),
                .init(
                    title: "Meso 2001",
                    typeLabel: "Mesoscale Discussion",
                    severity: 2,
                    issuedAt: iso("2026-05-01T11:20:00Z"),
                    validEnd: iso("2026-05-01T11:55:00Z")
                )
            ],
            hiddenAlertCount: 2,
            freshness: .from(
                timestamp: iso("2026-05-01T03:00:00Z"),
                now: iso("2026-05-01T11:25:00Z")
            ),
            availability: .available
        )

        let normalized = snapshot.normalizedForWidgetPresentation(at: iso("2026-05-01T12:00:00Z"))

        #expect(normalized.freshness.state == .stale)
        #expect(normalized.selectedAlert?.title == "Tornado Watch")
        #expect(normalized.activeAlerts.map(\.title) == ["Tornado Watch"])
        #expect(normalized.hiddenAlertCount == 0)
    }

    @Test("normalization promotes an active alert beyond the large widget's likely visible capacity")
    func normalizedForWidgetPresentation_promotesOverflowAlert() {
        let now = iso("2026-05-01T12:00:00Z")
        let alerts = (1...6).map { index in
            WidgetSelectedAlertRowDisplayState(
                title: "Alert \(index)",
                typeLabel: index <= 5 ? "Warning" : "Watch",
                severity: 1,
                issuedAt: now.addingTimeInterval(TimeInterval(-index)),
                validEnd: index <= 5 ? now.addingTimeInterval(-1) : now.addingTimeInterval(60 * 60)
            )
        }
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            stormRisk: .placeholder,
            severeRisk: .placeholder,
            selectedAlert: alerts.first,
            activeAlerts: alerts,
            hiddenAlertCount: 5,
            freshness: .from(timestamp: now, now: now),
            availability: .available
        )

        let normalized = snapshot.normalizedForWidgetPresentation(at: now)

        #expect(normalized.selectedAlert?.title == "Alert 6")
        #expect(normalized.activeAlerts.map(\.title) == ["Alert 6"])
        #expect(normalized.hiddenAlertCount == 0)
    }

    @Test("encoded payload is derived and privacy-safe")
    func encodedPayload_isDerivedOnly() throws {
        let snapshot = WidgetSnapshot(
            generatedAt: iso("2026-05-01T12:00:00Z"),
            stormRisk: .init(label: "Slight Risk", severity: 3),
            severeRisk: .init(label: "Tornado", severity: 3),
            selectedAlert: .init(
                title: "Tornado Warning",
                typeLabel: "Warning",
                severity: 3,
                issuedAt: iso("2026-05-01T11:58:00Z")
            ),
            hiddenAlertCount: 1,
            freshness: .from(
                timestamp: iso("2026-05-01T11:40:00Z"),
                now: iso("2026-05-01T12:00:00Z")
            ),
            availability: .available
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)

        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let allowedTopLevelKeys: Set<String> = [
            "generatedAt",
            "stormRisk",
            "severeRisk",
            "selectedAlert",
            "activeAlerts",
            "hiddenAlertCount",
            "freshness",
            "availability",
            "destination"
        ]

        #expect(Set(json.keys) == allowedTopLevelKeys)

        #expect(json["location"] == nil)
        #expect(json["token"] == nil)
        #expect(json["payload"] == nil)
    }
    @Test("risk supporting summaries preserve canonical wording and placeholders")
    func riskSupportingSummaries_preserveCanonicalWording() {
        let stormSummaries = [
            "No severe storms expected",
            "Chance of thunderstorms",
            "Low risk, but some stronger storms possible",
            "Chance for a few strong storms",
            "Several severe storms are possible",
            "Widespread severe storms expected",
            "Severe outbreak likely — stay alert"
        ]
        for (severity, summary) in stormSummaries.enumerated() {
            #expect(WidgetRiskDisplayState(label: "risk", severity: severity).stormSupportingSummary == summary)
        }
        #expect(WidgetRiskDisplayState(label: "risk", severity: 7).stormSupportingSummary == nil)
        #expect(WidgetRiskDisplayState.placeholder.stormSupportingSummary == nil)

        let severeSummaries = [
            "No severe threats expected",
            "Damaging wind possible",
            "1 in or larger hail possible",
            "Tornadoes are possible"
        ]
        for (severity, summary) in severeSummaries.enumerated() {
            #expect(WidgetRiskDisplayState(label: "risk", severity: severity).severeSupportingSummary == summary)
        }
        #expect(WidgetRiskDisplayState(label: "risk", severity: 4).severeSupportingSummary == nil)
        #expect(WidgetRiskDisplayState.placeholder.severeSupportingSummary == nil)
    }
}

private func iso(_ value: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value)!
}

@Suite("Widget snapshot relevance")
struct WidgetSnapshotRelevanceTests {
    private let now = Date(timeIntervalSince1970: 1_777_700_000)

    @Test("quiet and unavailable snapshots remain neutral")
    func quietAndUnavailable_areNeutral() {
        #expect(WidgetSnapshotRelevancePolicy.relevance(for: makeSnapshot(), now: now) == nil)
        #expect(WidgetSnapshotRelevancePolicy.relevance(for: .unavailable(generatedAt: now), now: now) == nil)
    }

    @Test("alert classes follow warning, watch, mesoscale precedence")
    func alertClasses_haveDescendingScores() {
        let warning = relevance(alertType: "Warning")
        let watch = relevance(alertType: "Watch")
        let mesoscale = relevance(alertType: "Mesoscale Discussion")

        #expect(warning.score > watch.score)
        #expect(watch.score > mesoscale.score)
    }

    @Test("elevated risk is relevant but remains below active alerts")
    func elevatedRisk_staysBelowAlerts() {
        let storm = WidgetSnapshotRelevancePolicy.relevance(for: makeSnapshot(stormSeverity: 6), now: now)
        let severe = WidgetSnapshotRelevancePolicy.relevance(for: makeSnapshot(severeSeverity: 3), now: now)
        let warning = relevance(alertType: "Warning")
        let mesoscale = relevance(alertType: "Mesoscale Discussion")

        #expect(storm?.score ?? 0 > 0)
        #expect(severe?.score ?? 0 > 0)
        #expect((storm?.score ?? .greatestFiniteMagnitude) < mesoscale.score)
        #expect((severe?.score ?? .greatestFiniteMagnitude) < mesoscale.score)
        #expect((storm?.score ?? .greatestFiniteMagnitude) < warning.score)
        #expect((severe?.score ?? .greatestFiniteMagnitude) < warning.score)
    }

    @Test("risk-only relevance ignores alerts and the other risk domain")
    func riskOnlyRelevance_isScopedToVisibleRisk() {
        let snapshot = makeSnapshot(
            alertType: "Tornado Warning",
            stormSeverity: 0,
            severeSeverity: 3
        )

        #expect(WidgetSnapshotRelevancePolicy.relevance(
            for: snapshot,
            surface: .stormRisk,
            now: now
        ) == nil)
        #expect(WidgetSnapshotRelevancePolicy.relevance(
            for: snapshot,
            surface: .severeRisk,
            now: now
        )?.score == 40)
    }

    @Test("risk relevance uses the slow-product freshness cadence")
    func riskRelevance_usesEightHourCadence() {
        let snapshot = makeSnapshot(
            stormSeverity: 3,
            timestamp: now.addingTimeInterval(-31 * 60)
        )

        #expect(WidgetSnapshotRelevancePolicy.relevance(
            for: snapshot,
            surface: .stormRisk,
            now: now
        ) != nil)
        #expect(WidgetSnapshotRelevancePolicy.relevance(
            for: makeSnapshot(stormSeverity: 3, timestamp: now.addingTimeInterval(-8 * 60 * 60)),
            surface: .stormRisk,
            now: now
        ) == nil)
    }

    @Test("combined relevance uses alert freshness independently from risk freshness")
    func combinedRelevance_usesDomainSpecificFreshness() {
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            stormRisk: .init(label: "Enhanced Risk", severity: 4),
            severeRisk: .init(label: "Threat", severity: 0),
            selectedAlert: .init(title: "Tornado Warning", typeLabel: "Warning", severity: 5, issuedAt: now),
            hiddenAlertCount: 0,
            freshness: .init(timestamp: now, state: .fresh),
            alertFreshness: .init(timestamp: now.addingTimeInterval(-WidgetFreshnessState.staleThreshold), state: .stale),
            availability: .available
        )

        let relevance = WidgetSnapshotRelevancePolicy.relevance(for: snapshot, now: now)
        #expect(relevance?.score == 30)
    }

    @Test("stale and expired states have no relevance")
    func staleAndExpired_haveNoRelevance() {
        let stale = makeSnapshot(freshness: .stale)
        let expired = makeSnapshot(alertType: "Warning", validEnd: now.addingTimeInterval(-1))

        #expect(WidgetSnapshotRelevancePolicy.relevance(for: stale, now: now) == nil)
        #expect(WidgetSnapshotRelevancePolicy.relevance(for: expired, now: now) == nil)
    }

    @Test("relevance duration is bounded by freshness and alert validity")
    func duration_isBounded() {
        let snapshot = makeSnapshot(
            alertType: "Warning",
            validEnd: now.addingTimeInterval(120),
            timestamp: now.addingTimeInterval(-60)
        )

        #expect(WidgetSnapshotRelevancePolicy.relevance(for: snapshot, now: now)?.duration == 120)
    }

    private func relevance(alertType: String) -> WidgetSnapshotRelevance {
        WidgetSnapshotRelevancePolicy.relevance(for: makeSnapshot(alertType: alertType), now: now)!
    }

    private func makeSnapshot(
        alertType: String? = nil,
        validEnd: Date? = nil,
        stormSeverity: Int = 0,
        severeSeverity: Int = 0,
        freshness: WidgetFreshnessState.State = .fresh,
        timestamp: Date? = nil
    ) -> WidgetSnapshot {
        WidgetSnapshot(
            generatedAt: now,
            stormRisk: .init(label: "Risk", severity: stormSeverity),
            severeRisk: .init(label: "Threat", severity: severeSeverity),
            selectedAlert: alertType.map {
                .init(
                    title: $0,
                    typeLabel: $0,
                    severity: 1,
                    issuedAt: now,
                    validEnd: validEnd ?? now.addingTimeInterval(60 * 60)
                )
            },
            hiddenAlertCount: 0,
            freshness: .init(timestamp: timestamp ?? now, state: freshness),
            alertFreshness: alertType.map { _ in .init(timestamp: now, state: freshness) },
            availability: .available
        )
    }
}

@Suite("WidgetCombinedTimeline")
struct WidgetCombinedTimelineTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("one timeline promotes warning to watch to empty and recomputes relevance")
    func expirationTransitions() {
        let warning = alert("Warning", end: 60)
        let watch = alert("Watch", end: 1_200)
        let accepted = snapshot([warning, watch])
        let states = WidgetCombinedTimeline.states(for: accepted, now: now)

        #expect(states.map { $0.date.timeIntervalSince(now) } == [0, 300, 1_200])
        #expect(states.map { $0.snapshot.selectedAlert?.typeLabel } == ["Warning", "Watch", nil])
        #expect(states.map { $0.snapshot.knownActiveAlertCount } == [2, 1, 0])
        #expect(states.map { $0.snapshot.hiddenAlertCount } == [1, 0, 0])
        #expect(states.map { $0.relevance?.score } == [100, 75, nil])
        #expect(states.map { $0.relevance?.duration } == [60, 900, nil])
        #expect(accepted.activeAlerts == [warning, watch])
        #expect(accepted.selectedAlert == warning)
        assertCoherent(states, accepted: accepted)
    }

    @Test("simultaneous and nearby boundaries coalesce without early removal")
    func nearbyBoundaries() {
        let accepted = snapshot([
            alert("Warning", end: 60), alert("Warning", end: 60),
            alert("Watch", end: 301), alert("Watch", end: 302), alert("Watch", end: 700)
        ])
        let states = WidgetCombinedTimeline.states(for: accepted, now: now)
        #expect(states.map { $0.date.timeIntervalSince(now) } == [0, 300, 600, 900])
        #expect(states.map { $0.snapshot.knownActiveAlertCount } == [5, 3, 1, 0])
        assertCoherent(states, accepted: accepted)
    }

    @Test("an alert outside large-widget capacity eventually becomes primary")
    func overflowPromotion() {
        let alerts = (1...5).map { alert("Watch", end: Double($0 * 300)) }
        let accepted = snapshot(alerts)
        let states = WidgetCombinedTimeline.states(for: accepted, now: now)
        let initialVisible = WidgetLargeAlertPresentation.visibleAlerts(from: states[0].snapshot.activeAlerts,
                                                                       isAccessibilitySize: false)
        #expect(initialVisible.count == 3)
        #expect(WidgetLargeAlertPresentation.overflowCount(knownAlertCount: 5, visibleAlertCount: 3) == 2)
        #expect(states[4].snapshot.selectedAlert == alerts[4])
        #expect(states[4].snapshot.knownActiveAlertCount == 1)
        #expect(states.last?.snapshot.selectedAlert == nil)
        assertCoherent(states, accepted: accepted)
    }

    @Test("entry cap retains the final known expiration even beyond passive refresh")
    func boundedTail() {
        let accepted = snapshot((1...100).map { alert("Watch", end: Double($0 * 600)) })
        let states = WidgetCombinedTimeline.states(for: accepted, now: now)
        #expect(states.count == WidgetCombinedTimeline.maximumEntryCount)
        #expect(states.last?.date == now.addingTimeInterval(60_000))
        #expect(states.last?.snapshot.activeAlerts.isEmpty == true)
        #expect(states.last?.relevance == nil)
        assertCoherent(states, accepted: accepted)
    }

    @Test("Fire keeps its exact expiry at the entry cap without dropping valid alerts")
    func fireExpiryAtEntryCap() throws {
        let expiry = now + 625
        let alerts = (1...100).map { alert("Watch", end: Double($0 * 600)) }
        let accepted = snapshot(alerts, fireSource: .init(
            revision: UUID(), observedAt: now, locationSummary: "Bennett, CO", acceptedAt: now,
            issuedAt: now - 60, validFrom: now - 60, expiresAt: expiry
        ))
        let states = WidgetCombinedTimeline.states(for: accepted, now: now)
        let transition = try #require(states.first { $0.date == expiry })
        #expect(states.count == WidgetCombinedTimeline.maximumEntryCount)
        #expect(states.first?.snapshot.fireRisk?.severity == 8)
        #expect(transition.snapshot.fireRisk == nil)
        #expect(transition.snapshot.activeAlerts == Array(alerts.dropFirst()))
        #expect(states.last?.date == now + 60_000)
        #expect(states.last?.snapshot.activeAlerts.isEmpty == true)
    }

    @Test("empty, unavailable and legacy snapshots do not invent expiration dates")
    func fallbackStates() {
        let legacy = WidgetSnapshot(
            generatedAt: now, stormRisk: .placeholder, severeRisk: .placeholder,
            selectedAlert: alert("Warning", end: nil), hiddenAlertCount: 2,
            freshness: .init(timestamp: nil, state: .unavailable), availability: .available
        )
        for accepted in [snapshot([]), legacy, WidgetSnapshot.unavailable(generatedAt: now)] {
            let states = WidgetCombinedTimeline.states(for: accepted, now: now)
            #expect(states.count == 1)
            #expect(states.first?.snapshot == accepted.normalizedForWidgetPresentation(at: now))
            #expect(states.first?.relevance == nil)
        }
        let legacyWithEnd = WidgetSnapshot(
            generatedAt: now, stormRisk: .placeholder, severeRisk: .placeholder,
            selectedAlert: alert("Warning", end: 600), hiddenAlertCount: 2,
            freshness: .init(timestamp: now, state: .fresh), availability: .available
        )
        let states = WidgetCombinedTimeline.states(for: legacyWithEnd, now: now)
        #expect(states.count == 2)
        #expect(states.last?.snapshot.knownActiveAlertCount == 0)
    }

    private func assertCoherent(_ states: [WidgetCombinedTimeline.State], accepted: WidgetSnapshot) {
        for (index, state) in states.enumerated() {
            let expected = accepted.activeAlerts.filter { ($0.validEnd ?? .distantFuture) > state.date }
            #expect(state.snapshot.activeAlerts == expected)
            #expect(state.snapshot.selectedAlert == expected.first)
            #expect(state.snapshot.hiddenAlertCount == max(0, expected.count - 1))
            #expect(state.snapshot.freshness == accepted.normalizedForWidgetPresentation(at: state.date).freshness)
            if index > 0 {
                #expect(state.date.timeIntervalSince(states[index - 1].date) >= 300)
            }
        }
    }

    private func alert(_ type: String, end: TimeInterval?) -> WidgetSelectedAlertRowDisplayState {
        .init(title: type, typeLabel: type, severity: 1, issuedAt: now,
              validEnd: end.map { now.addingTimeInterval($0) })
    }

    private func snapshot(
        _ alerts: [WidgetSelectedAlertRowDisplayState], fireSource: PublishedFireSource? = nil
    ) -> WidgetSnapshot {
        WidgetSnapshot(
            generatedAt: now, stormRisk: .init(label: "No Risk", severity: 0),
            severeRisk: .init(label: "No Threat", severity: 0),
            fireRisk: fireSource.map { _ in .init(label: "Critical Fire Risk", severity: 8) },
            fireSource: fireSource, selectedAlert: alerts.first,
            activeAlerts: alerts, hiddenAlertCount: max(0, alerts.count - 1),
            freshness: .init(timestamp: now, state: .fresh),
            alertFreshness: .init(timestamp: now, state: .fresh), availability: .available
        )
    }
}
