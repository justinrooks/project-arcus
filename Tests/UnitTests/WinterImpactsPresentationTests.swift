import Foundation
import SwiftUI
import Testing
@testable import SkyAware

struct WinterImpactsPresentationTests {
    private let start = Date(timeIntervalSince1970: 1_800_012_345)
    private let location = WSSIAcceptedAssessment.Location(
        point: .init(latitude: 39, longitude: -105), h3Cell: 1, observedAt: .distantPast
    )

    @Test(.timeLimit(.minutes(1))) @MainActor
    func winterOutlookShowsOnlyAnApplicablePendingAssessment() async {
        let point = WSSIAcceptedAssessment.Location(point: location.point, h3Cell: location.h3Cell, observedAt: start)
        let moved = WSSIAcceptedAssessment.Location(
            point: .init(latitude: 39.00001, longitude: -105), h3Cell: point.h3Cell, observedAt: start + 1
        )
        let matching = WSSIAcceptedAssessment(
            location: moved, periods: [period(1, .overallImpact, .match(.moderate))], refreshStatus: .notAttempted
        )
        var current: WSSIAcceptedAssessment.Location? = point
        var accepted: WSSIAcceptedAssessment?
        var read: TodayWinterImpactsInputs.AssessmentRead?
        var enabled = true
        var failedPoint: WSSIAcceptedAssessment.Location?
        let inputs = TodayWinterImpactsInputs(
            accepted: .init(get: { accepted }, set: { accepted = $0 }),
            refreshActive: .constant(false), locationAt: { _ in current },
            locationExpiry: { nil }, isEnabled: { enabled },
            assessmentRead: .init(get: { read }, set: { read = $0 }),
            failedAssessmentPoint: .init(get: { failedPoint }, set: { failedPoint = $0 })
        )
        let now = start + 1
        func title() -> String {
            String(localized: inputs.emptyOutlookTitle(inputs.projection(at: now), at: now))
        }
        func isPending() -> Bool { inputs.isAssessmentPending(inputs.projection(at: now), at: now) }
        #expect(title() == "Forecast unavailable")
        #expect(isPending())
        let firstGate = SyncGate()
        let first = Task {
            await inputs.whileAssessing(point) {
                await firstGate.suspend()
                return nil
            }
        }
        await firstGate.waitUntilSuspended()
        #expect(title() == "Assessing winter impacts…")
        #expect(inputs.projection(at: now).railDay(winterOwnsHero: false) == nil)
        #expect(inputs.projection(at: now).heroDay == nil)
        current = nil
        #expect(title() == "Unavailable for this location")
        #expect(!isPending())
        current = moved
        #expect(title() == "Forecast unavailable")

        let nextGate = SyncGate()
        let replacement = Task {
            await inputs.whileAssessing(moved) {
                await nextGate.suspend()
                return matching
            }
        }
        await nextGate.waitUntilSuspended()
        await firstGate.release()
        _ = await first.value
        #expect(title() == "Assessing winter impacts…")
        enabled = false
        #expect(title() == "Winter Impacts is off")
        #expect(!isPending())
        enabled = true
        await nextGate.release()
        accepted = await replacement.value
        #expect(inputs.projection(at: now).railDay(winterOwnsHero: false) != nil)
        #expect(title() != "Assessing winter impacts…")
        #expect(!isPending())
        accepted = nil
        _ = await inputs.whileAssessing(moved) { nil }
        #expect(title() == "Forecast unavailable")
        #expect(isPending(), "A held read is not a terminal result or a forecast of no impact.")
        failedPoint = moved
        #expect(!isPending())
        current = point
        #expect(isPending(), "A different observation does not inherit the old read failure.")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
    func heldRetryRetiresFailureForTheSameObservation(succeeds: Bool) async {
        enum ReadError: Error { case unavailable }

        let point = WSSIAcceptedAssessment.Location(point: location.point, h3Cell: location.h3Cell, observedAt: start)
        let matching = WSSIAcceptedAssessment(
            location: point, periods: [period(1, .overallImpact, .match(.moderate))], refreshStatus: .notAttempted
        )
        var accepted: WSSIAcceptedAssessment?
        var read: TodayWinterImpactsInputs.AssessmentRead?
        var failedPoint: WSSIAcceptedAssessment.Location?
        let inputs = TodayWinterImpactsInputs(
            accepted: .init(get: { accepted }, set: { accepted = $0 }),
            refreshActive: .constant(false), locationAt: { _ in point }, locationExpiry: { nil },
            isEnabled: { true }, assessmentRead: .init(get: { read }, set: { read = $0 }),
            failedAssessmentPoint: .init(get: { failedPoint }, set: { failedPoint = $0 })
        )
        func assess(_ result: () async throws -> WSSIAcceptedAssessment?) async {
            do {
                if let update = try await inputs.whileAssessing(point, read: result) { accepted = update }
            } catch {
                failedPoint = point
            }
        }
        func primary() -> SummaryAwarenessPrimaryState {
            let winter = inputs.projection(at: start)
            return PrimaryAwarenessPanel(
                stormRisk: .allClear, severeRisk: .allClear, fireRisk: .clear, alerts: [],
                todayContentState: .current, resolutionState: .init(), showsOfflineToken: false,
                onOpenMapLayer: { _ in }, onOpenAlerts: {},
                winter: .init(projection: winter, refreshActive: false, time: start, timeZone: nil,
                              openDetail: { _ in }, isAssessmentPending: inputs.isAssessmentPending(winter, at: start))
            ).primaryState
        }

        await assess { throw ReadError.unavailable }
        #expect(primary() == .quiet)

        let gate = SyncGate()
        let heldRetry = Task {
            await assess {
                await gate.suspend()
                return nil
            }
        }
        await gate.waitUntilSuspended()
        #expect(primary().title == "Local Assessment")
        await gate.release()
        await heldRetry.value
        #expect(primary().title == "Local Assessment", "A held retry cannot reinstate the prior terminal failure.")

        await assess {
            if succeeds { return matching }
            throw ReadError.unavailable
        }
        #expect(primary() == (succeeds ? .winter(day: 1, severity: .moderate) : .quiet))
    }

    @Test(arguments: [1, 2, 3], WSSISeverity.allCases)
    func officialOverallThresholds(day: Int, severity: WSSISeverity) {
        let snapshot = project([period(day, .overallImpact, .match(severity))], at: start)
        let eligible = (day == 1 && severity == .moderate)
            || (day <= 2 && [.major, .extreme].contains(severity))
        #expect(snapshot.heroDay?.number == (eligible ? day : nil))
        #expect(snapshot.morningDay?.number == (severity == .winterWeatherArea ? nil : day))
        #expect(snapshot.railDay(winterOwnsHero: false)?.number == day)
    }

    @Test func strongestEligibleOverallWinsAndRailFollowsActualPromotion() {
        let day1 = period(1, .overallImpact, .match(.major))
        let day2 = period(2, .overallImpact, .match(.extreme))
        let day3 = period(3, .overallImpact, .match(.extreme))
        let snapshot = project([day3, day2, day1], at: start)
        #expect(snapshot.heroDay?.number == 2)
        #expect(snapshot.morningDay?.number == 2)
        #expect(snapshot.railDay(winterOwnsHero: true)?.number == 2)
        #expect(snapshot.railDay(winterOwnsHero: false)?.number == 1)

        let tie = project([day2, period(1, .overallImpact, .match(.extreme))], at: start)
        #expect(tie.heroDay?.number == 1)
        #expect(tie.morningDay?.number == 1)
    }

    @Test func mixedIssuancesUseSourceStartForRailAndOverallTies() {
        let newerDay1 = period(1, .overallImpact, .match(.major), startsAfter: 1800)
        let retainedDay2 = period(2, .overallImpact, .match(.major))
        let snapshot = project([newerDay1, retainedDay2], at: start + 1800)
        #expect(snapshot.railDay(winterOwnsHero: false)?.number == 2)
        #expect(snapshot.heroDay?.number == 2)
        #expect(snapshot.morningDay?.number == 2)

        let componentOnly = project([
            newerDay1,
            period(2, .snowAmount, .match(.minor), startsAfter: 900),
            period(2, .iceAccumulation, .match(.minor))
        ], at: start + 1800)
        #expect(componentOnly.railDay(winterOwnsHero: false)?.number == 2)
        #expect(componentOnly.railDay(winterOwnsHero: false)?.railProduct?.product == .iceAccumulation)
        #expect(componentOnly.heroDay?.number == 1)
        #expect(componentOnly.railDay(winterOwnsHero: true)?.number == 1)
    }

    @Test(arguments: [WSSISeverity.minor, .moderate])
    func sameAssessmentUsesOfficialOverallAcrossSurfaces(severity: WSSISeverity) throws {
        let overall = period(1, .overallImpact, .match(severity), revisionNumber: 2)
        let component = period(1, .snowAmount, .match(.winterWeatherArea))
        let snapshot = project([overall, component], at: start)
        let hero = SummaryAwarenessPrimaryState.resolve(
            stormRisk: .allClear, severeRisk: .allClear, fireRisk: .clear,
            alerts: [], todayContentState: .cachedRefreshing, isStormRiskResolving: false,
            isSevereRiskResolving: false, isFireRiskResolving: false, isOffline: false, winter: snapshot
        )
        let winterOwnsHero = hero.source == .winterImpacts
        #expect(winterOwnsHero == (severity == .moderate))
        let rail = try #require(snapshot.railDay(winterOwnsHero: winterOwnsHero))
        let detail = try #require(snapshot.days.first { $0.number == rail.number })
        #expect(snapshot.location == location)
        #expect(rail.number == 1)
        #expect(rail.railProduct?.product == .overallImpact)
        #expect(rail.railProduct?.severity == severity)
        #expect(rail.railProduct?.revision == overall.assessment.revision)
        #expect(detail.overall.severity == severity)
        #expect(detail.overall.revision == overall.assessment.revision)
        if winterOwnsHero {
            #expect(snapshot.heroDay?.number == rail.number)
            #expect(snapshot.heroDay?.overall.revision == detail.overall.revision)
        }
    }

    @Test func partialAcceptancePreservesIndependentProductStates() throws {
        let snapshot = project([
            period(1, .overallImpact, .noMatchUnknownApplicability),
            period(1, .snowAmount, .match(.extreme)),
            period(1, .blowingSnow, .noImpact)
        ], at: start)

        #expect(snapshot.days.map(\.number) == [1, 2, 3])
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.number == 1)
        #expect(day.overall.impact == .noMatchUnknownApplicability)
        #expect(day.overall.coverage == .unknown)
        #expect(day.components.map(\.product) == [.snowAmount, .snowLoad, .iceAccumulation, .blowingSnow])
        #expect(day.components.map(\.impact) == [.match(.extreme), .unavailable, .unavailable, .noImpact])
        #expect(snapshot.heroDay == nil)
        #expect(snapshot.morningDay == nil)
        #expect(snapshot.days[1].overall.impact == .unavailable)
    }

    @Test func railUsesAllAlignedQualifyingComponentsInSeverityAndProductOrder() throws {
        let snapshot = project([
            period(1, .overallImpact, .match(.minor), revisionNumber: 2),
            period(1, .blowingSnow, .match(.moderate)),
            period(1, .iceAccumulation, .match(.major)),
            period(1, .snowLoad, .match(.moderate)),
            period(1, .snowAmount, .match(.moderate))
        ], at: start)
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.railProduct?.severity == .minor)
        #expect(day.railComponents.map(\.product) == [.iceAccumulation, .snowAmount, .snowLoad, .blowingSnow])
        #expect(day.railComponents.allSatisfy(day.requiresComponentSeverity))
        #expect(snapshot.heroDay == nil)
        #expect(snapshot.morningDay?.overall.severity == .minor)
    }

    @Test func disjointWindowsAndUnknownCoverageStayInDetail() throws {
        let sameStartDifferentEnd = period(1, .snowLoad, .match(.major), duration: 1800)
        let otherStart = period(1, .iceAccumulation, .match(.extreme), startsAfter: 1800)
        let snapshot = project([
            period(1, .overallImpact, .match(.minor)),
            period(1, .snowAmount, .match(.winterWeatherArea)), sameStartDifferentEnd, otherStart,
            period(1, .blowingSnow, .noMatchUnknownApplicability)
        ], at: start)
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.railComponents.map(\.product) == [.snowAmount])
        #expect(day.orderedComponents.map(\.product) == [.iceAccumulation, .snowLoad, .snowAmount, .blowingSnow])
        #expect(day.orderedComponents.first?.revision == otherStart.assessment.revision)
        #expect(day.orderedComponents.last?.impact == .noMatchUnknownApplicability)

        let alignedMinor = period(1, .iceAccumulation, .match(.minor))
        let alternate = project([period(1, .overallImpact, .match(.minor)), alignedMinor,
                                 period(1, .snowAmount, .match(.winterWeatherArea))], at: start)
        #expect(alternate.days[0].railComponents.map(\.product) == [.iceAccumulation])
        #expect(!alternate.days[0].requiresComponentSeverity(alternate.days[0].railComponents[0]))
    }

    @Test(arguments: [WSSIPointAssessment.Impact.noImpact, .noMatchUnknownApplicability, .unavailable])
    func componentOnlyRelevanceRetainsActualOverall(overall: WSSIPointAssessment.Impact) throws {
        let snapshot = project([
            period(1, .overallImpact, overall),
            period(1, .snowAmount, .match(.winterWeatherArea)),
            period(1, .iceAccumulation, .match(.major), startsAfter: 1800),
            period(2, .overallImpact, .match(.major), startsAfter: 3600)
        ], at: start)
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.number == 1)
        #expect(day.overall.severity == nil)
        #expect(day.hasComponentOnlyRelevance)
        #expect(day.hasConflictingNoImpact == (overall == .noImpact))
        #expect(day.hasPeriodAlignedNoImpactConflict == (overall == .noImpact))
        #expect(day.railComponents.map(\.product) == [.snowAmount])
        #expect(day.railComponents.allSatisfy(day.requiresComponentSeverity))
        let later = snapshot.laterImpact(after: day)
        #expect(later?.day.number == (overall == .noImpact ? nil : 2))
        #expect(later?.isHigher != true)
    }

    @Test func detailDisclosesComponentWindowsRelativeToDisplayedAnchor() throws {
        let overall = period(2, .overallImpact, .noMatchUnknownApplicability)
        let snowLoad = period(2, .snowLoad, .noImpact)
        let snowAmount = period(2, .snowAmount, .match(.major), startsAfter: 3_600)
        let day = project([overall, snowLoad, snowAmount], at: start).days[1]
        let aligned = try #require(day.components.first { $0.product == .snowLoad })
        let anchor = try #require(day.components.first { $0.product == .snowAmount })

        #expect(day.detailTimingProduct?.revision == snowAmount.assessment.revision)
        #expect(day.overall.revision == overall.assessment.revision)
        #expect(day.detailOverallWindow == DateInterval(start: start, duration: 3_600))
        #expect(day.detailComponentWindow(aligned) == DateInterval(start: start, duration: 3_600))
        #expect(day.detailComponentWindow(anchor) == nil)
    }

    @Test func earlierOverallNoImpactDoesNotDescribeLaterComponentWindow() throws {
        let snapshot = project([
            period(1, .overallImpact, .noImpact),
            period(1, .snowAmount, .match(.minor), startsAfter: 3600)
        ], at: start)
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.hasConflictingNoImpact)
        #expect(!day.hasPeriodAlignedNoImpactConflict)
        #expect(day.railProduct?.sourceInterval?.start == start + 3600)
        let explanation = try #require(day.detailExplanation)
        #expect(String(localized: explanation) ==
            "Overall indicates No Impact for a different forecast window. Individual component forecasts indicate possible impacts.")
    }

    @Test func laterEscalationRequiresStrictlyLaterAndStrongerOfficialOverall() throws {
        let primary = period(3, .overallImpact, .match(.minor))
        let futureDay1 = period(1, .overallImpact, .match(.major), startsAfter: 3600)
        let futureDay2 = period(2, .overallImpact, .match(.major), startsAfter: 1800)
        let snapshot = project([primary, futureDay1, futureDay2], at: start)
        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        #expect(day.number == 3)
        let later = try #require(snapshot.laterImpact(after: day))
        #expect(later.day.number == 2)
        #expect(later.day.overall.validity == .notYetValid)
        #expect(later.isHigher)

        let highest = project([primary, futureDay2, period(1, .overallImpact, .match(.extreme), startsAfter: 3600)], at: start)
        #expect(highest.laterImpact(after: highest.days[2])?.day.number == 1)

        let noIncrease = project([primary, period(1, .overallImpact, .match(.extreme)),
                                  period(2, .overallImpact, .match(.minor), startsAfter: 1800),
                                  period(2, .iceAccumulation, .match(.extreme), startsAfter: 1800)], at: start)
        #expect(noIncrease.laterImpact(after: noIncrease.days[2]) == nil)

        let expired = project([period(3, .overallImpact, .match(.minor), duration: 7200),
                               period(1, .overallImpact, .match(.extreme), startsAfter: 1800, duration: 1800),
                               period(2, .overallImpact, .match(.winterWeatherArea), startsAfter: 3600)], at: start + 3600)
        #expect(expired.days[0].overall.impact == .expired)
        #expect(expired.laterImpact(after: expired.days[2]) == nil)
    }

    @Test func laterImpactUsesComponentWindowWhenOverallIsExpired() throws {
        let snapshot = project([
            period(1, .overallImpact, .match(.minor), duration: 900),
            period(1, .snowAmount, .match(.minor), startsAfter: 3600),
            period(2, .overallImpact, .match(.extreme), startsAfter: 3600),
            period(3, .overallImpact, .match(.moderate), startsAfter: 7200)
        ], at: start + 900)
        let primary = snapshot.days[0]
        #expect(primary.overall.impact == .expired)
        #expect(primary.railProduct?.sourceInterval?.start == start + 3600)
        let later = try #require(snapshot.laterImpact(after: primary))
        #expect(later.day.number == 3)
        #expect(!later.isHigher)
    }

    @Test(arguments: [
        ("2026-03-08T07:00:00Z", "2026-03-09T06:00:00Z", 23),
        ("2026-11-01T06:00:00Z", "2026-11-02T07:00:00Z", 25)
    ])
    func localWindowsUseCalendarDaysAndExcludeMidnightEnd(from: String, until: String, hours: Int) throws {
        let formatter = ISO8601DateFormatter()
        let from = try #require(formatter.date(from: from))
        let until = try #require(formatter.date(from: until))
        let denver = try #require(TimeZone(identifier: "America/Denver"))
        let window = WinterImpactsPresentation.ForecastWindow(interval: .init(start: from, end: until))
        #expect(WinterImpactsPresentation.ForecastWindow.calendarBoundaries(
            after: from - 1, before: until, timeZone: denver
        ) == [from])
        #expect(WinterImpactsPresentation.ForecastWindow.calendarBoundaries(
            after: from, before: until + 1, timeZone: denver
        ) == [until])
        #expect(window.interval.duration == Double(hours * 3600))
        #expect(window.relativeLabel(at: from - 1, timeZone: denver) == "Tomorrow")
        #expect(window.relativeLabel(at: from, timeZone: denver) == "Today")
        #expect(window.relativeLabel(at: from, timeZone: .gmt) == "Today into tomorrow")
        #expect(window.relativeLabel(at: until, timeZone: denver) == nil)
        #expect(window.relativeLabel(at: from, timeZone: nil) == nil)
        #expect(window.todayLabel(at: from, timeZone: denver) == "Today")
        let absolute = try #require(window.todayLabel(at: from, timeZone: nil))
        #expect(absolute.contains("GMT") || absolute.contains("UTC"))
        #expect(window.todayLabel(at: until, timeZone: nil) == nil)
        #expect(WinterImpactsPresentation.ForecastWindow.absoluteFormat(timeZone: nil).timeZone == .gmt)
    }

    @Test func outlookDisambiguatesCoincidentDatesAndKeepsSourceDay() {
        let snapshot = project([period(1, .overallImpact, .match(.minor), startsAfter: 3600),
                                period(2, .overallImpact, .match(.major))], at: start)
        let outlook = snapshot.outlook(at: start, timeZone: .gmt)
        #expect(outlook.map(\.day.number) == [2, 1])
        #expect(outlook.map(\.label) == ["Today · Day 2", "Today · Day 1"])
        #expect(snapshot.days.map(\.number) == [1, 2, 3])
        #expect(WSSISeverity.allCases.map(\.impactColorFamily) == [.blueGray, .yellow, .orange, .red, .purple])
    }

    @Test(arguments: [true, false])
    func outlookUsesApplicableImpactWindowAndRetainsOverallProvenance(overallExpired: Bool) throws {
        let overallStart = overallExpired ? -86_400.0 : 0
        let overall = period(1, .overallImpact, overallExpired ? .match(.major) : .noMatchUnknownApplicability,
                             startsAfter: overallStart)
        let snow = period(1, .snowAmount, .match(.minor), startsAfter: 86_400, revisionNumber: 2)
        let provenanceOnly = period(2, .overallImpact, .match(.major), startsAfter: -86_400)
        let snapshot = project([overall, snow, provenanceOnly], at: start)

        let day = try #require(snapshot.railDay(winterOwnsHero: false))
        let anchor = try #require(day.railProduct)
        #expect(day.number == 1)
        #expect(anchor.product == .snowAmount)
        #expect(anchor.revision == snow.assessment.revision)
        #expect(anchor.sourceInterval == DateInterval(start: start + 86_400, duration: 3600))
        #expect(day.overall.impact == (overallExpired ? .expired : .noMatchUnknownApplicability))
        #expect(day.overall.revision == overall.assessment.revision)
        #expect(day.overall.sourceInterval == DateInterval(start: start + overallStart, duration: 3600))
        #expect(snapshot.days[1].railProduct == nil)
        let outlook = snapshot.outlook(at: start, timeZone: .gmt)
        #expect(outlook.map(\.day.number) == [1])
        #expect(outlook.map(\.label) == ["Tomorrow"])
        #expect(snapshot.days[1].overall.sourceInterval == provenanceOnly.assessment.revision.map {
            DateInterval(start: $0.validFrom, end: $0.validTo)
        })
    }

    @Test func outlookUsesPredominantLocalDayAndExclusiveMidnight() throws {
        let formatter = ISO8601DateFormatter()
        let denver = try #require(TimeZone(identifier: "America/Denver"))
        let evening = try #require(formatter.date(from: "2026-03-08T04:00:00Z"))
        let midnight = evening + 3 * 3600
        let tomorrow = midnight + 23 * 3600 // Spring-forward day in Denver.
        let now = evening - 3600

        func label(_ end: Date, at time: Date, in zone: TimeZone?) -> String {
            WinterImpactsPresentation.ForecastWindow(interval: .init(start: evening, end: end))
                .outlookLabel(at: time, timeZone: zone)
        }
        #expect(label(tomorrow, at: now, in: denver) == "Tomorrow")
        #expect(label(tomorrow, at: now, in: .gmt) == "Today")
        #expect(label(midnight, at: now, in: denver) == "Today")
        #expect(label(midnight + 3 * 3600, at: now, in: denver) == "Today")
        #expect(label(midnight + 3 * 3600 + 1, at: now, in: denver) == "Tomorrow")
        #expect(label(tomorrow, at: midnight, in: denver) == "Today")
        let absolute = label(tomorrow, at: now, in: nil)
        #expect(absolute.contains("GMT") || absolute.contains("UTC"))
    }

    @Test func outlookDistinguishesUnknownOverallFromNoImpact() {
        let snapshot = project([
            period(1, .overallImpact, .noMatchUnknownApplicability),
            period(2, .overallImpact, .noImpact),
            period(2, .snowLoad, .noImpact)
        ], at: start)
        let outlook = snapshot.outlook(at: start, timeZone: .gmt)
        let expected = ["Impact unknown", "No Impact"]
        #expect(outlook.map { String(localized: $0.day.detailHeadline) } == expected)
        #expect(outlook.map { String(localized: $0.day.detailOutlookClassification) } == expected)
        let snowLoad = snapshot.days[1].components.first { $0.product == .snowLoad }
        #expect(snowLoad.map { String(localized: $0.detailClassification) } == "No Impact")
        #expect(snowLoad?.sourceInterpretation.map { String(localized: $0) }
            == "The published forecast indicates no local impact for this window.")
    }

    @Test func outlookKeepsUnknownComponentAfterOverallExpires() throws {
        let snapshot = project([
            period(1, .overallImpact, .match(.major), startsAfter: -3600),
            period(1, .blowingSnow, .noMatchUnknownApplicability)
        ], at: start)
        let period = try #require(snapshot.outlook(at: start, timeZone: .gmt).first)
        #expect(period.label == "Today")
        #expect(period.day.overall.impact == .expired)
        #expect(period.day.detailOverallWindow?.end == start)
        #expect(period.day.detailTimingProduct?.product == .blowingSnow)
        #expect(String(localized: period.day.detailOutlookClassification) == "Impact unknown")
        #expect(String(localized: period.day.detailHeadline) == "Overall Forecast Unavailable")
    }

    @Test(arguments: [WSSIPointAssessment.Impact.noImpact, .noMatchUnknownApplicability])
    func outlookEntrySelectsOngoingEvidenceBeforeLaterImpact(impact: WSSIPointAssessment.Impact) {
        let future = period(1, .overallImpact, .match(.major), startsAfter: 7200)
        let ongoing = period(2, .overallImpact, impact)
        let tied = period(3, .overallImpact, .match(.minor))
        let snapshot = project([future, tied, ongoing], at: start)
        #expect(WinterImpactsPresentation.selectedOutlookPeriod(
            in: snapshot.outlook(at: start, timeZone: nil), previous: nil, at: start
        )?.day.number == 2)
        let beforeStart = start - 1
        let futureOnly = project([future, ongoing], at: beforeStart)
        #expect(WinterImpactsPresentation.selectedOutlookPeriod(
            in: futureOnly.outlook(at: beforeStart, timeZone: nil), previous: nil, at: beforeStart
        )?.day.number == 2)
    }

    @Test func outlookSelectionFollowsWindowThroughRenumberingAndOverlap() throws {
        func outlook(_ periods: [WSSIAcceptedAssessment.Period]) -> [WinterImpactsPresentation.OutlookPeriod] {
            project(periods, at: start).outlook(at: start, timeZone: .gmt)
        }
        let earlier = period(1, .overallImpact, .match(.minor))
        let selected = period(3, .overallImpact, .match(.major), startsAfter: 7200)
        let before = outlook([selected, earlier])
        let previous = try #require(before.first { $0.day.number == 3 }?.identity)
        #expect(before.map(\.day.number) == [1, 3])
        #expect(previous.sourceDay == 3)

        let exact = period(2, .overallImpact, .match(.major), startsAfter: 7200, revisionNumber: 2)
        let shifted = period(2, .overallImpact, .match(.major), startsAfter: 7500, revisionNumber: 2)
        let abutting = period(3, .overallImpact, .match(.major), startsAfter: 10_800, revisionNumber: 2)
        for replacement in [exact, shifted] {
            #expect(WinterImpactsPresentation.selectedOutlookPeriod(
                in: outlook([abutting, replacement, earlier]), previous: previous, at: start
            )?.day.number == 2)
        }
        let weakOverlap = period(3, .overallImpact, .match(.minor), startsAfter: 10_000)
        #expect(WinterImpactsPresentation.selectedOutlookPeriod(
            in: outlook([weakOverlap, shifted, earlier]), previous: previous, at: start
        )?.day.number == 2)
        let tiedOverlap = period(3, .overallImpact, .match(.minor), startsAfter: 6900)
        #expect(WinterImpactsPresentation.selectedOutlookPeriod(
            in: outlook([tiedOverlap, shifted, earlier]), previous: previous, at: start
        )?.day.number == 1)
        #expect(WinterImpactsPresentation.selectedOutlookPeriod(
            in: outlook([abutting, earlier]), previous: previous, at: start
        )?.day.number == 1)
    }

    @Test func detailUsesIndependentComponentWindowsAndOfficialOverall() throws {
        let overall = period(1, .overallImpact, .match(.minor))
        let snow = period(1, .snowAmount, .match(.major))
        let ice = period(1, .iceAccumulation, .match(.extreme), startsAfter: 1_800)
        let quiet = period(2, .overallImpact, .noImpact)
        let day = project([overall, snow, ice, quiet], at: start).days[0]

        #expect(String(localized: day.detailHeadline) == "Minor Impacts")
        #expect(day.detailTimingProduct?.revision == overall.assessment.revision)
        #expect(day.detailOverallWindow == DateInterval(start: start, duration: 3_600))
        #expect(day.orderedComponents.map(\.product) == [.iceAccumulation, .snowAmount, .snowLoad, .blowingSnow])
        #expect(day.orderedComponents.filter(day.componentHasHigherImpact).map(\.product) == [.snowAmount])

        let days = project([quiet, ice], at: start).days
        #expect(days[0].detailOverallWindow == nil)
        #expect(days[0].detailTimingProduct?.revision == ice.assessment.revision)
        #expect(String(localized: days[0].detailHeadline) == "Winter Impacts Possible")
        #expect(String(localized: days[1].detailHeadline) == "No Impact")
        #expect(String(localized: days[2].detailHeadline) == "Forecast Unavailable")

        let ended = project([ice], at: start + 5_400).days[0]
        #expect(String(localized: ended.detailHeadline) == "Forecast period ended")
        #expect(String(localized: ended.detailOutlookClassification) == "Forecast period ended")
        #expect(ended.detailOverallWindow == nil)
    }

    @Test func sourceWindowControlsRolloverEvenThroughRefreshFailure() throws {
        let day1 = period(1, .overallImpact, .match(.extreme))
        let day2 = period(2, .overallImpact, .match(.major), startsAfter: 3600)
        let periods = [day1, day2]
        let failure = WSSIAcceptedAssessment.RefreshStatus.manifestFailed(.httpStatus(503, retryAfterSeconds: nil))
        let future = project(periods, at: start, refreshStatus: failure)
        #expect(future.refreshStatus == failure)
        #expect(future.heroDay?.number == 1)
        #expect(future.days[1].overall.validity == .notYetValid)
        #expect(future.days[1].overall.severity == .major)
        let interval = try #require(future.days[1].overall.sourceInterval)
        #expect(interval.start == start + 3600)
        #expect(interval.end == start + 7200)
        #expect(future.days[1].overall.revision == day2.assessment.revision)
        #expect(future.days[1].overall.sourceStatus == .unavailable)

        let originalOutlook = future.outlook(at: start, timeZone: .gmt)
        let rolled = project(periods, at: interval.start, refreshStatus: failure)
        let rolledOutlook = rolled.outlook(at: interval.start, timeZone: .gmt)
        #expect(rolledOutlook.map(\.day.number) == [2])
        for priorSelection in originalOutlook {
            #expect(WinterImpactsPresentation.selectedOutlookPeriod(
                in: rolledOutlook, previous: priorSelection.identity, at: interval.start
            )?.day.number == 2)
        }
        #expect(rolled.days[0].overall.impact == .expired)
        #expect(rolled.days[1].overall.validity == .valid)
        #expect(rolled.heroDay?.number == 2)
        #expect(rolled.railDay(winterOwnsHero: false)?.number == 2)

        let expired = project(periods, at: interval.end)
        #expect(expired.heroDay == nil)
        #expect(expired.outlook(at: interval.end, timeZone: .gmt).isEmpty)
        #expect(String(localized: expired.outlookUnavailableTitle) == "Forecast periods ended")
        #expect(String(localized: expired.days[1].detailHeadline) == "Forecast period ended")
        #expect(expired.days[1].detailOverallWindow == interval)
        #expect(expired.morningDay == nil)
        #expect(expired.railDay(winterOwnsHero: false) == nil)
    }

    @Test func newAcceptedRevisionReplacesOnlyItsSlot() {
        let original = period(1, .overallImpact, .match(.minor))
        let new = period(1, .overallImpact, .match(.extreme), revisionNumber: 2)
        let component = period(1, .snowAmount, .match(.minor))
        let before = project([original, component], at: start)
        let after = project([new, component], at: start)
        #expect(before.heroDay == nil)
        #expect(after.heroDay?.overall.revision == new.assessment.revision)
        #expect(after.days[0].components[0].revision == component.assessment.revision)
    }

    @Test func disabledAndGeographicChangesSuppressPreviousLocationEvidence() {
        let accepted = WSSIAcceptedAssessment(
            location: location, periods: [period(1, .overallImpact, .match(.extreme))],
            refreshStatus: .notAttempted
        )
        let moved = WSSIAcceptedAssessment.Location(
            point: .init(latitude: 39.01, longitude: -105), h3Cell: location.h3Cell,
            observedAt: location.observedAt
        )
        let disabled = WinterImpactsPresentation(accepted: accepted, currentLocation: location, enabled: false, at: start)
        let offLocation = WinterImpactsPresentation(accepted: accepted, currentLocation: moved, enabled: true, at: start)
        let noLocation = WinterImpactsPresentation(accepted: accepted, currentLocation: nil, enabled: true, at: start)
        let noCache = WinterImpactsPresentation(accepted: nil, currentLocation: moved, enabled: true, at: start)
        for (presentation, title) in [
            (disabled, "Winter Impacts is off"), (offLocation, "Unavailable for this location"),
            (noLocation, "Unavailable for this location"), (noCache, "Forecast unavailable")
        ] {
            let outlook = presentation.outlook(at: start, timeZone: .gmt)
            #expect(outlook.isEmpty)
            #expect(String(localized: presentation.outlookUnavailableTitle) == title)
            #expect(WinterImpactsPresentation.selectedOutlookPeriod(
                in: outlook, previous: nil, at: start
            ) == nil)
        }
        #expect(disabled.days[0].overall.impact == .disabled)
        #expect(offLocation.days[0].overall.impact == .offLocation)
        #expect(noLocation.days[0].overall.impact == .offLocation)
        #expect(noCache.days[0].overall.impact == .unavailable)
        for snapshot in [disabled, offLocation, noLocation, noCache] {
            #expect(snapshot.location == nil)
            #expect(snapshot.refreshStatus == nil)
            #expect(snapshot.days[0].overall.revision == nil)
            #expect(snapshot.heroDay == nil)
            #expect(snapshot.morningDay == nil)
            #expect(snapshot.railDay(winterOwnsHero: false) == nil)
        }
    }

    @Test func stationaryHandoffRequiresUnbrokenPointAuthorityAndAnUnexpiredSource() {
        let observed = WSSIAcceptedAssessment.Location(
            point: location.point, h3Cell: location.h3Cell, observedAt: start
        )
        let current = WSSIAcceptedAssessment.Location(
            point: observed.point, h3Cell: observed.h3Cell, observedAt: start + 20
        )
        let moved = WSSIAcceptedAssessment.Location(
            point: .init(latitude: 39.00001, longitude: -105), h3Cell: observed.h3Cell, observedAt: start + 20
        )
        let accepted = WSSIAcceptedAssessment(
            location: observed, periods: [period(1, .overallImpact, .match(.major), duration: 60)],
            refreshStatus: .notAttempted
        )
        func project(
            _ point: WSSIAcceptedAssessment.Location?, since: Date?, at time: Date, enabled: Bool = true
        ) -> WinterImpactsPresentation.Impact {
            WinterImpactsPresentation(
                accepted: accepted, currentLocation: point, enabled: enabled, at: time, stationarySince: since
            ).days[0].overall.impact
        }
        #expect(project(current, since: start, at: start + 59) == .match(.major))
        #expect(project(current, since: start, at: start + 60) == .expired)
        #expect(project(current, since: nil, at: start + 20) == .offLocation)
        // The new continuity boundary is after the assessed fix following a return or permission reset.
        #expect(project(current, since: start + 20, at: start + 20) == .offLocation)
        #expect(project(moved, since: start, at: start + 20) == .offLocation)
        #expect(project(nil, since: start, at: start + 20) == .offLocation)
        #expect(project(current, since: start, at: start + 20, enabled: false) == .disabled)
    }

    @Test @MainActor
    func resolvingRailRetiresWithValidityEligibilityOrTerminalRead() {
        let old = WSSIAcceptedAssessment.Location(point: location.point, h3Cell: 1, observedAt: start)
        let later = start + LocationSession.foregroundMaximumAcceptedLocationAge + 1
        let moved = WSSIAcceptedAssessment.Location(
            point: .init(latitude: 39.00001, longitude: -105), h3Cell: 1, observedAt: later
        )
        let sourceDuration: TimeInterval = 600
        func assessment(
            _ point: WSSIAcceptedAssessment.Location, _ impact: WSSIPointAssessment.Impact, replacement: Bool = false
        ) -> WSSIAcceptedAssessment {
            .init(location: point, periods: [period(
                1, .overallImpact, impact, startsAfter: replacement ? later.timeIntervalSince(start) : 0,
                duration: sourceDuration, revisionNumber: replacement ? 2 : 1
            )], refreshStatus: .notAttempted)
        }
        var current: WSSIAcceptedAssessment.Location? = old
        var accepted: WSSIAcceptedAssessment? = assessment(old, .match(.major))
        var restoring: WSSIAcceptedAssessment.Location?
        var cutoff = start
        var enabled = true
        var revisionIsAllowed = true
        var failed: WSSIAcceptedAssessment.Location?
        let inputs = TodayWinterImpactsInputs(
            accepted: .init(get: { accepted }, set: { accepted = $0 }),
            refreshActive: .constant(true), locationAt: { _ in current }, locationExpiry: { nil },
            isEnabled: { enabled }, allowsAssessment: { _ in revisionIsAllowed }, historicalCutoffAt: { _ in cutoff },
            restoringPointAt: { _ in restoring }, failedAssessmentPoint: .init(get: { failed }, set: { failed = $0 })
        )
        func display(_ time: Date = later) -> TodayWinterImpactsDisplay {
            inputs.display(at: time, timeZone: nil, openDetail: { _ in })
        }

        let refreshing = display(start)
        #expect(refreshing.refreshActive && !refreshing.showsResolvingRail)
        #expect(refreshing.projection.railDay(winterOwnsHero: true)?.overall.severity == .major)
        current = nil
        restoring = old
        #expect(display().showsResolvingRail)
        #expect(!display(start + sourceDuration).showsResolvingRail, "Source end is exclusive even during restoration")

        restoring = nil
        current = moved
        #expect(display().showsResolvingRail, "An uninterrupted display cell qualifies structure, not current weather")
        #expect(display().projection.location == nil && display().projection.heroDay == nil)
        cutoff = later
        #expect(!display().showsResolvingRail, "Leaving and returning or resetting authority retires continuity")
        cutoff = start
        current = .init(point: moved.point, h3Cell: 2, observedAt: later)
        #expect(!display().showsResolvingRail)
        current = moved
        enabled = false
        #expect(!display().showsResolvingRail)
        enabled = true
        revisionIsAllowed = false
        #expect(!display().showsResolvingRail)
        revisionIsAllowed = true
        failed = moved
        #expect(!display().showsResolvingRail && !display().isAssessmentPending)
        failed = nil
        #expect(display().showsResolvingRail)

        accepted = assessment(moved, .noImpact, replacement: true)
        let noImpact = display()
        #expect(noImpact.projection.days[0].overall.impact == .noImpact)
        #expect(noImpact.projection.railDay(winterOwnsHero: false) == nil && !noImpact.showsResolvingRail)
        accepted = assessment(moved, .match(.minor), replacement: true)
        let newImpact = display()
        #expect(newImpact.projection.railDay(winterOwnsHero: false)?.overall.severity == .minor)
        #expect(newImpact.projection.days[0].overall.revision?.validFrom == later && !newImpact.showsResolvingRail)
    }

    private func project(
        _ periods: [WSSIAcceptedAssessment.Period], at time: Date,
        refreshStatus: WSSIAcceptedAssessment.RefreshStatus = .notAttempted
    ) -> WinterImpactsPresentation {
        .init(accepted: .init(location: location, periods: periods, refreshStatus: refreshStatus),
              currentLocation: location, enabled: true, at: time)
    }

    private func period(
        _ day: Int, _ product: WSSIProduct, _ impact: WSSIPointAssessment.Impact,
        startsAfter: TimeInterval = 0, duration: TimeInterval = 3600, revisionNumber: UInt8 = 1
    ) -> WSSIAcceptedAssessment.Period {
        let validFrom = start + startsAfter
        let revision = WSSIAcceptedRevision(
            revision: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(day), 0, 0, revisionNumber)),
            issuedAt: start - 1800, validFrom: validFrom, validTo: validFrom + duration,
            gisFileDate: nil, gisIngestDate: nil, retrievedAt: start, geometryPath: "/geometry"
        )
        return .init(assessment: .init(
            product: product, day: day, point: location.point, revision: revision,
            validity: startsAfter == 0 ? .valid : .notYetValid,
            sourceStatus: .unavailable, pollHealth: .successful, impact: impact
        ), coverage: .unknown)
    }
}
